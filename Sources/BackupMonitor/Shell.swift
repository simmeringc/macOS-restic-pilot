import Foundation

/// Runs a command off the main thread. stdout and stderr are kept apart (restic writes JSON to
/// stdout and warnings to stderr) and read concurrently so neither pipe can fill up and stall.
enum Shell {
    struct Result: Sendable {
        let status: Int32
        let output: String
        let errorOutput: String
    }

    /// `environment` is added to (and overrides) this process's environment. `input` is written to
    /// the command's stdin, which keeps a secret out of its arguments, where `ps` could see it.
    static func run(_ executable: String, _ arguments: [String],
                    environment: [String: String] = [:], input: Data? = nil) async -> Result {
        let handle = ProcessHandle(executable: executable, arguments: arguments, environment: environment)
        let stdin = input == nil ? nil : Pipe()
        if let stdin { handle.process.standardInput = stdin }
        else { handle.process.standardInput = FileHandle.nullDevice }
        return await withTaskCancellationHandler {
            guard await blocking({ handle.start() }) else {
                return Result(status: -1, output: "", errorOutput: handle.launchError ?? "cancelled")
            }
            // Drain both outputs even while writing stdin. A child may fill a pipe before it reads.
            async let stdout = blocking { handle.stdout.fileHandleForReading.readDataToEndOfFile() }
            async let stderr = blocking { handle.stderr.fileHandleForReading.readDataToEndOfFile() }
            if let input, let writer = stdin?.fileHandleForWriting {
                await blocking {
                    // Cancellation can close the child's read end during a write.
                    _ = fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1)
                    try? writer.write(contentsOf: input)
                    try? writer.close()
                }
            }
            let (output, errors) = await (stdout, stderr)
            await blocking { handle.exited.wait() }
            return Result(status: handle.process.terminationStatus,
                          output: String(decoding: output, as: UTF8.self),
                          errorOutput: String(decoding: errors, as: UTF8.self))
        } onCancel: {
            handle.terminate()
        }
    }
}

extension Shell {
    /// Keep blocking pipe reads and process waits off the cooperative executor.
    private static func blocking<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { continuation in
            DispatchQueue.global().async { continuation.resume(returning: work()) }
        }
    }

    /// Runs a long command and hands each stdout line to `onLine` as it arrives. Cancelling the
    /// calling task terminates the process.
    static func stream(_ executable: String, _ arguments: [String],
                       environment: [String: String] = [:],
                       onLine: @escaping @Sendable (String) async -> Void) async -> Result {
        let handle = ProcessHandle(executable: executable, arguments: arguments, environment: environment)
        return await withTaskCancellationHandler {
            await Task.detached {
                guard handle.start() else { return Result(status: -1, output: "", errorOutput: handle.launchError ?? "cancelled") }
                async let errorData = blocking { handle.stderr.fileHandleForReading.readDataToEndOfFile() }
                do {
                    for try await line in handle.stdout.fileHandleForReading.bytes.lines { await onLine(line) }
                } catch {}
                let errors = await errorData
                await blocking { handle.exited.wait() }
                return Result(status: handle.process.terminationStatus, output: "",
                              errorOutput: String(decoding: errors, as: UTF8.self))
            }.value
        } onCancel: {
            handle.terminate()
        }
    }

    /// The process plus a cancelled flag, so a cancel that lands before launch still stops it.
    private final class ProcessHandle: @unchecked Sendable {
        let process = Process()
        let stdout = Pipe(), stderr = Pipe()
        let exited: ExitSignal
        private let lock = NSLock()
        private var cancelled = false
        private(set) var launchError: String?

        init(executable: String, arguments: [String], environment: [String: String]) {
            if !environment.isEmpty {
                process.environment = ProcessInfo.processInfo.environment.merging(environment) { $1 }
            }
            process.executableURL = URL(filePath: executable)
            process.arguments = arguments
            process.standardOutput = stdout
            process.standardError = stderr
            exited = ExitSignal(process)
        }

        func start() -> Bool {
            lock.lock(); defer { lock.unlock() }
            guard !cancelled else { return false }
            do { try process.run(); return true } catch { launchError = error.localizedDescription; return false }
        }

        func terminate() {
            lock.lock(); defer { lock.unlock() }
            cancelled = true
            if process.isRunning { process.terminate() }
        }
    }
}

/// Waits for a process to exit. `Process.waitUntilExit()` waits for an exit notification on the
/// current thread's run loop; on a Swift concurrency thread that notification can be missed and
/// the wait never returns even though the process is gone. The termination handler, set before
/// launch, always runs.
final class ExitSignal: @unchecked Sendable {
    private let semaphore = DispatchSemaphore(value: 0)

    init(_ process: Process) {
        process.terminationHandler = { [semaphore] _ in semaphore.signal() }
    }

    func wait() { semaphore.wait() }
}

/// State of one launchd job, read from `launchctl print`.
struct JobState: Equatable {
    var loaded = false
    var running = false
    var runs = 0
    var lastExit: Int?

    static func read(label: String) async -> JobState {
        let result = await Shell.run("/bin/launchctl", ["print", "gui/\(getuid())/\(label)"])
        guard result.status == 0 else { return JobState() }
        var state = JobState(loaded: true)
        for line in result.output.split(separator: "\n") {
            let text = line.trimmingCharacters(in: .whitespaces)
            if text.hasPrefix("state = ") { state.running = state.running || text == "state = running" }
            if text.hasPrefix("runs = ") { state.runs = Int(text.dropFirst(7)) ?? 0 }
            if text.hasPrefix("last exit code = ") { state.lastExit = Int(text.dropFirst(17)) }
        }
        return state
    }
}
