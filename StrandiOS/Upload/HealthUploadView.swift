#if os(iOS)
import SwiftUI
import StrandDesign

/// Settings → Health upload.
struct HealthUploadView: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject private var uploader = HealthUploader.shared
    @State private var url = HealthUploader.storedURL

    var body: some View {
        ScreenScaffold(title: "Health upload",
                       subtitle: "Send your last 7 days of sleep and recovery to your own web address.") {
            StrandCard(padding: NoopMetrics.space5) {
                VStack(alignment: .leading, spacing: NoopMetrics.space4) {
                    Text("Destination URL")
                        .font(StrandFont.subhead)
                        .foregroundStyle(StrandPalette.textPrimary)
                    SecureField("https://", text: $url)
                        .textFieldStyle(.roundedBorder)
                        .textContentType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .onChange(of: url) { _, new in HealthUploader.storeURL(new) }
                    if !url.isEmpty && HealthUploadRule.destination(url) == nil {
                        note("The address must start with https://")
                    }
                    Toggle(isOn: $uploader.enabled) {
                        Text("Send automatically")
                            .font(StrandFont.subhead)
                            .foregroundStyle(StrandPalette.textPrimary)
                    }
                    .tint(StrandPalette.accent)
                    note("After a strap sync, once a new night has finished, at most once a day. iOS does not let a force-quit app send: leave NOOP in the app switcher.")
                    NoopButton("Send now", systemImage: "paperplane", kind: .secondary) {
                        Task { await uploader.send(from: model, manual: true) }
                    }
                    .disabled(uploader.sending || HealthUploadRule.destination(url) == nil)
                    if let at = uploader.lastAt, let result = uploader.lastResult {
                        Text("Last send: \(at.formatted(date: .abbreviated, time: .shortened)). \(result)")
                            .font(StrandFont.caption)
                            .foregroundStyle(StrandPalette.textSecondary)
                    } else {
                        note("Nothing sent yet.")
                    }
                }
            }
        }
    }

    private func note(_ text: LocalizedStringKey) -> some View {
        Text(text)
            .font(StrandFont.caption)
            .foregroundStyle(StrandPalette.textTertiary)
            .fixedSize(horizontal: false, vertical: true)
    }
}
#endif
