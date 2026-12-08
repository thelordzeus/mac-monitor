import Foundation
import PulseCore
import SwiftUI

extension Snapshot {
  func memoryQuestionContext(appID: AppStat.ID?) -> MemoryQuestionContext {
    func footprint(_ app: AppStat) -> MemoryQuestionContext.AppFootprint {
      .init(name: app.name, bytes: app.memory, processCount: app.processes.count)
    }
    let target: MemoryQuestionContext.Target
    if let appID {
      if let app = apps.first(where: { $0.id == appID && !$0.isSystem }) {
        target = .app(
          footprint(app), processBytes: app.processes.filter(\.accessible).map(\.memory),
          includesRestrictedProcesses: app.processes.contains { !$0.accessible })
      } else {
        target = .unavailable
      }
    } else {
      target = .system
    }
    let pressure: MemoryQuestionContext.Pressure
    switch self.pressure {
    case "Normal": pressure = .normal
    case "Elevated": pressure = .elevated
    case "Critical": pressure = .critical
    default: pressure = .unavailable
    }
    var sharedAppIDs = Set(appID.map { [$0] } ?? [])
    let rankedApps = apps.filter { !$0.isSystem && sharedAppIDs.insert($0.id).inserted }
    return MemoryQuestionContext(
      reading: .init(
        total: totalMemory, used: memoryUsed, available: availableMemory, apps: appMemory,
        wired: wired, compressed: compressed, reserved: reservedMemory, cached: cached, free: free,
        swap: swap, pressure: pressure),
      topApps: rankedApps.map(footprint), target: target)
  }
}

@MainActor final class MemoryQuestionSession: ObservableObject {
  enum Phase: Equatable {
    case ready, asking, cancelling, cancelled, failed(MemoryAssistantError)
  }

  @Published private(set) var snapshot: Snapshot
  @Published private(set) var appID: AppStat.ID?
  @Published private(set) var context: MemoryQuestionContext
  @Published private(set) var previous: MemoryQuestion.Exchange?
  @Published private(set) var phase = Phase.ready
  @Published var draft: String
  private let answer: @Sendable (MemoryQuestion) async throws -> String
  private var request: Task<Void, Never>?

  init(
    snapshot: Snapshot, appID: AppStat.ID?,
    answer: @escaping @Sendable (MemoryQuestion) async throws -> String = {
      try await CodexMemoryAssistant().answer($0)
    }
  ) {
    self.snapshot = snapshot
    self.appID = appID
    context = snapshot.memoryQuestionContext(appID: appID)
    draft = appID == nil ? MemoryQuestion.systemSuggestion : MemoryQuestion.appSuggestion
    self.answer = answer
  }

  deinit { request?.cancel() }

  var apps: [AppStat] {
    snapshot.apps.filter { !$0.isSystem }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
  }
  var targetMissing: Bool {
    guard let appID else { return false }
    return !snapshot.apps.contains { $0.id == appID && !$0.isSystem }
  }
  var hasSample: Bool { snapshot.totalMemory.isFinite && snapshot.totalMemory > 0 }
  var busy: Bool { phase == .asking || phase == .cancelling }
  var normalizedDraft: String { MemoryQuestion.normalizedQuestion(draft) }
  var canSend: Bool {
    let question = normalizedDraft
    return !busy && hasSample && !targetMissing && !question.isEmpty
      && question.utf8.count <= MemoryQuestion.questionLimit
  }

  func refresh(_ snapshot: Snapshot) {
    guard !busy else { return }
    self.snapshot = snapshot
    context = snapshot.memoryQuestionContext(appID: appID)
  }

  func selectApp(_ id: AppStat.ID?) {
    guard !busy && id != appID else { return }
    appID = id
    startOver()
    context = snapshot.memoryQuestionContext(appID: id)
  }

  func startOver() {
    guard !busy else { return }
    previous = nil
    phase = .ready
    draft = appID == nil ? MemoryQuestion.systemSuggestion : MemoryQuestion.appSuggestion
  }

  @discardableResult
  func send() -> Task<Void, Never>? {
    guard canSend else { return nil }
    let question: MemoryQuestion
    do {
      question = try MemoryQuestion(question: normalizedDraft, context: context, previous: previous)
    } catch {
      phase = .failed(error as? MemoryAssistantError ?? .unexpectedResponse)
      return nil
    }
    phase = .asking
    let task = Task { [weak self, answer] in
      do {
        let reply = try await answer(question)
        try Task.checkCancellation()
        self?.previous = .init(question: question.question, reply: reply)
        self?.draft = ""
        self?.phase = .ready
      } catch is CancellationError {
        self?.phase = .cancelled
      } catch {
        self?.phase = Task.isCancelled ? .cancelled
          : .failed(error as? MemoryAssistantError ?? .unexpectedResponse)
      }
      self?.request = nil
    }
    request = task
    return task
  }

  func cancel() {
    guard phase == .asking else { return }
    phase = .cancelling
    request?.cancel()
  }
}
