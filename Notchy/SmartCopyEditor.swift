import SwiftUI
import AppKit

/// Holds the copy being reviewed. The clipboard always mirrors `text`, so
/// whatever the editor shows is what will paste, edits included.
@Observable
final class SmartCopyController {
    static let shared = SmartCopyController()

    struct Pending: Identifiable {
        let id = UUID()
        let original: String
        let cleaned: String
    }

    private(set) var pending: Pending?
    var showOriginal = false {
        didSet {
            guard let pending, showOriginal != oldValue else { return }
            text = showOriginal ? pending.original : pending.cleaned
        }
    }
    var text = "" {
        didSet { if pending != nil { writeClipboard(text) } }
    }

    private weak var returnFocusTo: NSView?

    func present(original: String, cleaned: String, from view: NSView) {
        returnFocusTo = view
        showOriginal = false
        pending = Pending(original: original, cleaned: cleaned)
        text = cleaned
    }

    func dismiss() {
        pending = nil
        if let view = returnFocusTo {
            view.window?.makeFirstResponder(view)
        }
    }

    private func writeClipboard(_ string: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(string, forType: .string)
    }
}

/// Card shown over the terminal after copying a wrapped multi-line selection.
struct SmartCopyEditor: View {
    @Bindable var controller: SmartCopyController
    @FocusState private var editorFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "doc.on.clipboard")
                    .font(.system(size: 11, weight: .semibold))
                Text("Copied — line breaks cleaned up. Edit if needed.")
                    .font(.system(size: 11, weight: .medium))
                Spacer()
                Picker("", selection: $controller.showOriginal) {
                    Text("Cleaned").tag(false)
                    Text("Original").tag(true)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                .controlSize(.small)
            }
            .foregroundColor(.white.opacity(0.85))

            TextEditor(text: $controller.text)
                .font(.system(size: 11, design: .monospaced))
                .scrollContentBackground(.hidden)
                .padding(6)
                .background(Color.black.opacity(0.35))
                .clipShape(RoundedRectangle(cornerRadius: 6))
                .focused($editorFocused)
                .frame(minHeight: 80, maxHeight: 220)

            HStack {
                Text("The clipboard always holds the text above.")
                    .font(.system(size: 10))
                    .foregroundColor(.white.opacity(0.45))
                Spacer()
                Button("Done") { controller.dismiss() }
                    .keyboardShortcut(.escape, modifiers: [])
            }
            .controlSize(.small)
        }
        .padding(12)
        .background(Color(nsColor: NSColor(white: 0.17, alpha: 0.98)))
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.white.opacity(0.12)))
        .shadow(color: .black.opacity(0.5), radius: 12, y: 4)
        .padding(14)
        .onAppear { editorFocused = true }
    }
}
