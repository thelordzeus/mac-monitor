import AppKit
import PulseCore
import SwiftUI
import Testing

@testable import MacMonitor

@MainActor struct MemoryQuestionFlowTests {
  @Test func entryPointsUseTheSameSnapshotAndDoNotSendBeforeAsking() async throws {
    let snapshot = Self.snapshot()
    let provider = Provider()
    let general = MemoryQuestionSession(snapshot: snapshot, appID: nil) { try await provider.reply($0) }
    let targeted = MemoryQuestionSession(snapshot: snapshot, appID: snapshot.apps[1].id) {
      try await provider.reply($0)
    }
    #expect(general.draft == MemoryQuestion.systemSuggestion)
    #expect(targeted.draft == MemoryQuestion.appSuggestion)
    #expect(!general.context.summary.contains("Selected app"))
    #expect(targeted.context.summary.contains("Selected app: Example Editor"))
    #expect(await provider.requests.isEmpty)
    let request = try #require(targeted.send())
    await request.value
    let sent = try #require(await provider.requests.first)
    #expect(sent.context.summary == targeted.context.summary)
    #expect(sent.context.summary.contains("13312 MiB used of 16384 MiB, 3072 MiB available"))
    #expect(sent.context.summary.contains("Reserved: 2048 MiB"))
    #expect(sent.context.summary.contains("Largest process footprints within this app: 2048 MiB, 128 MiB"))
    #expect(sent.context.summary.contains("restricted readings"))
    for privateValue in ["PRIVATE", "voice", "system command", "123456"] {
      #expect(!sent.context.summary.contains(privateValue))
    }
    #expect(targeted.previous?.question == MemoryQuestion.appSuggestion)
    #expect(targeted.draft.isEmpty)
    #expect(targeted.phase == .ready)
  }

  @Test func followUpSendsOneExchangeAndChangingTargetsClearsIt() async throws {
    let provider = Provider()
    let snapshot = Self.snapshot()
    let session = MemoryQuestionSession(snapshot: snapshot, appID: nil) { try await provider.reply($0) }
    let first = try #require(session.send())
    await first.value
    let previous = try #require(session.previous)
    session.draft = "Should I check again later?"
    let followUp = try #require(session.send())
    await followUp.value
    #expect(await provider.requests.last?.previous == previous)
    session.selectApp(snapshot.apps[0].id)
    #expect(session.previous == nil)
    #expect(session.draft == MemoryQuestion.appSuggestion)
    #expect(session.context.summary.contains("Selected app: Example Browser"))
    var refreshed = snapshot
    refreshed.apps.removeFirst()
    refreshed.swap *= 2
    session.refresh(refreshed)
    #expect(session.targetMissing)
    #expect(session.context.summary.contains("Swap used: 1024 MiB"))
    #expect(session.context.summary.contains("selected app is absent"))
    #expect(session.send() == nil)
    session.selectApp(nil)
    #expect(session.canSend)
  }

  @Test func selectedAppUsesOneNameSlotAndStableIdentityDeduplicatesTheRanking() throws {
    var snapshot = Self.snapshot()
    let template = snapshot.apps[0]
    snapshot.apps = (1...7).map { rank in
      var app = template
      app.id = "/PRIVATE/Ranked-\(rank).app"
      app.name = "Ranked Example \(rank)"
      app.processes = [template.processes[0]]
      app.processes[0].memory = Double(rank) * 1_048_576
      return app
    }
    var repeated = snapshot.apps[6]
    repeated.name = "Duplicate Group"
    snapshot.apps.append(repeated)
    for selected in [snapshot.apps[0], snapshot.apps[6]] {
      let summary = snapshot.memoryQuestionContext(appID: selected.id).summary
      let groups = summary.split(whereSeparator: \.isNewline).filter { $0.contains("Ranked Example") }
      #expect(groups.count == 5)
      #expect(groups.filter { $0.contains(selected.name) }.count == 1)
      #expect(summary.contains("Selected app: \(selected.name)"))
      #expect(!summary.contains("Duplicate Group"))
      #expect(!summary.contains("/PRIVATE"))
    }
  }

  @Test func draftValidationAndSentQuestionUseTheTrimmedText() async throws {
    let provider = Provider()
    let session = MemoryQuestionSession(snapshot: Self.snapshot(), appID: nil) { try await provider.reply($0) }
    session.draft = "   \n"
    #expect(!session.canSend)
    session.draft = String(repeating: "a", count: MemoryQuestion.questionLimit + 1)
    #expect(!session.canSend)
    let valid = String(repeating: "a", count: 990)
    session.draft = "      " + valid + "     "
    #expect(session.canSend)
    #expect(session.normalizedDraft == valid)
    let task = try #require(session.send())
    await task.value
    #expect(await provider.requests.first?.question == valid)
  }

  @Test func cancellationAndRetryPreserveTheApprovedDraft() async throws {
    let provider = Provider()
    await provider.setFailure(.network)
    let session = MemoryQuestionSession(snapshot: Self.snapshot(), appID: nil) { try await provider.reply($0) }
    let failed = try #require(session.send())
    await failed.value
    #expect(session.phase == .failed(.network))
    #expect(session.draft == MemoryQuestion.systemSuggestion)
    #expect(session.canSend)

    await provider.setFailure(nil)
    await provider.setSlow(true)
    let pending = try #require(session.send())
    #expect(session.phase == .asking)
    #expect(session.send() == nil)
    session.cancel()
    #expect(session.phase == .cancelling)
    await pending.value
    #expect(session.phase == .cancelled)
    #expect(session.previous == nil)
    #expect(session.canSend)

    await provider.setSlow(false)
    let retry = try #require(session.send())
    await retry.value
    #expect(session.phase == .ready)
    #expect(session.previous?.reply == Self.exampleReply)
  }

