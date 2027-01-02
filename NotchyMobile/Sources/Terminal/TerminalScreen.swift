import PhotosUI
import SwiftTerm
import SwiftUI

/// A tab's live terminal.
struct TerminalScreen: View {
    var macId: UUID
    var tabId: UUID

    var body: some View {
        if let connection = ConnectionManager.shared.connection(macId) {
            TerminalScreenContent(connection: connection, tabId: tabId)
        } else {
            ContentUnavailableView("Mac Not Found", systemImage: "laptopcomputer.slash")
        }
    }
}

private struct TerminalScreenContent: View {
    var connection: MacConnection
    var tabId: UUID

    @State private var controller: TerminalController?
    @Environment(\.openURL) private var openURL
    @Environment(\.dismiss) private var dismiss
    @State private var tabToClose: RemoteTab?

    private var tab: RemoteTab? { connection.tabs.first { $0.id == tabId } }

    var body: some View {
        VStack(spacing: 0) {
            if let controller {
                SizeHeader(controller: controller, connection: connection)
                TerminalRepresentable(controller: controller)
                    .overlay { statusOverlay(controller) }
                    .overlay(alignment: .bottomTrailing) {
                        if !controller.followsOutput {
                            Button("Jump to Bottom", systemImage: "arrow.down") { controller.jumpToBottom() }
                                .font(.footnote.weight(.medium))
                                .buttonStyle(.borderedProminent)
                                .buttonBorderShape(.capsule)
                                .controlSize(.small)
                                .padding(12)
                                .transition(.opacity)
                        }
                    }
                    .animation(.easeOut(duration: 0.15), value: controller.followsOutput)
                    .overlay(alignment: .bottom) { imageStatus(controller) }
                KeyBar(controller: controller, quickReplies: tab?.quickReplies ?? [])
            } else {
                Spacer()
            }
        }
        .background(Color.black)
        .navigationTitle(tab?.name ?? "Terminal")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .principal) {
                VStack(spacing: 0) {
                    Text(tab?.name ?? "Terminal")
                        .font(.headline)
                        .lineLimit(1)
                    if let tab {
                        Text(statusText(tab))
                            .font(.caption2)
                            .foregroundStyle(tab.status == "waitingForInput" ? .orange : .secondary)
                    }
                }
            }
            if connection.canWrite, let tab {
                ToolbarItem(placement: .secondaryAction) {
                    Button("Close Tab", systemImage: "xmark", role: .destructive) { tabToClose = tab }
                }
            }
        }
        .closeTabConfirmation($tabToClose) { tab in
            connection.closeTab(tab.id)
            dismiss()
        }
        .onAppear {
            if controller == nil {
                controller = TerminalController(tabId: tabId, connection: connection)
            }
            controller?.activate()
        }
        .onDisappear {
            controller?.deactivate()
        }
        .confirmationDialog(
            "Open Link?",
            isPresented: Binding(
                get: { controller?.pendingLink != nil },
                set: { if !$0 { controller?.pendingLink = nil } }
            ),
            titleVisibility: .visible,
            presenting: controller?.pendingLink
        ) { url in
            Button("Open in Safari") { openURL(url) }
            Button("Copy Link") { UIPasteboard.general.url = url }
        } message: { url in
            Text(url.absoluteString)
        }
    }

    @ViewBuilder
    private func imageStatus(_ controller: TerminalController) -> some View {
        Group {
            if controller.sendingImage {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Sending the image…")
                }
            } else if let notice = controller.imageNotice {
                Label(notice, systemImage: "photo")
            }
        }
        .font(.footnote)
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(.regularMaterial, in: Capsule())
        .padding(.bottom, 12)
        .opacity(controller.sendingImage || controller.imageNotice != nil ? 1 : 0)
        .allowsHitTesting(false)
    }

    @ViewBuilder
    private func statusOverlay(_ controller: TerminalController) -> some View {
        if !connection.isReady {
            OverlayCapsule {
                ProgressView().controlSize(.small)
                Text(connection.phase.label)
            }
        } else if controller.exited {
            OverlayCapsule {
                Image(systemName: "stop.circle")
                Text("The tab's shell ended")
            }
        } else if !controller.hasSnapshot {
            OverlayCapsule {
                ProgressView().controlSize(.small)
                Text(tab?.hasStarted == false ? "Starting the tab…" : "Loading…")
            }
        }
    }

    private func statusText(_ tab: RemoteTab) -> String {
        if !tab.hasStarted { return "Not started" }
        switch tab.status {
        case "working":
            if let started = tab.workingStartedAt {
                return "Working · since \(Date(timeIntervalSince1970: started).formatted(date: .omitted, time: .shortened))"
            }
            return "Working"
        case "waitingForInput": return "Waiting for input"
        case "interrupted": return "Interrupted"
        case "taskCompleted": return "Done"
        default: return "Idle"
        }
    }
}

