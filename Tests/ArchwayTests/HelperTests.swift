import Foundation
import XCTest
import WireGuardCore
@testable import ArchwayHelper

final class HelperTests: XCTestCase {
    func testReconnectStopsRouteMonitorsBeforeDisconnectingAndReturnsConnectResult() {
        var commands: [String] = []
        let result = reconnectTunnel(status: { .running("utun42") }, stopRouteMonitors: { commands.append("stop") }) { command in
            commands.append(command)
            return command == "down"
                ? CommandResult(code: 0, output: "Disconnected")
                : CommandResult(code: 1, output: "Connection failed")
        }
        XCTAssertEqual(commands, ["stop", "down", "up"])
        XCTAssertEqual(result.code, 1)
        XCTAssertEqual(result.output, "Connection failed")
    }

    func testReconnectConnectsWhenTunnelHasAlreadyStopped() {
        var commands: [String] = []
        let result = reconnectTunnel(status: { .stopped }, stopRouteMonitors: {}) { command in
            commands.append(command)
            return CommandResult(code: command == "down" ? 1 : 0, output: command)
        }
        XCTAssertEqual(commands, ["down", "up"])
        XCTAssertEqual(result.code, 0)
    }

    func testReconnectStopsOnDisconnectFailureUnlessTunnelIsStopped() {
        for status in [TunnelStatus.running("utun42"), .unknown] {
            var commands: [String] = []
            let result = reconnectTunnel(status: { status }, stopRouteMonitors: {}) { command in
                commands.append(command)
                return CommandResult(code: 1, output: "Disconnect failed")
            }
            XCTAssertEqual(commands, ["down"])
            XCTAssertEqual(result.code, 1)
            XCTAssertEqual(result.output, "Disconnect failed")
        }
    }

    func testStoppingRouteMonitorsTerminatesOnlyThatConfigurationsMonitor() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let configurations = directory.appendingPathComponent("Application Support")
        try FileManager.default.createDirectory(at: configurations, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        // Stands in for wg-quick's monitor: a TERM trap that restores DNS, a route listener, and
        // DNS writes still running in a child when the signal arrives.
        let executable = directory.appendingPathComponent("wg-quick").path
        try """
            trap 'echo restored >> "$2.dns"; exit 0' TERM
            exec 19< <(exec route -n monitor)
            echo $! > "$2.listener"
            touch "$2.started"
            while true; do
                sh -c 'sleep 1; echo tunnel >> "$1"' sh "$2.dns" &
                wait $!
            done
            """.write(toFile: executable, atomically: true, encoding: .utf8)
        let path = configurations.appendingPathComponent("office.conf").path
        let others = ["officeXconf", "office.conf.old"].map { configurations.appendingPathComponent($0).path }
        let monitors = try ([path] + others).map { configuration in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/bash")
            process.arguments = [executable, "up", configuration]
            try process.run()
            return process
        }
        let listener = { (configuration: String) in
            Int32((try? String(contentsOfFile: configuration + ".listener", encoding: .utf8))?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? "") ?? 0
        }
        defer {
            for (monitor, configuration) in zip(monitors, [path] + others) {
                monitor.terminate()
                monitor.waitUntilExit()
                if listener(configuration) > 0 { kill(listener(configuration), SIGTERM) }
            }
        }
        for configuration in [path] + others {
            XCTAssertTrue(eventually { FileManager.default.fileExists(atPath: configuration + ".started") })
        }

        stopRouteMonitors(executable: executable, path: path)

        XCTAssertTrue(eventually { !monitors[0].isRunning })
        usleep(1_000_000) // Lets a write that escaped the drain land.
        let dns = try String(contentsOfFile: path + ".dns", encoding: .utf8)
        XCTAssertEqual(dns.split(separator: "\n").last, "restored")
        XCTAssertTrue(eventually { kill(listener(path), 0) != 0 })
        XCTAssertTrue(monitors.dropFirst().allSatisfy(\.isRunning))
    }

    private func eventually(_ condition: () -> Bool) -> Bool {
        for _ in 0..<50 {
            if condition() { return true }
            usleep(100_000)
        }
        return condition()
    }

    func testOnlyConfigurationPathsWithinClientHomeAreAccepted() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let escape = directory.appendingPathComponent("outside")
        try FileManager.default.createSymbolicLink(at: escape, withDestinationURL: URL(fileURLWithPath: "/etc"))

        XCTAssertTrue(validateConfigurationPath(directory.appendingPathComponent("office.conf").path, home: directory))
        XCTAssertFalse(validateConfigurationPath(escape.appendingPathComponent("office.conf").path, home: directory))
        XCTAssertFalse(validateConfigurationPath(directory.path + "/../office.conf", home: directory))
        XCTAssertFalse(validateConfigurationPath(directory.path + "-other/office.conf", home: directory))
        XCTAssertFalse(validateConfigurationPath(directory.path + "/office.txt", home: directory))
    }

    func testHelperRejectsUnsupportedCommandsAndOutsidePaths() async {
        let helper = HelperSession(home: URL(fileURLWithPath: "/Users/example"), commands: DispatchQueue(label: "test"))
        for (path, action) in [("/Users/example/office.conf", "up; id"), ("/etc/office.conf", "up")] {
            let code = await withCheckedContinuation { continuation in
                helper.change(path, action: action) { code, _ in continuation.resume(returning: code) }
            }
            XCTAssertEqual(code, -1)
        }
    }

    func testHelperReturnsStatusForEachRequestedPath() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let path = home.appendingPathComponent("missing.conf").path
        let helper = HelperSession(home: home, commands: DispatchQueue(label: "test"))
        let data = await withCheckedContinuation { continuation in
            helper.statuses([path, path, "/etc/outside.conf"]) { continuation.resume(returning: $0) }
        }
        let result = try JSONDecoder().decode([String: TunnelStatus].self, from: data)
        XCTAssertEqual(result[path], .stopped)
        XCTAssertEqual(result["/etc/outside.conf"], .unknown)
    }

    func testXPCRejectsClientsWithWrongSignature() async {
        let delegate = HelperDelegate(clientRequirement: "identifier \"not.this.app\"")
        let listener = NSXPCListener.anonymous()
        listener.delegate = delegate
        listener.resume()
        defer { listener.invalidate() }
        let connection = NSXPCConnection(listenerEndpoint: listener.endpoint)
        connection.remoteObjectInterface = NSXPCInterface(with: WireGuardHelperProtocol.self)
        connection.resume()
        defer { connection.invalidate() }
        let rejected = expectation(description: "Wrong client signature is rejected")
        let proxy = connection.remoteObjectProxyWithErrorHandler { _ in rejected.fulfill() } as! WireGuardHelperProtocol
        proxy.statuses([]) { _ in XCTFail("Unauthenticated request reached helper") }
        await fulfillment(of: [rejected], timeout: 5)
        withExtendedLifetime(delegate) {}
    }
}
