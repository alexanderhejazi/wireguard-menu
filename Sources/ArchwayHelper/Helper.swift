import Foundation
import WireGuardCore

final class HelperSession: NSObject, WireGuardHelperProtocol {
    let home: URL
    let commands: DispatchQueue

    init(home: URL, commands: DispatchQueue) {
        self.home = home
        self.commands = commands
    }

    func statuses(_ paths: [String], withReply reply: @escaping @Sendable (Data) -> Void) {
        let statuses = Dictionary(paths.map { path in
            (path, validateConfigurationPath(path, home: home) ? Tunnel(path: path).status() : .unknown)
        }, uniquingKeysWith: { first, _ in first })
        reply((try? JSONEncoder().encode(statuses)) ?? Data())
    }

    func change(_ path: String, action: String, withReply reply: @escaping @Sendable (Int32, String) -> Void) {
        guard let action = TunnelAction(rawValue: action), validateConfigurationPath(path, home: home) else {
            reply(-1, "Select a .conf file inside your home folder and use Connect, Disconnect, or Reconnect.")
            return
        }
        commands.async {
            guard let executable = ["/opt/homebrew/bin/wg-quick", "/usr/local/bin/wg-quick"]
                .first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
                reply(-1, "Install wireguard-tools and wireguard-go with Homebrew.")
                return
            }
            let run = { (command: String) in
                runCommand("/usr/bin/env", arguments: [
                    "-i", "PATH=/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin",
                    "HOME=/var/root", executable, command, path
                ])
            }
            let result = changeTunnel(action, status: { Tunnel(path: path).status() },
                                      monitor: RouteMonitor(executable: executable, path: path), run: run)
            reply(result.code, result.output)
        }
    }
}

protocol RouteMonitorControl {
    func freeze()
    func resume()
    func stop()
}

func changeTunnel(_ action: TunnelAction, status: () -> TunnelStatus, monitor: RouteMonitorControl,
                  run: (String) -> CommandResult) -> CommandResult {
    switch action {
    case .up:
        // Clears monitors left behind by earlier sessions. Skipped while the tunnel runs,
        // because up then fails and the live tunnel would lose its routes and DNS.
        if !status().isRunning { monitor.stop() }
        return run("up")
    case .down:
        return disconnect(status: status, monitor: monitor, run: run)
    case .reconnect:
        let disconnected = disconnect(status: status, monitor: monitor, run: run)
        // wg-quick down also fails when the tunnel has already disappeared.
        guard disconnected.code == 0 || status() == .stopped else { return disconnected }
        return run("up")
    }
}

private func disconnect(status: () -> TunnelStatus, monitor: RouteMonitorControl,
                        run: (String) -> CommandResult) -> CommandResult {
    // Frozen, the monitor keeps the routes and DNS that PreDown hooks may need, and cannot start
    // its own cleanup halfway through teardown.
    monitor.freeze()
    let result = run("down")
    if status().isRunning { monitor.resume() } else { monitor.stop() }
    return result
}

/// The route monitor that `wg-quick up` backgrounds for one configuration.
///
/// The monitor only exits once it notices its utun interface is gone, and `wg-quick down` never
/// stops it. On a quick reconnect the next tunnel can get the same utun name first, so the old
/// monitor survives and keeps rewriting DNS. TERM, not KILL, lets its trap remove its routes and
/// restore DNS; waiting keeps that cleanup from hitting the next tunnel on the same utun name.
struct RouteMonitor: RouteMonitorControl {
    let pattern: String

    init(executable: String, path: String) {
        // pkill -f matches a POSIX extended regex against the space-joined arguments.
        let special = Set("\\^$.|?*+([{".unicodeScalars)
        pattern = (executable + " up " + path).unicodeScalars
            .map { special.contains($0) ? "\\\($0)" : String($0) }.joined() + "$"
    }

    /// Stops the monitor and its subshells from starting new route or DNS commands.
    func freeze() { _ = frozen() }

    func resume() { signal("CONT", pids(["-f", pattern])) }

    func stop() {
        let monitors = frozen()
        guard !monitors.isEmpty else { return }
        let parents = monitors.joined(separator: ",")
        let listeners = pids(["-P", parents, "-f", "^route -n monitor$"])
        // A networksetup already running would otherwise finish after the trap restores DNS, so
        // wait for it, and kill one stuck past the wait.
        // `-f .` skips zombies, which the frozen parents cannot reap yet.
        let running = { pids(["-P", parents, "-f", "."]).subtracting(monitors).subtracting(listeners) }
        if !waitBriefly({ running().isEmpty }) { signal("KILL", running()) }
        // The listener would otherwise outlive the monitor, which only stops it on a normal exit.
        signal("TERM", listeners)
        signal("TERM", monitors)
        signal("CONT", monitors)
        // A monitor stuck past the wait must still not outlive its tunnel.
        if !waitBriefly({ pids(["-f", pattern]).isEmpty }) { signal("KILL", pids(["-f", pattern])) }
    }

    private func frozen() -> Set<String> {
        let selected = pids(["-f", pattern])
        signal("STOP", selected)
        // A selected subshell may have exec'd another command, such as netstat, before the signal.
        let monitors = pids(["-f", pattern])
        signal("CONT", selected.subtracting(monitors))
        return monitors
    }

    private func pids(_ arguments: [String]) -> Set<String> {
        Set(runCommand("/usr/bin/pgrep", arguments: arguments).output.split(whereSeparator: \.isNewline).map(String.init))
    }

    private func signal(_ name: String, _ pids: Set<String>) {
        if !pids.isEmpty { _ = runCommand("/bin/kill", arguments: ["-" + name] + pids) }
    }
}

private func waitBriefly(_ condition: () -> Bool) -> Bool {
    for _ in 0..<100 {
        if condition() { return true }
        usleep(100_000)
    }
    return condition()
}

final class HelperDelegate: NSObject, NSXPCListenerDelegate {
    let clientRequirement: String
    let commands = DispatchQueue(label: "se.mnilsson.archway.commands")

    init(clientRequirement: String) { self.clientRequirement = clientRequirement }

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        guard let user = getpwuid(connection.effectiveUserIdentifier),
              connection.effectiveUserIdentifier != 0 else { return false }
        let home = URL(fileURLWithPath: String(cString: user.pointee.pw_dir), isDirectory: true)
        connection.setCodeSigningRequirement(clientRequirement)
        connection.exportedInterface = NSXPCInterface(with: WireGuardHelperProtocol.self)
        connection.exportedObject = HelperSession(home: home, commands: commands)
        connection.resume()
        return true
    }
}

@main
struct ArchwayHelper {
    static func main() throws {
        guard geteuid() == 0 else { exit(1) }
        let delegate = HelperDelegate(clientRequirement: try HelperService.peerRequirement(identifier: HelperService.appIdentifier))
        let listener = NSXPCListener(machServiceName: HelperService.name)
        listener.delegate = delegate
        listener.resume()
        withExtendedLifetime(delegate) { RunLoop.current.run() }
    }
}
