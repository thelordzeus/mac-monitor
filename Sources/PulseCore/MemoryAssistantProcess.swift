import Darwin
import Foundation

struct MemoryAssistantInvocation: Sendable {
  struct InputHandshake: Sendable {
    let afterResponseID: Int
    let nextInput: Data
    let closeAfterResponseID: Int
  }

  let executable: URL
  let arguments: [String]
  let directory: URL
  let environment: [String: String]
  var input = Data()
  var handshake: InputHandshake?
  var timeout: TimeInterval = 10
}

struct MemoryAssistantProcessResult: Sendable {
  let status: Int32
  let output: Data
  let diagnostics: Data
}

enum MemoryAssistantProcess {
  static let outputLimit = 128 * 1024
  static let diagnosticLimit = 32 * 1024

  static func run(_ invocation: MemoryAssistantInvocation) async throws -> MemoryAssistantProcessResult {
    let cancellation = Cancellation()
    let result = try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { continuation in
        DispatchQueue.global(qos: .userInitiated).async {
          continuation.resume(with: Result { try invoke(invocation, cancellation: cancellation) })
        }
      }
    } onCancel: {
      cancellation.cancel()
    }
    try Task.checkCancellation()
    return result
  }

  private static func invoke(
    _ invocation: MemoryAssistantInvocation, cancellation: Cancellation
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
    var handshake = invocation.handshake
    var written = 0
    var inputOpen = true
    var stdoutData = Data()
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
      if inputOpen && written == pendingInput.count {
        if let next = handshake {
          if !responses(to: next.afterResponseID, in: stdoutData).isEmpty {
            pendingInput = next.nextInput
            written = 0
            handshake = nil
          }
        } else if invocation.handshake.map({
          !responses(to: $0.closeAfterResponseID, in: stdoutData).isEmpty
        }) ?? true {
          try? writer.close()
          inputOpen = false
        }
      }
      if !stdoutOpen && !stderrOpen && !process.isRunning {
        completed = true
        return MemoryAssistantProcessResult(
          status: process.terminationStatus, output: stdoutData, diagnostics: stderrData)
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

  static func responses(to id: Int, in output: Data) -> [Data] {
    struct ResponseID: Decodable { let id: Int? }
    let decoder = JSONDecoder()
    return output.split(separator: 0x0a).compactMap { line in
      let data = Data(line)
      return (try? decoder.decode(ResponseID.self, from: data))?.id == id ? data : nil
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
