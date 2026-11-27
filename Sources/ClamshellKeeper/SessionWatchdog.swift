import ClamshellKeeperCore
import Darwin
import Foundation

enum SessionWatchdogError: LocalizedError {
    case executableNotFound
    case didNotBecomeReady
    case protocolViolation
    case activationTimedOut
    case activationBaselineNotOff
    case activationFailed

    var errorDescription: String? {
        switch self {
        case .executableNotFound:
            return "ClamshellKeeperWatchdog could not be found in the app bundle."
        case .didNotBecomeReady:
            return "ClamshellKeeperWatchdog did not become ready within 2 seconds."
        case .protocolViolation:
            return "ClamshellKeeperWatchdog returned an invalid control message."
        case .activationTimedOut:
            return "ClamshellKeeperWatchdog did not finish activation safely."
        case .activationBaselineNotOff:
            return "SleepDisabled changed before activation. The external setting was left untouched."
        case .activationFailed:
            return "ClamshellKeeperWatchdog could not verify the managed activation."
        }
    }
}

private final class WatchdogLifecycle: @unchecked Sendable {
    private let lock = NSLock()
    private var expectedExit = false
    private let exited = DispatchSemaphore(value: 0)
    private let unexpectedExit: @Sendable () -> Void

    init(unexpectedExit: @escaping @Sendable () -> Void) {
        self.unexpectedExit = unexpectedExit
    }

    func markExpectedExit() {
        lock.lock()
        expectedExit = true
        lock.unlock()
    }

    func processDidExit() {
        lock.lock()
        let shouldNotify = !expectedExit
        lock.unlock()
        exited.signal()
        if shouldNotify {
            unexpectedExit()
        }
    }

    func waitForExit(timeout: TimeInterval) -> Bool {
        exited.wait(timeout: .now() + timeout) == .success
    }
}

final class SessionWatchdog: @unchecked Sendable {
    private let process: Process
    private let input: Pipe
    private let output: Pipe
    private let leaseID: UUID
    private let lifecycle: WatchdogLifecycle
    private var responseDecoder = LineFrameDecoder()
    private var pendingResponses: [String] = []

    init(
        lease: ManagedSessionLease,
        leaseURL: URL,
        onUnexpectedExit: @escaping @Sendable () -> Void = {}
    ) throws {
        guard let executableURL = Self.executableURL() else {
            throw SessionWatchdogError.executableNotFound
        }

        process = Process()
        input = Pipe()
        output = Pipe()
        leaseID = lease.id
        lifecycle = WatchdogLifecycle(unexpectedExit: onUnexpectedExit)

        process.executableURL = executableURL
        process.arguments = [leaseURL.path, lease.id.uuidString, String(lease.ownerPID)]
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.terminationHandler = { [lifecycle] _ in
            lifecycle.processDidExit()
        }

        Self.closeOnExec(input.fileHandleForWriting.fileDescriptor)
        Self.closeOnExec(output.fileHandleForReading.fileDescriptor)
        // The watchdog may exit (e.g. emergency Off after a failed activation)
        // before Process.isRunning observes it. A later CANCEL must then fail
        // with EPIPE instead of SIGPIPE killing the app (exit code 141).
        _ = Darwin.fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        try process.run()

        // The child receives only its duplicated stdin/stdout descriptors.
        // Closing these app-side duplicates makes EOF an immediate crash signal.
        try? input.fileHandleForReading.close()
        try? output.fileHandleForWriting.close()

        do {
            let frame = try readFrame(timeout: 2)
            guard frame == "READY v1 \(lease.id.uuidString)" else {
                throw SessionWatchdogError.protocolViolation
            }
        } catch {
            lifecycle.markExpectedExit()
            process.terminate()
            try? input.fileHandleForWriting.close()
            try? output.fileHandleForReading.close()
            if error is SessionWatchdogError {
                throw error
            }
            throw SessionWatchdogError.didNotBecomeReady
        }
    }

    var isRunning: Bool {
        process.isRunning
    }

