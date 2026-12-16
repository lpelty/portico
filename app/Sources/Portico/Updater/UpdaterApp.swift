import AppKit
import SwiftUI

/// The app in updater mode (`--update`): one small window that runs the
/// update and shows its output; see `Updater`.
struct UpdaterApp: App {
    @NSApplicationDelegateAdaptor(UpdaterDelegate.self) private var delegate
    @StateObject private var runner = UpdateRunner()

    var body: some Scene {
        Window("Updating \(Updater.brandName())…", id: "updater") {
            UpdaterView(brand: Updater.brandName())
                .environmentObject(runner)
        }
        .windowResizability(.contentSize)
        .defaultSize(width: 560, height: 360)
    }
}

/// Like the main app's delegate: a bare executable asks to be a regular
/// app so its window shows. Closing the window quits.
@MainActor
final class UpdaterDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        let app = NSApplication.shared
        if app.activationPolicy() != .regular {
            app.setActivationPolicy(.regular)
        }
        app.activate()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}

/// "Updating Portico…": a spinner while the command runs, its output
/// as it arrives. On failure the log stays, what failed shows above it, and
/// the person can retry, copy the output or open the app (v0.35.3).
struct UpdaterView: View {
    let brand: String
    @EnvironmentObject private var runner: UpdateRunner
    /// Copy output was just pressed.
    @State private var copied = false

    private var problems: [String] { UpdateFailure.problems(in: runner.lines) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                if runner.state == .running || runner.state == .idle {
                    ProgressView().controlSize(.small)
                }
                Text(headline)
                    .scaledFont(14, weight: .semibold)
                    .foregroundStyle(Theme.text)
                Spacer()
            }
            if failed, !problems.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(problems.prefix(UpdateFailure.shown), id: \.self) { problem in
                        Text(problem)
                            .scaledFont(12)
                            .foregroundStyle(Theme.deny)
                            .textSelection(.enabled)
                            .lineLimit(4)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if let more = UpdateFailure.more(problems.count) {
                        Text(more)
                            .scaledFont(12)
                            .foregroundStyle(Theme.text2)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            UpdateLog(text: runner.output)
                .background(Theme.panel, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).stroke(Theme.border, lineWidth: 1))
                .frame(minHeight: 120)
            if failed {
                Text(UpdateFailure.footer)
                    .scaledFont(12)
                    .foregroundStyle(Theme.text2)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 8) {
                    Spacer()
                    Button("Open \(brand)") { Updater.reopenApp() }
                        .buttonStyle(PillButtonStyle(kind: .quiet))
                    Button(copied ? UpdateFailure.copied : UpdateFailure.copy) { copyOutput() }
                        .buttonStyle(PillButtonStyle(kind: .quiet))
                    Button(UpdateFailure.retry) { Task { await update() } }
                        .buttonStyle(PillButtonStyle(kind: .primary(Theme.accent)))
                        .keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(16)
        .frame(minWidth: 520, minHeight: 320)
        .background(Theme.window)
        .task {
            // v0.34.2: in front when it opens, and again once the app that
            // asked for the update has gone (its quit hands the front to
            // some other app). Not again if that app never quit: it may be
            // asking the person something.
            Updater.comeForward()
            if await Updater.whenGone(Updater.waitPid()) { Updater.comeForward() }
        }
        .task { await update() }
    }

    /// Run the update, the first time or again; the app opens once it worked.
    private func update() async {
        guard runner.state != .running else { return }
        copied = false
        if await runner.run() == .succeeded { Updater.reopenApp() }
    }

    private func copyOutput() {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(runner.output, forType: .string)
        copied = true
        Task {
            try? await Task.sleep(for: .seconds(2))
            copied = false
        }
    }

    private var failed: Bool {
        switch runner.state {
        case .failed, .couldNotStart: true
        default: false
        }
    }

    private var headline: String {
        switch runner.state {
        case .idle, .running: "Updating \(brand)…"
        case .succeeded: "Updated. Opening \(brand)…"
        case .failed, .couldNotStart: "The update did not finish"
        }
    }
}

/// The update's output as one text (v0.35.3): selectable across lines, as
/// separate rows were not. It follows the end while the end is in view.
struct UpdateLog: NSViewRepresentable {
    let text: String
    @Environment(\.textScale) private var textScale

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        scroll.drawsBackground = false
        scroll.hasHorizontalScroller = false
        if let view = scroll.documentView as? NSTextView {
            view.isEditable = false
            view.isSelectable = true
            view.isRichText = false
            view.drawsBackground = false
            view.textContainerInset = NSSize(width: 4, height: 8)
            view.setAccessibilityLabel("Update output")
        }
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let view = scroll.documentView as? NSTextView, let storage = view.textStorage else { return }
        let old = view.string
        guard old != text else { return }
        let atEnd = scroll.contentView.bounds.maxY >= view.frame.maxY - 24
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: 11 * textScale, weight: .regular),
            .foregroundColor: NSColor(Theme.text),
        ]
        if !old.isEmpty, text.hasPrefix(old) {
            // Only what is new: a selection made meanwhile stays.
            storage.append(NSAttributedString(string: String(text.dropFirst(old.count)), attributes: attributes))
        } else {
            storage.setAttributedString(NSAttributedString(string: text, attributes: attributes))
        }
        guard atEnd else { return }
        view.scrollToEndOfDocument(nil)
        // Again once the window is laid out: a failure's lines and buttons make the log shorter.
        DispatchQueue.main.async { view.scrollToEndOfDocument(nil) }
    }
}
