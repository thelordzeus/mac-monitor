import PulseCore
import SwiftUI

struct MemoryQuestionDestination: Identifiable {
  let id = UUID()
  var appID: AppStat.ID? = nil
}

@MainActor struct MemoryQuestionSheet: View {
  @ObservedObject var store: MonitorStore
  @StateObject private var session: MemoryQuestionSession

  init(store: MonitorStore, destination: MemoryQuestionDestination) {
    self.store = store
    _session = StateObject(wrappedValue: MemoryQuestionSession(
      snapshot: store.snapshot, appID: destination.appID))
  }

  var body: some View {
    MemoryQuestionView(session: session, refresh: { session.refresh(store.snapshot) })
      .onDisappear { session.cancel() }
  }
}

@MainActor struct MemoryQuestionView: View {
  @ObservedObject var session: MemoryQuestionSession
  var refresh: () -> Void
  @Environment(\.dismiss) private var dismiss
  private var accent: Color { MonitorTab.memory.color }

  var body: some View {
    VStack(alignment: .leading, spacing: 18) {
      header
      Picker("Ask about", selection: Binding(get: { session.appID }, set: { session.selectApp($0) })) {
        Text("This Mac").tag(nil as AppStat.ID?)
        if session.targetMissing {
          Text("Selected app unavailable").tag(session.appID)
        }
        ForEach(session.apps) { app in
          Text("\(app.name) · \(Format.memory(app.memory))").tag(Optional(app.id))
        }
      }.frame(maxWidth: 395, alignment: .leading).disabled(session.busy)
      HStack(alignment: .top, spacing: 16) {
        VStack(alignment: .leading, spacing: 14) {
          conversation
          composer
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
        readings.frame(width: 306)
      }
    }
    .padding(24)
    .frame(width: 786, height: 590)
    .background(Color.window)
    .foregroundStyle(.white)
    .environment(\.colorScheme, .dark)
  }

  private var header: some View {
    HStack(spacing: 12) {
      Image(systemName: "memorychip")
        .font(.system(size: 19, weight: .medium)).foregroundStyle(accent)
        .frame(width: 42, height: 42)
        .background(accent.opacity(0.16), in: RoundedRectangle(cornerRadius: 12))
        .accessibilityHidden(true)
      VStack(alignment: .leading, spacing: 4) {
        Text("Ask about memory").font(.system(size: 23, weight: .semibold))
          .accessibilityAddTraits(.isHeader)
        Text("Codex · ChatGPT subscription").font(.system(size: 12)).foregroundStyle(Color.muted)
      }
      Spacer()
      Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
    }
  }

  private var conversation: some View {
    VStack(alignment: .leading, spacing: 10) {
      HStack {
        Text("Conversation").font(.system(size: 13, weight: .semibold))
          .accessibilityAddTraits(.isHeader)
        Spacer()
        if session.previous != nil {
          Button("Start over") { session.startOver() }.controlSize(.small).disabled(session.busy)
        }
      }
      if let previous = session.previous {
        ScrollView {
          VStack(alignment: .leading, spacing: 9) {
            Text(verbatim: previous.question).font(.system(size: 13, weight: .semibold))
            Text(verbatim: previous.reply).font(.system(size: 13)).textSelection(.enabled)
              .fixedSize(horizontal: false, vertical: true)
          }.frame(maxWidth: .infinity, alignment: .leading)
        }.id(previous.reply)
      } else {
        Text("Get an explanation of the memory snapshot and what to check next.")
          .font(.system(size: 13)).foregroundStyle(Color.muted)
      }
    }
    .padding(14)
    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    .background(Color.surface, in: RoundedRectangle(cornerRadius: 14))
  }

  private var composer: some View {
    VStack(alignment: .leading, spacing: 8) {
      let label = session.previous == nil ? "Question" : "Follow-up question"
      Text(label).font(.system(size: 12, weight: .semibold))
      TextField(label, text: $session.draft, axis: .vertical)
        .textFieldStyle(.plain).lineLimit(2...3).padding(9)
        .background(Color.surface, in: RoundedRectangle(cornerRadius: 8))
        .accessibilityLabel(label).disabled(session.busy)
      if session.normalizedDraft.utf8.count > MemoryQuestion.questionLimit {
        Text("Shorten the question to send it.").font(.system(size: 11)).foregroundStyle(.orange)
      }
      status
      HStack(spacing: 8) {
        if session.draft != suggestion && !session.busy {
          Button(suggestion) { session.draft = suggestion }
            .buttonStyle(.plain).foregroundStyle(accent).font(.system(size: 12))
        }
        Spacer(minLength: 5)
        if session.busy {
          Button("Cancel") { session.cancel() }.disabled(session.phase == .cancelling)
        } else {
          Button(sendTitle) { session.send() }
            .keyboardShortcut(.return, modifiers: .command)
            .buttonStyle(.borderedProminent).tint(accent).disabled(!session.canSend)
        }
      }
    }
  }

  private var readings: some View {
    VStack(alignment: .leading, spacing: 10) {
      HStack {
        Text("Shared with Codex").font(.system(size: 13, weight: .semibold))
          .accessibilityAddTraits(.isHeader)
        Spacer()
        Button(action: refresh) {
          Image(systemName: "arrow.clockwise")
        }
        .accessibilityLabel("Refresh memory readings").help("Refresh memory readings")
        .disabled(session.busy).controlSize(.small)
      }
      if session.hasSample {
        Text("Sampled at \(session.snapshot.date.formatted(date: .omitted, time: .standard))")
          .font(.system(size: 11)).foregroundStyle(Color.muted)
        ScrollView {
          Text(verbatim: session.context.summary)
            .font(.system(size: 11)).lineSpacing(4).textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
        }.scrollIndicators(.visible)
      } else {
        Text("Memory readings are unavailable. Refresh after Mac Pulse has collected a sample.")
          .font(.system(size: 12)).foregroundStyle(Color.muted)
          .frame(maxHeight: .infinity, alignment: .topLeading)
      }
      Divider()
      Text(session.previous == nil
        ? "Asking shares your question and the readings above with OpenAI."
        : "A follow-up shares your question, the readings above, and the previous question and reply with OpenAI.")
        .font(.system(size: 11)).foregroundStyle(Color.muted).fixedSize(horizontal: false, vertical: true)
    }
    .padding(14)
    .frame(maxHeight: .infinity, alignment: .topLeading)
    .background(Color.surface, in: RoundedRectangle(cornerRadius: 14))
  }

  @ViewBuilder private var status: some View {
    switch session.phase {
    case .ready:
      if session.targetMissing {
        Text("This app is no longer in the sample. Refresh or choose another app.")
          .font(.system(size: 12)).foregroundStyle(.orange)
      }
    case .asking, .cancelling:
      ProgressView(session.phase == .asking ? "Waiting for Codex…" : "Cancelling…")
        .controlSize(.small).font(.system(size: 12))
    case .cancelled:
      Text("Request cancelled.").font(.system(size: 12)).foregroundStyle(Color.muted)
    case .failed(let error):
      Text(error.memoryQuestionMessage).font(.system(size: 12)).foregroundStyle(.orange)
        .fixedSize(horizontal: false, vertical: true)
    }
  }

  private var suggestion: String {
    if session.previous != nil { return "What should I check next?" }
    return session.appID == nil ? "Does swap indicate a problem?" : "How much do the helpers contribute?"
  }

  private var sendTitle: String {
    switch session.phase {
    case .cancelled, .failed: return "Retry with Codex"
    default: return "Ask Codex"
    }
  }
}

private extension MemoryAssistantError {
  var memoryQuestionMessage: String {
    switch self {
    case .emptyQuestion, .questionTooLong:
      return "Enter a short question. You can start over to clear the previous exchange."
    case .missingCLI:
      return "Codex CLI was not found. Install the official CLI in Homebrew or ~/.local/bin, then run codex login in Terminal."
    case .unsupportedCLI:
      return "This Mac Pulse build supports Codex CLI \(CodexMemoryAssistant.supportedVersion). Install that version or update Mac Pulse."
    case .isolationUnavailable:
      return "Mac Pulse could not start Codex in isolation. Check that the official CLI runs in Terminal and try again."
    case .managedCLI:
      return "This Mac uses managed Codex settings. Mac Pulse cannot verify an isolated memory session with those settings."
    case .signInRequired, .subscriptionRequired:
      return "Run codex login in Terminal and choose Sign in with ChatGPT using the default CLI login storage."
    case .loginUnavailable:
      return "Mac Pulse could not verify your Codex login. Check codex login status in Terminal, then retry."
    case .unsupportedAccount:
      return "Use a personal ChatGPT account with the standard OpenAI endpoint. Check your active account in Codex in Terminal."
    case .loginChanged:
      return "Your Codex login changed during the check. Confirm the active account in Terminal, then retry."
    case .network:
      return "Codex could not reach OpenAI. Check your connection and try again."
    case .usageLimit:
      return "Codex reported a usage limit. Check your ChatGPT plan’s Codex usage and try again later."
    case .timedOut:
      return "Codex took too long to answer. Retry when your connection is available."
    case .responseTooLarge:
      return "Codex returned more than Mac Pulse can display. Ask for a shorter explanation."
    case .toolActivity:
      return "Codex reported tool activity. The reply was discarded. Check for a Mac Pulse update before retrying."
    case .launchFailed, .unexpectedResponse:
      return "Codex did not return a memory explanation. Check codex login status in Terminal and try again."
    }
  }
}