  @Test(.enabled(if: ProcessInfo.processInfo.environment["MAC_PULSE_RENDER_MEMORY_ASSISTANT"] != nil))
  func renderNativeAssistantWithFictionalReadings() async throws {
    _ = NSApplication.shared
    let path = try #require(ProcessInfo.processInfo.environment["MAC_PULSE_RENDER_MEMORY_ASSISTANT"])
    let folder = URL(fileURLWithPath: path, isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

    let snapshot = Self.snapshot()
    let session = MemoryQuestionSession(snapshot: snapshot, appID: snapshot.apps[0].id) { _ in Self.exampleReply }
    let task = try #require(session.send())
    await task.value
    session.draft = "What should I check next?"
    let view = MemoryQuestionView(session: session, refresh: {})
    let png = try await Self.capture(view, size: NSSize(width: 786, height: 590))
    try png.write(to: folder.appendingPathComponent("memory-assistant.png"))

    let store = MonitorStore(start: false)
    store.snapshot = snapshot
    store.snapshot.apps.removeAll(where: \.isSystem)
    store.selectedTab = .memory
    store.tabOrder = MonitorTab.allCases
    store.hiddenTabs = []
    store.pinnedApps = []
    store.liveSamples = (0..<36).map { index in
      var point = snapshot.sample
      point.timestamp -= Double(35 - index) * 3
      point.memory -= Double((35 - index) / 7) * 220_000_000
      return point
    }
    store.search = ""
    let size = NSSize(width: 1260, height: 840)
    let dashboard = DashboardView(store: store).environmentObject(store)
      .frame(width: size.width, height: size.height)
    try await Self.capture(dashboard, size: size).write(to: folder.appendingPathComponent("memory.png"))
  }

  private static func capture<Content: View>(_ content: Content, size: NSSize) async throws -> Data {
    let frame = NSRect(origin: NSPoint(x: -10_000, y: -10_000), size: size)
    let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    defer { window.close() }
    let host = NSHostingView(rootView: content)
    window.contentView = host
    window.orderBack(nil)
    try await Task.sleep(for: .milliseconds(200))
    host.layoutSubtreeIfNeeded()
    let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
    host.cacheDisplay(in: host.bounds, to: bitmap)
    return try #require(bitmap.representation(using: .png, properties: [:]))
  }

  private static func snapshot() -> Snapshot {
    let gib = 1_073_741_824.0
    func process(_ pid: Int32, _ bytes: Double, accessible: Bool = true) -> ProcessStat {
      ProcessStat(
        pid: pid, parent: 123456, uid: 123456, start: 123456, name: "PRIVATE voice --command",
        path: "/PRIVATE/private-project/executable", cpu: 12, memory: bytes, read: 0, write: 0,
        gpu: nil, power: nil, accessible: accessible)
    }
    func app(_ name: String, _ processes: [ProcessStat], system: Bool = false) -> AppStat {
      AppStat(
        id: "/PRIVATE/\(name).app", name: name, bundlePath: "/PRIVATE/\(name).app",
        processes: processes, icon: nil, isSystem: system)
    }
    var snapshot = Snapshot()
    snapshot.totalMemory = 16 * gib
    snapshot.appMemory = 8 * gib
    snapshot.wired = 2 * gib
    snapshot.compressed = gib
    snapshot.cached = 2 * gib
    snapshot.free = gib
    snapshot.swap = gib / 2
    snapshot.pressure = "Elevated"
    snapshot.gpuName = "Example GPU"
    snapshot.uptime = 4260
    snapshot.date = Date(timeIntervalSince1970: 1_800_000_000)
    snapshot.apps = [
      app("Example Browser", [process(1, 2 * gib), process(2, gib), process(3, gib / 2), process(4, gib / 2)]),
      app("Example Editor", [process(5, 2 * gib), process(6, gib / 8), process(7, 0, accessible: false)]),
      app("Example Mail", [process(8, gib / 2)]),
      app("Example Music", [process(9, gib / 4)]),
      app("PRIVATE system command", [process(10, 20 * gib)], system: true),
    ]
    snapshot.processCount = 10
    return snapshot
  }

  nonisolated private static let exampleReply = """
    Example Browser has a 4 GiB footprint across four processes. Its largest process accounts for 2 GiB. The other processes account for the rest, which can be normal when a browser separates tabs and background work.

    Pressure is elevated and 512 MiB of swap is in use. If the Mac feels slow, close an unused tab and compare pressure and the browser’s footprint after a few minutes. This snapshot alone cannot establish a leak.
    """

  private actor Provider {
    private(set) var requests: [MemoryQuestion] = []
    var failure: MemoryAssistantError?
    var slow = false

    func setFailure(_ error: MemoryAssistantError?) { failure = error }
    func setSlow(_ value: Bool) { slow = value }

    func reply(_ question: MemoryQuestion) async throws -> String {
      requests.append(question)
      if slow { try await Task.sleep(for: .seconds(30)) }
      if let failure { throw failure }
      return MemoryQuestionFlowTests.exampleReply
    }
  }
}