private struct OverlayCapsule<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        VStack {
            HStack(spacing: 8) { content }
                .font(.footnote)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(.regularMaterial, in: Capsule())
                .padding(.top, 12)
            Spacer()
        }
        .allowsHitTesting(false)
    }
}

/// "Viewing at Mac size" with Take Control, or "In control" with Give Back.
private struct SizeHeader: View {
    var controller: TerminalController
    var connection: MacConnection

    var body: some View {
        if controller.hasSnapshot {
            HStack(spacing: 8) {
                if controller.isInControl {
                    Image(systemName: "iphone")
                    Text("In control · \(controller.gridCols)×\(controller.gridRows)")
                    Spacer()
                    Button("Give Back") { controller.releaseControl() }
                        .disabled(!connection.canWrite)
                } else {
                    Image(systemName: "macbook")
                    Text(viewingText)
                        .lineLimit(1)
                    Spacer()
                    Button("Take Control") { controller.takeControl() }
                        .disabled(!connection.canWrite)
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .buttonStyle(.bordered)
            .controlSize(.mini)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(Color(white: 0.08))
        }
    }

    private var viewingText: String {
        let size = "\(controller.gridCols)×\(controller.gridRows)"
        if controller.sizeController != "mac" && controller.sizeController != controller.ownDeviceId {
            return "Sized by another device · \(size)"
        }
        return "Viewing at Mac size · \(size)"
    }
}

/// Always-visible keys under the terminal (the keyboard's own row has the rest), and the
/// quick replies for the menu Claude is showing.
private struct KeyBar: View {
    var controller: TerminalController
    var quickReplies: [RemoteQuickReply]
    @State private var choosingPhoto = false
    @State private var photo: PhotosPickerItem?

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                Button {
                    controller.toggleKeyboard()
                } label: {
                    Image(systemName: "keyboard")
                }
                .accessibilityLabel("Show or hide the keyboard")
                Menu {
                    Button("Choose Photo", systemImage: "photo.on.rectangle") { choosingPhoto = true }
                    Button("Paste Image", systemImage: "doc.on.clipboard") { controller.attachPastedImage() }
                } label: {
                    Image(systemName: "photo.badge.plus")
                }
                .disabled(controller.sendingImage)
                .accessibilityLabel("Attach an image")
                Button("esc") { controller.send([0x1b]) }
                Button("^C") { controller.send([0x03]) }
                    .accessibilityLabel("Control C")
                Button {
                    controller.send([0x09])
                } label: {
                    Image(systemName: "arrow.right.to.line")
                }
                .accessibilityLabel("Tab")
                Button {
                    controller.sendArrow(.up)
                } label: {
                    Image(systemName: "arrow.up")
                }
                .accessibilityLabel("Up")
                Button {
                    controller.sendArrow(.down)
                } label: {
                    Image(systemName: "arrow.down")
                }
                .accessibilityLabel("Down")
                Button {
                    controller.send([0x0d])
                } label: {
                    Image(systemName: "return")
                }
                .accessibilityLabel("Return")
                if !quickReplies.isEmpty {
                    Divider().frame(height: 22)
                    ForEach(Array(quickReplies.enumerated()), id: \.offset) { _, reply in
                        quickReplyButton(reply)
                    }
                }
            }
            .font(.system(.subheadline, design: .monospaced).weight(.medium))
            .buttonStyle(.bordered)
            .controlSize(.small)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
        }
        .background(Color(white: 0.08))
        .photosPicker(isPresented: $choosingPhoto, selection: $photo, matching: .images)
        .onChange(of: photo) { _, item in
            guard let item else { return }
            photo = nil
            Task {
                if let data = try? await item.loadTransferable(type: Data.self), let image = UIImage(data: data) {
                    controller.attachImage(image)
                } else {
                    controller.showImageNotice("Couldn't load that photo.")
                }
            }
        }
    }

    @ViewBuilder
    private func quickReplyButton(_ reply: RemoteQuickReply) -> some View {
        let button = Button {
            controller.send(text: reply.key)
        } label: {
            Text(reply.label)
                .font(.subheadline)
                .lineLimit(1)
        }
        if reply.isDefault {
            button.buttonStyle(.borderedProminent)
        } else {
            button
        }
    }
}

/// SwiftTerm's `TerminalView`, inside a host that reports layout changes.
private struct TerminalRepresentable: UIViewRepresentable {
    var controller: TerminalController

    func makeUIView(context: Context) -> TerminalHostView {
        controller.hostView
    }

    func updateUIView(_ uiView: TerminalHostView, context: Context) {}
}
