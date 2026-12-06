import Foundation
import XCTest
@testable import Cotabby

/// Reading another process's environment is how Tako Tab tells Cotabby's test host from a Cotabby
/// install: the parse of the kernel's packed buffer, and the live read of a real process.
@MainActor
final class ProcessEnvironmentTests: XCTestCase {
    func testParsesTheEnvironmentAfterTheArguments() throws {
        var bytes: [UInt8] = [2, 0, 0, 0]
        bytes += Array("/Applications/Cotabby.app/Contents/MacOS/Cotabby".utf8) + [0, 0, 0, 0]
        for string in ["Cotabby", "-cotabby-debug", "HOME=/Users/a", "XCTestConfigurationFilePath=/tmp/x.xctestconfiguration", "EMPTY="] {
            bytes += Array(string.utf8) + [0]
        }
        bytes += [0, 0, 0]

        let environment = try XCTUnwrap(ProcessEnvironment.variables(fromProcessArguments: bytes))
        XCTAssertEqual(environment["XCTestConfigurationFilePath"], "/tmp/x.xctestconfiguration")
        XCTAssertEqual(environment["HOME"], "/Users/a")
        XCTAssertEqual(environment["EMPTY"], "")
        XCTAssertNil(environment["-cotabby-debug"], "arguments are not variables")
        XCTAssertNil(ProcessEnvironment.variables(fromProcessArguments: [1, 0]))
    }

    /// This test runs in the test host, which XCTest marks; a process it starts is marked only when
    /// its environment says so.
    func testTellsTheTestHostFromAnotherProcess() throws {
        XCTAssertTrue(CotabbyAppEnvironment.isXCTestHost(processIdentifier: getpid()))

        let plain = try startSleep(environment: ["PATH": "/usr/bin:/bin"])
        defer { plain.terminate() }
        let marked = try startSleep(environment: ["XCTestConfigurationFilePath": "/tmp/eval.xctestconfiguration"])
        defer { marked.terminate() }

        XCTAssertEqual(ProcessEnvironment.variables(ofProcess: plain.processIdentifier)?["PATH"], "/usr/bin:/bin")
        XCTAssertFalse(CotabbyAppEnvironment.isXCTestHost(processIdentifier: plain.processIdentifier))
        XCTAssertTrue(CotabbyAppEnvironment.isXCTestHost(processIdentifier: marked.processIdentifier))
        XCTAssertNil(ProcessEnvironment.variables(ofProcess: -1))
    }

    private func startSleep(environment: [String: String]) throws -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sleep")
        process.arguments = ["30"]
        process.environment = environment
        try process.run()
        return process
    }
}
