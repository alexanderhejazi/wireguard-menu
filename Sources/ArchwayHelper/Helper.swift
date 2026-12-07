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
            let stopMonitors = { stopRouteMonitors(executable: executable, path: path) }
            let result: CommandResult
            switch action {
            case .up:
                // Clears monitors left behind by earlier sessions. Skipped while the tunnel runs,
                // because up then fails and the live tunnel would lose its routes and DNS.
                if !Tunnel(path: path).status().isRunning { stopMonitors() }
                result = run("up")
            case .down:
                stopMonitors()
                result = run("down")
            case .reconnect:
                result = reconnectTunnel(status: { Tunnel(path: path).status() }, stopRouteMonitors: stopMonitors, run: run)
            }
            reply(result.code, result.output)
        }
    }
}

func reconnectTunnel(status: () -> TunnelStatus, stopRouteMonitors: () -> Void,
                     run: (String) -> CommandResult) -> CommandResult {
    stopRouteMonitors()
    let disconnected = run("down")
    // wg-quick down also fails when the tunnel has already disappeared.
    guard disconnected.code == 0 || status() == .stopped else { return disconnected }
    return run("up")
}

/// Stops the route monitor that `wg-quick up` backgrounds for this configuration.
///
/// The monitor only exits once it notices its utun interface is gone, and `wg-quick down` never
/// stops it. On a quick reconnect the next tunnel can get the same utun name first, so the old
/// monitor survives and keeps rewriting DNS. TERM, not KILL, lets its trap remove its routes and
/// restore DNS; waiting keeps that cleanup from hitting the next tunnel on the same utun name.
func stopRouteMonitors(executable: String, path: String) {
    // pkill -f matches a POSIX extended regex against the space-joined arguments.
    let special = Set("\\^$.|?*+([{")
    let pattern = (executable + " up " + path).map { special.contains($0) ? "\\\($0)" : String($0) }.joined() + "$"
    guard runCommand("/usr/bin/pkill", arguments: ["-TERM", "-f", pattern]).code == 0 else { return }
    for _ in 0..<100 {
        if runCommand("/usr/bin/pgrep", arguments: ["-f", pattern]).code != 0 { return }
        usleep(100_000)
    }
    // A monitor stuck past 10 s must still not outlive its tunnel.
    _ = runCommand("/usr/bin/pkill", arguments: ["-KILL", "-f", pattern])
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
