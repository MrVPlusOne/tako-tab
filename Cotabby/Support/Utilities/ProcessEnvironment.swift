import Darwin
import Foundation

/// File overview:
/// Reads another process's environment variables, so Tako Tab can tell a Cotabby that is only an
/// XCTest host (unit tests, model evals) from a Cotabby install that would suggest in the same
/// fields. XCTest marks the processes it hosts tests in with `XCTestConfigurationFilePath`, and
/// nothing else in another app is as reliable: the host's bundle identifier, name and icon are the
/// real Cotabby's, and it may run from DerivedData or a temporary copy.
///
/// Why its own type: the kernel hands out a process's launch arguments and environment as one
/// packed buffer (`KERN_PROCARGS2`); the parsing is pure and tested apart from the `sysctl` call.
/// macOS answers only for processes of the same user, which every Cotabby the user runs is.
nonisolated enum ProcessEnvironment {
    /// The environment of the process `pid`, or nil when the kernel does not hand it out (another
    /// user's process, one that has exited).
    static func variables(ofProcess pid: pid_t) -> [String: String]? {
        var mib: [Int32] = [CTL_KERN, KERN_ARGMAX]
        var argumentMax: Int32 = 0
        var size = MemoryLayout<Int32>.size
        guard sysctl(&mib, 2, &argumentMax, &size, nil, 0) == 0, argumentMax > 0 else { return nil }

        var buffer = [UInt8](repeating: 0, count: Int(argumentMax))
        size = buffer.count
        mib = [CTL_KERN, KERN_PROCARGS2, pid]
        guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0 else { return nil }
        return variables(fromProcessArguments: buffer.prefix(size))
    }

    /// Parses a `KERN_PROCARGS2` buffer: the argument count (a 32-bit integer), the executable path,
    /// NUL padding, that many NUL-terminated arguments, then the `NAME=value` environment strings up
    /// to an empty string or the end. Nil for a buffer too short to hold the count.
    static func variables<Bytes: Collection>(fromProcessArguments bytes: Bytes) -> [String: String]?
    where Bytes.Element == UInt8 {
        let bytes = Array(bytes)
        guard bytes.count >= MemoryLayout<Int32>.size else { return nil }
        let argumentCount = bytes.prefix(4).enumerated().reduce(0) { $0 | Int($1.element) << (8 * $1.offset) }
        var index = 4
        // The executable path, then the NULs that pad it.
        while index < bytes.count, bytes[index] != 0 { index += 1 }
        while index < bytes.count, bytes[index] == 0 { index += 1 }

        var strings: [String] = []
        while index < bytes.count {
            let start = index
            while index < bytes.count, bytes[index] != 0 { index += 1 }
            if index == start { break }
            // A string that is not UTF-8 names no variable Cotabby looks for; it still counts as one.
            strings.append(String(bytes: bytes[start..<index], encoding: .utf8) ?? "")
            index += 1
        }

        var environment: [String: String] = [:]
        for entry in strings.dropFirst(argumentCount) {
            guard let separator = entry.firstIndex(of: "=") else { continue }
            environment[String(entry[..<separator])] = String(entry[entry.index(after: separator)...])
        }
        return environment
    }
}
