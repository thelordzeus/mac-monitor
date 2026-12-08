import Darwin
import Foundation

struct MemoryAssistantInvocation: Sendable {
  let executable: URL
  let arguments: [String]
  let directory: URL
  let environment: [String: String]
  var input = Data()
  var timeout: TimeInterval = 10
}

struct MemoryAssistantProcessResult: Sendable {
  let status: Int32
  let output: Data
  let diagnostics: Data
  var reply: String?
}

enum MemoryAssistantProcess {
  enum Action {
    case send(Data)
    case complete(String)
  }

  typealias ReceiveLine = (Data, Data) throws -> Action?
  // Construct the stateful receiver on the same worker as the subprocess I/O.
  typealias Conversation = @Sendable () -> ReceiveLine

  static let outputLimit = 128 * 1024
  static let diagnosticLimit = 32 * 1024

  static func run(
    _ invocation: MemoryAssistantInvocation, conversation: Conversation? = nil
  ) async throws -> MemoryAssistantProcessResult {
    let cancellation = Cancellation()
    let result = try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { continuation in
        DispatchQueue.global(qos: .userInitiated).async {
          continuation.resume(with: Result {
            try invoke(invocation, cancellation: cancellation, receiveLine: conversation?())
          })
        }
      }
    } onCancel: {
      cancellation.cancel()
    }
    try Task.checkCancellation()
    return result
  }

  private static func invoke(
    _ invocation: MemoryAssistantInvocation, cancellation: Cancellation, receiveLine: ReceiveLine?
  ) throws -> MemoryAssistantProcessResult {
    guard !cancellation.isCancelled else { throw CancellationError() }
    let process = Process()
    let input = Pipe()
    let output = Pipe()
    let diagnostics = Pipe()
    process.executableURL = invocation.executable
    process.arguments = invocation.arguments
    process.currentDirectoryURL = invocation.directory
    process.environment = invocation.environment
    process.standardInput = input
    process.standardOutput = output
    process.standardError = diagnostics

    let writer = input.fileHandleForWriting
    let stdout = output.fileHandleForReading
    let stderr = diagnostics.fileHandleForReading
    defer {
      try? writer.close()
      try? stdout.close()
      try? stderr.close()
    }
    for fd in [writer.fileDescriptor, stdout.fileDescriptor, stderr.fileDescriptor] {
      guard fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else { throw MemoryAssistantError.launchFailed }
    }
    // A CLI that exits before consuming stdin must never deliver SIGPIPE to Mac Pulse.
    guard fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1) == 0 else {
      throw MemoryAssistantError.launchFailed
    }
    let deadline = ProcessInfo.processInfo.systemUptime + invocation.timeout
    do { try process.run() } catch { throw MemoryAssistantError.launchFailed }
    let pid = process.processIdentifier
    let hasOwnGroup = getpgid(pid) == pid
    var completed = false
    defer {
      if !completed {
        if hasOwnGroup { _ = kill(-pid, SIGKILL) }
        if process.isRunning { _ = kill(pid, SIGKILL) }
        process.waitUntilExit()
      }
    }

    var pendingInput = invocation.input
    var written = 0
    var inputOpen = true
    var stdoutData = Data()
    var lineStart = 0
    var reply: String?
    var stderrData = Data()
    var stdoutOpen = true
    var stderrOpen = true
    var buffer = [UInt8](repeating: 0, count: 4096)
    while true {
      if cancellation.isCancelled { throw CancellationError() }
      if ProcessInfo.processInfo.systemUptime >= deadline { throw MemoryAssistantError.timedOut }
      if inputOpen && written < pendingInput.count {
        let count = pendingInput.withUnsafeBytes { bytes in
          Darwin.write(writer.fileDescriptor, bytes.baseAddress!.advanced(by: written), bytes.count - written)
        }
        if count > 0 { written += count }
        if count < 0 && errno != EAGAIN && errno != EINTR {
          try? writer.close()
          inputOpen = false
        }
      }
      if stdoutOpen {
        stdoutOpen = try read(stdout.fileDescriptor, into: &stdoutData, limit: outputLimit, buffer: &buffer)
      }
      if stderrOpen {
        stderrOpen = try read(stderr.fileDescriptor, into: &stderrData, limit: diagnosticLimit, buffer: &buffer)
      }
      if let receiveLine {
        while let newline = stdoutData[lineStart...].firstIndex(of: 0x0a) {
          let line = Data(stdoutData[lineStart..<newline])
          lineStart = newline + 1
          if let action = try receiveLine(line, stderrData) {
            guard inputOpen else { throw MemoryAssistantError.unexpectedResponse }
            switch action {
            case .send(let message):
              // A single server event can arrive before a previous write fully drains.
              pendingInput.removeFirst(written)
              written = 0
              pendingInput.append(message)
            case .complete(let text):
              reply = text
              try? writer.close()
              inputOpen = false
            }
          }
        }
      } else if inputOpen && written == pendingInput.count {
        try? writer.close()
        inputOpen = false
      }
      if !stdoutOpen && !stderrOpen && !process.isRunning {
        completed = true
        return MemoryAssistantProcessResult(
          status: process.terminationStatus, output: receiveLine == nil ? stdoutData : Data(),
          diagnostics: stderrData, reply: reply)
      }
      var descriptors: [pollfd] = []
      if stdoutOpen { descriptors.append(pollfd(fd: stdout.fileDescriptor, events: Int16(POLLIN), revents: 0)) }
      if stderrOpen { descriptors.append(pollfd(fd: stderr.fileDescriptor, events: Int16(POLLIN), revents: 0)) }
      if inputOpen && written < pendingInput.count {
        descriptors.append(pollfd(fd: writer.fileDescriptor, events: Int16(POLLOUT), revents: 0))
      }
      _ = poll(&descriptors, nfds_t(descriptors.count), 25)
    }
  }

  private static func read(
    _ fd: Int32, into data: inout Data, limit: Int, buffer: inout [UInt8]
  ) throws -> Bool {
    let count = Darwin.read(fd, &buffer, buffer.count)
    if count > 0 {
      guard data.count + count <= limit else { throw MemoryAssistantError.responseTooLarge }
      data.append(contentsOf: buffer.prefix(count))
      return true
    }
    if count == 0 { return false }
    guard errno == EAGAIN || errno == EINTR else { throw MemoryAssistantError.launchFailed }
    return true
  }

  private final class Cancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    var isCancelled: Bool { lock.withLock { cancelled } }
    func cancel() { lock.withLock { cancelled = true } }
  }
}
