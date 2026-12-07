import Foundation
import WireGuardCore

final class HelperSession: NSObject, WireGuardHelperProtocol {
    let home: URL
    let commands: DispatchQueue
    let resolvers: ResolverFiles
    let runtimeDirectory: URL

    init(home: URL, commands: DispatchQueue, resolvers: ResolverFiles = ResolverFiles(),
         runtimeDirectory: URL = URL(fileURLWithPath: "/var/run/archway", isDirectory: true)) {
        self.home = home
        self.commands = commands
        self.resolvers = resolvers
        self.runtimeDirectory = runtimeDirectory
    }

    func statuses(_ paths: [String], withReply reply: @escaping @Sendable (Data) -> Void) {
        let statuses = Dictionary(paths.map { path in
            (path, validateConfigurationPath(path, home: home) ? Tunnel(path: path).status() : .unknown)
        }, uniquingKeysWith: { first, _ in first })
        reply((try? JSONEncoder().encode(statuses)) ?? Data())
        commands.async { [resolvers] in resolvers.removeStale() }
    }

    func change(_ path: String, action: String, withReply reply: @escaping @Sendable (Int32, String) -> Void) {
        guard let action = TunnelAction(rawValue: action), validateConfigurationPath(path, home: home) else {
            reply(-1, "Select a .conf file inside your home folder and use Connect, Disconnect, or Reconnect.")
            return
        }
        let resolvers = resolvers, runtimeDirectory = runtimeDirectory
        commands.async {
            guard let executable = ["/opt/homebrew/bin/wg-quick", "/usr/local/bin/wg-quick"]
                .first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
                reply(-1, "Install wireguard-tools and wireguard-go with Homebrew.")
                return
            }
            let run = { (command: String) in
                runWGQuick(command, path: path, runtimeDirectory: runtimeDirectory, resolvers: resolvers) { configuration in
                    runCommand("/usr/bin/env", arguments: [
                        "-i", "PATH=/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin",
                        "HOME=/var/root", executable, command, configuration
                    ])
                }
            }
            // wg-quick runs on the DNS-free copy; tunnels started before split DNS still run on the original.
            let copy = runtimeDirectory.appendingPathComponent(Tunnel(path: path).name + ".conf").path
            let result = changeTunnel(action, status: { Tunnel(path: path).status() },
                                      monitor: RouteMonitor(executable: executable, paths: [copy, path]), run: run)
            reply(result.code, result.output)
        }
    }
}

/// Runs wg-quick on a copy of the configuration without DNS lines, and applies its DNS as per-domain resolvers instead.
func runWGQuick(_ command: String, path: String, runtimeDirectory: URL, resolvers: ResolverFiles,
                status: (Tunnel) -> TunnelStatus = { $0.status() },
                run: (String) -> CommandResult) -> CommandResult {
    let tunnel = Tunnel(path: path)
    let copy = runtimeDirectory.appendingPathComponent(tunnel.name + ".conf")
    let dns: SplitDNS
    do {
        let extracted = extractDNS(from: try String(contentsOfFile: path, encoding: .utf8))
        dns = extracted.dns
        try FileManager.default.createDirectory(at: runtimeDirectory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try? FileManager.default.removeItem(at: copy)
        // The copy keeps the original filename because wg-quick derives the interface name from it.
        guard FileManager.default.createFile(atPath: copy.path, contents: Data(extracted.configuration.utf8),
                                             attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown)
        }
    } catch {
        return CommandResult(code: -1, output: "Could not prepare \(tunnel.name).conf: \(error.localizedDescription)")
    }
    defer { try? FileManager.default.removeItem(at: copy) }
    // wg-quick resolves peer endpoints during up, and a stopped tunnel's leftover resolver could send
    // that lookup to an unreachable server, or make this tunnel skip the domain.
    if command == TunnelAction.up.rawValue { resolvers.removeStale { status(Tunnel(path: "/" + $0 + ".conf")) } }
    let result = run(copy.path)
    // After up for the same reason: the endpoint may be in the tunnel's own domains.
    if command == TunnelAction.up.rawValue, result.code == 0 {
        resolvers.install(dns, tunnel: tunnel.name)
    } else if command == TunnelAction.down.rawValue, status(tunnel) == .stopped {
        resolvers.remove(tunnel: tunnel.name)
    }
    return result
}

