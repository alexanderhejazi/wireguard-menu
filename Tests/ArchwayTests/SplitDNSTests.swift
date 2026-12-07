import Foundation
import XCTest
import WireGuardCore
@testable import ArchwayHelper

final class SplitDNSTests: XCTestCase {
    func testDNSLinesAreRemovedFromInterfaceSectionOnly() {
        let configuration = """
        [Interface]
        Address = 10.45.0.3/32
        dns = 10.1.0.2, Prd.Example.dev.  # comment
        DNS=fd00::53 corp.example
        PostUp = echo DNS = kept

        [Peer]
        DNS = 10.9.9.9
        AllowedIPs = 10.1.0.0/16
        """
        let (sanitized, dns) = extractDNS(from: configuration)
        XCTAssertEqual(dns, SplitDNS(servers: ["prd.example.dev": ["10.1.0.2"], "corp.example": ["fd00::53"]]))
        XCTAssertEqual(sanitized, """
        [Interface]
        Address = 10.45.0.3/32
        PostUp = echo DNS = kept

        [Peer]
        DNS = 10.9.9.9
        AllowedIPs = 10.1.0.0/16
        """)
    }

    func testUnsafeValuesAreDropped() {
        let (_, dns) = extractDNS(from: "[Interface]\nDNS = 10.1.0.999, 10.1.0.2, ../../etc/hosts, a/b, ok-domain\n")
        XCTAssertEqual(dns, SplitDNS(servers: ["ok-domain": ["10.1.0.2"]]))
    }

    func testServersAnswerOnlyForDomainsOnTheirOwnLine() {
        let (_, dns) = extractDNS(from: """
            [Interface]
            DNS = 10.1.0.2, prd.example.dev
            DNS = 10.2.0.2, stg.example.dev
            DNS = 10.3.0.2
            """)
        XCTAssertEqual(dns, SplitDNS(servers: ["prd.example.dev": ["10.1.0.2"], "stg.example.dev": ["10.2.0.2"]]))
    }

    func testCRLFConfigurationsLoseTheirDNSLines() {
        let (sanitized, dns) = extractDNS(from: "[Interface]\r\nDNS = 10.1.0.2, prd.example.dev\r\nAddress = 10.45.0.3/32\r\n")
        XCTAssertEqual(sanitized, "[Interface]\nAddress = 10.45.0.3/32\n")
        XCTAssertEqual(dns, SplitDNS(servers: ["prd.example.dev": ["10.1.0.2"]]))
    }

    func testResolversAreScopedToTunnelAndLeaveOtherFilesAlone() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try "nameserver 127.0.0.1".write(to: directory.appendingPathComponent("test"), atomically: true, encoding: .utf8)
        let resolvers = ResolverFiles(directory: directory)

        try FileManager.default.createSymbolicLink(at: directory.appendingPathComponent("dangling.example"),
                                                   withDestinationURL: directory.appendingPathComponent("missing"))
        resolvers.install(SplitDNS(servers: ["prd.example.dev": ["10.1.0.2"], "test": ["10.1.0.2"],
                                             "dangling.example": ["10.1.0.2"]]), tunnel: "aws-prd")
        resolvers.install(SplitDNS(servers: ["prd.example.dev": ["10.44.0.1"], "stg.example.dev": ["10.44.0.1"]]),
                          tunnel: "aws-stg")
        resolvers.install(SplitDNS(), tunnel: "no-domain")