    /// The watchdog, not the app, owns the managed ON transition. If the app
    /// disappears while pmset is running, the watchdog observes EOF only after
    /// that transition finishes and immediately performs its emergency Off.
    func activate() throws {
        try send("ACTIVATE v1 \(leaseID.uuidString)")

        let frame: String
        do {
            frame = try readFrame(timeout: 12)
        } catch {
            throw SessionWatchdogError.activationTimedOut
        }

        switch frame {
        case "ACTIVE v1 \(leaseID.uuidString)":
            return
        case "EXTERNAL v1 \(leaseID.uuidString)":
            throw SessionWatchdogError.activationBaselineNotOff
        case "ERROR v1 \(leaseID.uuidString)":
            throw SessionWatchdogError.activationFailed
        default:
            throw SessionWatchdogError.protocolViolation
        }
    }

    func cancel() {
        lifecycle.markExpectedExit()
        if process.isRunning {
            try? send("CANCEL v1 \(leaseID.uuidString)")
        }
        try? input.fileHandleForWriting.close()
        try? output.fileHandleForReading.close()
    }

    func prepareForExpectedExit() {
        lifecycle.markExpectedExit()
    }

    @discardableResult
    func cancelAndWait(timeout: TimeInterval = 2) -> Bool {
        cancel()
        if !process.isRunning {
            return true
        }
        return lifecycle.waitForExit(timeout: timeout)
    }

    private func send(_ frame: String) throws {
        try input.fileHandleForWriting.write(contentsOf: Data("\(frame)\n".utf8))
    }

    private func readFrame(timeout: TimeInterval) throws -> String {
        let deadline = Date().addingTimeInterval(timeout)

        while true {
            if !pendingResponses.isEmpty {
                return pendingResponses.removeFirst()
            }

            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 0 else {
                throw SessionWatchdogError.activationTimedOut
            }

            var descriptor = pollfd(
                fd: output.fileHandleForReading.fileDescriptor,
                events: Int16(POLLIN | POLLHUP),
                revents: 0
            )
            let milliseconds = Int32(min(remaining * 1_000, Double(Int32.max)).rounded(.up))
            let pollResult = Darwin.poll(&descriptor, 1, milliseconds)
            if pollResult == 0 {
                throw SessionWatchdogError.activationTimedOut
            }
            if pollResult < 0 {
                if errno == EINTR { continue }
                throw SessionWatchdogError.protocolViolation
            }

            if descriptor.revents & Int16(POLLIN) != 0 {
                // Not FileHandle.read(upToCount:): it may block until the full
                // count or EOF arrives, which stalls until the watchdog exits.
                var bytes = [UInt8](repeating: 0, count: 512)
                let count = Darwin.read(descriptor.fd, &bytes, bytes.count)
                if count < 0, errno == EINTR { continue }
                guard count > 0 else {
                    throw SessionWatchdogError.protocolViolation
                }
                let data = Data(bytes.prefix(count))
                do {
                    pendingResponses.append(contentsOf: try responseDecoder.append(data))
                } catch {
                    throw SessionWatchdogError.protocolViolation
                }
                continue
            }

            if descriptor.revents & Int16(POLLHUP) != 0 {
                throw SessionWatchdogError.protocolViolation
            }
        }
    }

    private static func closeOnExec(_ descriptor: Int32) {
        let flags = Darwin.fcntl(descriptor, F_GETFD)
        if flags >= 0 {
            _ = Darwin.fcntl(descriptor, F_SETFD, flags | FD_CLOEXEC)
        }
    }

    private static func executableURL() -> URL? {
        let bundled = Bundle.main.bundleURL
            .appendingPathComponent("Contents/Helpers", isDirectory: true)
            .appendingPathComponent("ClamshellKeeperWatchdog", isDirectory: false)
        if FileManager.default.isExecutableFile(atPath: bundled.path) {
            return bundled
        }

        let sibling = URL(fileURLWithPath: CommandLine.arguments[0])
            .deletingLastPathComponent()
            .appendingPathComponent("ClamshellKeeperWatchdog", isDirectory: false)
        if FileManager.default.isExecutableFile(atPath: sibling.path) {
            return sibling
        }

        return nil
    }
}
