import Foundation

/// Small utility to run external commands and capture stdout.
/// Used for discovery (ps, lsof, sqlite3) and CLI invocations (agy) which must
/// run off the main and Swift cooperative threads.
enum ProcessRunner {
    struct Result: Sendable {
        let stdout: Data
        let exitCode: Int32
        let terminationReason: Process.TerminationReason

        var succeeded: Bool {
            terminationReason == .exit && exitCode == 0
        }

        var trimmedStdout: String? {
            String(data: stdout, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    /// Runs the command and returns raw stdout + termination status, or nil if the process could not launch.
    static func run(
        executable: String,
        arguments: [String],
        timeout: TimeInterval = 15
    ) -> Result? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice

        let pipe = Pipe()
        process.standardOutput = pipe
        // Discard stderr: it is never drained, so a child writing more than
        // the pipe buffer (~64KB) would block on write and deadlock us.
        process.standardError = FileHandle.nullDevice

        guard (try? process.run()) != nil else { return nil }

        // Watchdog: terminate a runaway child instead of hanging forever in
        // readDataToEndOfFile()/waitUntilExit().
        let watchdog = DispatchWorkItem { process.terminate() }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout, execute: watchdog)

        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        watchdog.cancel()

        return Result(
            stdout: data,
            exitCode: process.terminationStatus,
            terminationReason: process.terminationReason
        )
    }

    /// Runs the command and returns trimmed stdout, or nil on failure/timeout.
    static func captureOutput(
        executable: String,
        arguments: [String],
        timeout: TimeInterval = 15
    ) -> String? {
        guard let result = run(executable: executable, arguments: arguments, timeout: timeout),
              result.succeeded else { return nil }
        return result.trimmedStdout
    }
}