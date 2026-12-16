import Foundation

/// Thread-safe accumulator that splits an incoming byte stream into UTF-8 lines.
final class LineBuffer: @unchecked Sendable {
    private var buffer = Data()
    private let lock = NSLock()

    func append(_ data: Data) -> [String] {
        lock.lock(); defer { lock.unlock() }
        buffer.append(data)
        var lines: [String] = []
        while let nl = buffer.firstIndex(of: 0x0A) {
            let line = Data(buffer[buffer.startIndex..<nl])
            buffer = Data(buffer[buffer.index(after: nl)...])
            if let s = String(data: line, encoding: .utf8) {
                lines.append(s)
            }
        }
        return lines
    }

    func flush() -> String? {
        lock.lock(); defer { lock.unlock() }
        if buffer.isEmpty { return nil }
        let s = String(data: buffer, encoding: .utf8)
        buffer.removeAll()
        return s
    }
}

private final class StreamingProcess: @unchecked Sendable {
    private let lock = NSLock()
    private var process: Process?
    private var cancelled = false

    func start(_ process: Process) throws {
        try lock.withLock {
            guard !cancelled else { throw CancellationError() }
            try process.run()
            self.process = process
        }
    }

    func cancel() {
        lock.withLock {
            cancelled = true
            if let process, process.isRunning { process.terminate() }
        }
    }

    func finish() {
        lock.withLock { process = nil }
    }
}

/// Helpers for running command-line tools via `Process`.
enum ShellRunner {
    /// Runs a command and returns all stdout/stderr lines. Does not throw on a
    /// non-zero exit code (callers inspect output themselves); only throws when
    /// the process cannot be launched.
    static func collect(command: String, arguments: [String], cwd: URL? = nil) async throws -> [String] {
        var lines: [String] = []
        for try await line in stream(command: command, arguments: arguments, cwd: cwd, throwOnNonZero: false) {
            lines.append(line)
        }
        return lines
    }

    /// Runs a command and yields stdout/stderr lines as they arrive.
    static func stream(
        command: String,
        arguments: [String],
        cwd: URL? = nil,
        throwOnNonZero: Bool = true,
        environment: [String: String]? = nil,
        includeStandardError: Bool = true
    ) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { continuation in
            let running = StreamingProcess()
            continuation.onTermination = { termination in
                if case .cancelled = termination { running.cancel() }
            }
            Task.detached(priority: .userInitiated) {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: command)
                process.arguments = arguments
                if let cwd { process.currentDirectoryURL = cwd }
                if let environment {
                    process.environment = ProcessInfo.processInfo.environment.merging(environment) { _, override in override }
                }

                let pipe = Pipe()
                process.standardOutput = pipe
                process.standardError = includeStandardError ? pipe : FileHandle.nullDevice

                let handle = pipe.fileHandleForReading
                do {
                    try running.start(process)
                } catch {
                    continuation.finish(throwing: error)
                    return
                }
                try? pipe.fileHandleForWriting.close()
                defer {
                    running.finish()
                    try? handle.close()
                }
                let lineBuffer = LineBuffer()
                do {
                    // One reader drains the pipe through EOF before the stream
                    // finishes, so process exit cannot race the last callback.
                    while let data = try handle.read(upToCount: 16_384), !data.isEmpty {
                        for line in lineBuffer.append(data) { continuation.yield(line) }
                    }
                } catch {
                    running.cancel()
                    continuation.finish(throwing: error)
                    return
                }
                if let remaining = lineBuffer.flush() {
                    continuation.yield(remaining)
                }
                process.waitUntilExit()
                let status = process.terminationStatus
                if status != 0 && throwOnNonZero {
                    continuation.finish(throwing: BuildError.processFailed(command: (process.executableURL?.lastPathComponent ?? command), exitCode: status))
                } else {
                    continuation.finish()
                }
            }
        }
    }
}
