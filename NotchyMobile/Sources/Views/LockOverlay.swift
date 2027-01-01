import SwiftUI

/// Covers the content after the 30-minute Face ID window expired while the app was away.
struct LockOverlay: View {
    @State private var isUnlocking = false

    var body: some View {
        ZStack {
            Rectangle()
                .fill(.ultraThickMaterial)
                .ignoresSafeArea()
            VStack(spacing: 16) {
                Image(systemName: "lock.fill")
                    .font(.system(size: 44))
                    .foregroundStyle(.secondary)
                Text("Notchy is locked")
                    .font(.title3.weight(.semibold))
                Text("Unlock to connect to your Macs.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                Button {
                    unlock()
                } label: {
                    Label("Unlock", systemImage: "faceid")
                        .frame(minWidth: 160)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(isUnlocking || BiometricGate.shared.isEvaluating)
            }
            .padding()
        }
    }

    private func unlock() {
        isUnlocking = true
        Task {
            if await BiometricGate.shared.unlock() {
                ConnectionManager.shared.reconnectLocked()
            }
            isUnlocking = false
        }
    }
}
