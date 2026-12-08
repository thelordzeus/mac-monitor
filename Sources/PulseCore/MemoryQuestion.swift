import Foundation

public struct MemoryQuestionContext: Sendable {
  public enum Pressure: String, Sendable {
    case normal = "Normal"
    case elevated = "Elevated"
    case critical = "Critical"
    case unavailable = "Unavailable"
  }

  public struct Reading: Sendable {
    public let total, used, available, apps, wired, compressed, reserved, cached, free, swap: Double
    public let pressure: Pressure

    public init(
      total: Double, used: Double, available: Double, apps: Double, wired: Double, compressed: Double,
      reserved: Double, cached: Double, free: Double, swap: Double, pressure: Pressure
    ) {
      self.total = total
      self.used = used
      self.available = available
      self.apps = apps
      self.wired = wired
      self.compressed = compressed
      self.reserved = reserved
      self.cached = cached
      self.free = free
      self.swap = swap
      self.pressure = pressure
    }
  }

  public struct AppFootprint: Sendable {
    public let name: String
    public let bytes: Double
    public let processCount: Int

    public init(name: String, bytes: Double, processCount: Int) {
      self.name = Self.displayName(name)
      self.bytes = bytes
      self.processCount = processCount
    }

    private static func displayName(_ name: String) -> String {
      // Only a short display label is eligible. Process names and paths are never passed here.
      let label = name.trimmingCharacters(in: .whitespaces)
      let allowed = CharacterSet.alphanumerics.union(.nonBaseCharacters)
        .union(CharacterSet(charactersIn: " ._+-–’'()&"))
      guard !label.isEmpty, label.unicodeScalars.allSatisfy(allowed.contains) else {
        return "Unnamed app"
      }
      return String(String.UnicodeScalarView(label.unicodeScalars.prefix(40)))
    }
  }

  public enum Target: Sendable {
    case system
    case app(AppFootprint, processBytes: [Double], includesRestrictedProcesses: Bool)
    case unavailable
  }

  public static let topAppLimit = 5
  public static let processLimit = 4
  public let summary: String

  public init(reading: Reading, topApps: [AppFootprint], target: Target = .system) {
    func memory(_ bytes: Double) -> String {
      guard bytes.isFinite, bytes >= 0 else { return "unavailable" }
      return String(format: "%.0f MiB", locale: Locale(identifier: "en_US_POSIX"), bytes / 1_048_576)
    }
    func appLine(_ app: AppFootprint) -> String {
      let count = max(0, app.processCount)
      return "\(app.name): \(memory(app.bytes)) · \(count) \(count == 1 ? "process" : "processes")"
    }
    var lines = [
      "RAM: \(memory(reading.used)) used of \(memory(reading.total)), \(memory(reading.available)) available",
      "App: \(memory(reading.apps)) · Wired: \(memory(reading.wired)) · Compressed: \(memory(reading.compressed))",
      "Reserved: \(memory(reading.reserved)) · Cached: \(memory(reading.cached)) · Free: \(memory(reading.free))",
      "Memory pressure: \(reading.pressure.rawValue) · Swap used: \(memory(reading.swap))",
    ]
    let rankedLimit: Int
    switch target {
    case .system:
      rankedLimit = Self.topAppLimit
    case .app(let app, let processBytes, let restricted):
      rankedLimit = Self.topAppLimit - 1
      lines.append("Selected app: \(appLine(app))")
      let largest = processBytes.filter { $0.isFinite && $0 > 0 }.sorted(by: >)
        .prefix(Self.processLimit).map(memory)
      if !largest.isEmpty {
        lines.append("Largest process footprints within this app: \(largest.joined(separator: ", "))")
      }
      if restricted { lines.append("Some processes have restricted readings.") }
    case .unavailable:
      rankedLimit = Self.topAppLimit
      lines.append("The selected app is absent from this memory sample.")
    }
    let top = topApps.filter { $0.bytes.isFinite && $0.bytes > 0 }.sorted { $0.bytes > $1.bytes }
      .prefix(rankedLimit)
    if !top.isEmpty {
      lines.append("Largest app groups (including helpers):")
      lines += top.map(appLine)
    }
    summary = lines.joined(separator: "\n")
  }
}

public struct MemoryQuestion: Sendable {
  public struct Exchange: Sendable, Equatable {
    public let question: String
    public let reply: String

    public init(question: String, reply: String) {
      self.question = question
      self.reply = reply
    }
  }

  public static let systemSuggestion = "Why is my memory usage high?"
  public static let appSuggestion = "Why is this app using so much memory?"
  public static let questionLimit = 1_000
  static let replyLimit = 6_000
  static let inputLimit = 16_384
  public let question: String
  public let context: MemoryQuestionContext
  public let previous: Exchange?

  public static func normalizedQuestion(_ text: String) -> String {
    text.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  public init(question: String, context: MemoryQuestionContext, previous: Exchange? = nil) throws {
    let question = Self.normalizedQuestion(question)
    guard !question.isEmpty else { throw MemoryAssistantError.emptyQuestion }
    guard question.utf8.count <= Self.questionLimit,
      (previous?.question.utf8.count ?? 0) <= Self.questionLimit,
      (previous?.reply.utf8.count ?? 0) <= Self.replyLimit
    else { throw MemoryAssistantError.questionTooLong }
    self.question = question
    self.context = context
    self.previous = previous
  }

  func encoded() throws -> Data {
    var payload = ["question": question, "memory_readings": context.summary]
    if let previous {
      payload["previous_question"] = previous.question
      payload["previous_reply"] = previous.reply
    }
    let data = try JSONEncoder().encode(payload)
    guard data.count <= Self.inputLimit else { throw MemoryAssistantError.questionTooLong }
    return data
  }
}

public enum MemoryAssistantError: Error, Equatable {
  case emptyQuestion, questionTooLong
  case missingCLI, unsupportedCLI, isolationUnavailable, managedCLI
  case signInRequired, subscriptionRequired, loginUnavailable, unsupportedAccount, loginChanged
  case launchFailed, network, usageLimit, timedOut, responseTooLarge, unexpectedResponse, toolActivity
}
