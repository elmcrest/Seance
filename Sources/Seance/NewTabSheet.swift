import AppKit
import SeanceCore
import SwiftUI

@MainActor
func presentNewTabPicker(
    in window: NSWindow,
    attachments: SessionAttachments,
    newTerminal: (() -> Void)? = nil,
    onCancel: (() -> Void)? = nil,
    onDismiss: (() -> Void)? = nil,
    resume: @escaping (AgentSession, SessionLaunch) -> Void
) {
    guard window.attachedSheet == nil else { return }
    let panel = NSPanel(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: false)
    panel.title = newTerminal == nil ? "Open Conversation" : "New Session"
    func dismiss() {
        window.endSheet(panel)
    }
    let picker = NewTabPicker(
        providers: ["claude": ClaudeSessionProvider(), "codex": CodexSessionProvider()],
        attachments: attachments,
        onNewTerminal: newTerminal.map { action in
            { dismiss(); action() }
        },
        onResume: { session, launch in
            dismiss()
            resume(session, launch)
        },
        onCancel: {
            dismiss()
            onCancel?()
        }
    )
    let host = NSHostingController(rootView: picker)
    panel.contentViewController = host
    panel.setContentSize(host.view.fittingSize)
    window.beginSheet(panel) { _ in
        panel.orderOut(nil)
        panel.contentViewController = nil
        onDismiss?()
    }
}