protocol RouteMonitorControl {
    func stop()
}

func changeTunnel(_ action: TunnelAction, status: () -> TunnelStatus, monitor: RouteMonitorControl,
                  run: (String) -> CommandResult) -> CommandResult {
    switch action {
    case .up:
        // Clears monitors left behind by earlier sessions, but only when the tunnel is known to be
        // stopped: up fails on a running tunnel, which would lose its routes and DNS.
        if status() == .stopped { monitor.stop() }
        return connect(status: status, monitor: monitor, run: run)
    case .down:
        return disconnect(status: status, monitor: monitor, run: run).result
    case .reconnect:
        let (disconnected, stopped) = disconnect(status: status, monitor: monitor, run: run)
        guard stopped else { return disconnected }
        return connect(status: status, monitor: monitor, run: run)
    }
}

private func connect(status: () -> TunnelStatus, monitor: RouteMonitorControl,
                     run: (String) -> CommandResult) -> CommandResult {
    let result = run("up")
    // wg-quick starts the monitor before PostUp hooks, and a failing hook tears the tunnel down
    // without stopping it.
    if result.code != 0 && status() == .stopped { monitor.stop() }
    return result
}

private func disconnect(status: () -> TunnelStatus, monitor: RouteMonitorControl,
                        run: (String) -> CommandResult) -> (result: CommandResult, stopped: Bool) {
    // The monitor keeps running through down, as wg-quick expects, so hooks see the usual routes and DNS.
    let result = run("down")
    // wg-quick down also fails when the tunnel has already disappeared.
    let stopped = result.code == 0 || status() == .stopped
    if stopped { monitor.stop() }
    return (result, stopped)
}

/// The route monitor that `wg-quick up` backgrounds for one configuration.
///
/// The monitor only exits once it notices its utun interface is gone, and `wg-quick down` never
/// stops it. On a quick reconnect the next tunnel can get the same utun name first, so the old
/// monitor survives and keeps rewriting DNS. TERM, not KILL, lets its trap remove its routes and
/// restore DNS; waiting keeps that cleanup from hitting the next tunnel on the same utun name.
/// If the monitor is already in its own exit cleanup, TERM makes bash run the full cleanup again.
struct RouteMonitor: RouteMonitorControl {
    let pattern: String

    init(executable: String, paths: [String]) {
        // pkill -f matches a POSIX extended regex against the space-joined arguments.
        let special = Set("\\^$.|?*+()[{".unicodeScalars)
        let escape = { (text: String) in
            text.unicodeScalars.map { special.contains($0) ? "\\\($0)" : String($0) }.joined()
        }
        pattern = escape(executable + " up ") + "(" + paths.map(escape).joined(separator: "|") + ")$"
    }

    func stop() {
        // Freezes the monitor and its subshells so they start no new route or DNS commands.
        let selected = pids(["-f", pattern])
        signal("STOP", selected)
        // A selected subshell may have exec'd another command, such as netstat, before the signal.
        let monitors = pids(["-f", pattern])
        signal("CONT", selected.subtracting(monitors))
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
        // A monitor stuck past the wait must still not outlive its tunnel, nor its cleanup commands.
        if !waitBriefly({ pids(["-f", pattern]).isEmpty }) {
            let remaining = pids(["-f", pattern])
            signal("STOP", remaining)
            signal("KILL", remaining.union(pids(["-P", remaining.joined(separator: ","), "-f", "."])))
        }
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