        let read = { (name: String) in try? String(contentsOf: directory.appendingPathComponent(name), encoding: .utf8) }
        XCTAssertEqual(read("prd.example.dev"), "# Managed by Archway for tunnel aws-prd\nnameserver 10.1.0.2\n")
        XCTAssertEqual(read("stg.example.dev"), "# Managed by Archway for tunnel aws-stg\nnameserver 10.44.0.1\n")
        XCTAssertEqual(read("test"), "nameserver 127.0.0.1")
        XCTAssertNotNil(try? FileManager.default.destinationOfSymbolicLink(atPath: directory.appendingPathComponent("dangling.example").path))
        let alias = directory.appendingPathComponent("alias.example")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: directory.appendingPathComponent("prd.example.dev"))

        resolvers.remove(tunnel: "aws-prd")
        XCTAssertNil(read("prd.example.dev"))
        XCTAssertNotNil(try? FileManager.default.destinationOfSymbolicLink(atPath: alias.path))
        XCTAssertNotNil(read("stg.example.dev"))

        resolvers.removeStale { $0 == "aws-stg" ? .unknown : .stopped }
        XCTAssertNotNil(read("stg.example.dev"))
        resolvers.removeStale { _ in .stopped }
        XCTAssertNil(read("stg.example.dev"))
        XCTAssertEqual(read("test"), "nameserver 127.0.0.1")
    }

    func testWGQuickReceivesCopyWithoutDNSAndResolversFollowTunnel() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let resolverDirectory = root.appendingPathComponent("resolver")
        let runtime = root.appendingPathComponent("runtime")
        try FileManager.default.createDirectory(at: resolverDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("aws-prd.conf").path
        try "[Interface]\nDNS = 10.1.0.2, prd.example.dev\n".write(toFile: path, atomically: true, encoding: .utf8)
        let resolvers = ResolverFiles(directory: resolverDirectory)
        let resolver = resolverDirectory.appendingPathComponent("prd.example.dev").path

        // A stopped tunnel's leftover resolver for the same domain must not block this one.
        resolvers.install(SplitDNS(servers: ["prd.example.dev": ["10.9.9.9"]]), tunnel: "old-prd")
        var received: (path: String, contents: String?, permissions: Int?, resolver: String?)?
        let up = runWGQuick("up", path: path, runtimeDirectory: runtime, resolvers: resolvers,
                            status: { $0.name == "aws-prd" ? .running("utun4") : .stopped }) { copy in
            received = (copy, try? String(contentsOfFile: copy, encoding: .utf8),
                        (try? FileManager.default.attributesOfItem(atPath: copy))?[.posixPermissions] as? Int,
                        try? String(contentsOfFile: resolver, encoding: .utf8))
            return CommandResult(code: 0, output: "")
        }
        // Not yet installed while wg-quick resolves the peer endpoints.
        XCTAssertNotEqual(received?.resolver, "# Managed by Archway for tunnel aws-prd\nnameserver 10.1.0.2\n")
        XCTAssertEqual(up.code, 0)
        XCTAssertEqual(received?.path, runtime.appendingPathComponent("aws-prd.conf").path)
        XCTAssertEqual(received?.contents, "[Interface]\n")
        XCTAssertEqual(received?.permissions, 0o600)
        XCTAssertFalse(FileManager.default.fileExists(atPath: received!.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: resolver))

        _ = runWGQuick("down", path: path, runtimeDirectory: runtime, resolvers: resolvers,
                       status: { _ in .running("utun4") }) { _ in CommandResult(code: 1, output: "") }
        XCTAssertTrue(FileManager.default.fileExists(atPath: resolver))
        _ = runWGQuick("down", path: path, runtimeDirectory: runtime, resolvers: resolvers,
                       status: { _ in .stopped }) { _ in CommandResult(code: 1, output: "") }
        XCTAssertFalse(FileManager.default.fileExists(atPath: resolver))
    }

    func testRejectedConnectLeavesActiveResolversAlone() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let resolverDirectory = root.appendingPathComponent("resolver")
        try FileManager.default.createDirectory(at: resolverDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("aws-prd.conf").path
        try "[Interface]\nDNS = 10.1.0.3, prd.example.dev\n".write(toFile: path, atomically: true, encoding: .utf8)
        let resolvers = ResolverFiles(directory: resolverDirectory)
        resolvers.install(SplitDNS(servers: ["prd.example.dev": ["10.1.0.2"]]), tunnel: "aws-prd")
        let resolver = resolverDirectory.appendingPathComponent("prd.example.dev").path
        let before = try String(contentsOfFile: resolver, encoding: .utf8)

        _ = runWGQuick("up", path: path, runtimeDirectory: root.appendingPathComponent("runtime"), resolvers: resolvers,
                       status: { _ in .running("utun4") }) { _ in CommandResult(code: 1, output: "already exists") }

        XCTAssertEqual(try String(contentsOfFile: resolver, encoding: .utf8), before)
    }
}
