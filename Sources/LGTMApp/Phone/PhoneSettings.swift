import CoreImage.CIFilterBuiltins
import SwiftUI

/// Settings › iPhone: the relay, the pairing QR code and the ntfy topic.
struct PhoneSettingsPane: View {
    @Environment(PhoneSync.self) private var sync
    @AppStorage(PhonePreferences.relayURLKey) private var relayURL = ""
    @AppStorage(PhonePreferences.ntfyServerKey) private var ntfyServer = ""
    @AppStorage(PhonePreferences.ntfyTopicKey) private var ntfyTopic = ""
    @State private var showsCode = false
    @State private var confirmingRepair = false
    @State private var error: String?

    var body: some View {
        SettingsForm {
            Section {
                TextField("Relay URL", text: $relayURL, prompt: Text("http://relay.tailnet.ts.net:8787"))
            } footer: {
                SettingsFooter("The lgtm-relay the Mac and the phone share, reachable from both, e.g. on the tailnet.")
            }
            Section {
                if let pairing = sync.pairing {
                    paired(pairing)
                } else {
                    Button("Pair iPhone…", action: pair)
                        .disabled(PhonePreferences.relayURL(relayURL) == nil)
                }
            } header: {
                Text("Pairing")
            } footer: {
                if let error { SettingsFooter(error, color: .red) }
            }
            Section {
                TextField("ntfy server", text: $ntfyServer, prompt: Text("https://ntfy.example.ts.net"))
                HStack {
                    TextField("Topic", text: $ntfyTopic)
                    Button("New Topic") { ntfyTopic = PhonePreferences.newTopic() }
                }
            } header: {
                Text("Notifications")
            } footer: {
                SettingsFooter(
                    "Subscribe to the topic in the ntfy app. Messages only name the review, e.g. “Claude replied on repo#12”.")
            }
        }
        .confirmationDialog("Pair a new iPhone?", isPresented: $confirmingRepair) {
            Button("Pair Again", action: pair)
        } message: {
            Text("A new key replaces the current one: the phone paired now stops seeing updates until it scans the new code.")
        }
    }

    @ViewBuilder private func paired(_ pairing: Pairing) -> some View {
        LabeledContent("Status", value: status)
        if showsCode {
            HStack {
                Spacer()
                PairingCode(url: pairing.url)
                Spacer()
            }
            Text("Scan with LGTM on the iPhone. The code holds the key that unlocks everything the Mac sends.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        HStack {
            Button(showsCode ? "Hide Pairing Code" : "Show Pairing Code") { showsCode.toggle() }
            Spacer()
            Button("Pair Again…") { confirmingRepair = true }
            Button("Unpair", role: .destructive) {
                showsCode = false
                sync.unpair()
            }
        }
    }

    private var status: String {
        if let publishError = sync.publishError { return "Can't reach the relay: \(publishError)" }
        if let actionsError = sync.actionsError { return "Can't read the phone's actions: \(actionsError)" }
        guard let lastPublished = sync.lastPublished else { return "Publishing…" }
        return "Published \(lastPublished.formatted(.relative(presentation: .named)))"
    }

    private func pair() {
        guard let relay = PhonePreferences.relayURL(relayURL) else { return }
        do {
            if ntfyTopic.isEmpty { ntfyTopic = PhonePreferences.newTopic() }
            try sync.pair(relay: relay)
            showsCode = true
            error = nil
        } catch {
            self.error = error.userMessage
        }
    }
}

/// A QR code of the pairing URL, crisp at any scale.
struct PairingCode: View {
    let url: URL

    var body: some View {
        if let image = Self.image(for: url.absoluteString) {
            Image(nsImage: image)
                .interpolation(.none)
                .resizable()
                .frame(width: 220, height: 220)
                .padding(10)
                .background(.white, in: .rect(cornerRadius: 8))
        }
    }

    static func image(for text: String) -> NSImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage,
              let cgImage = CIContext().createCGImage(output, from: output.extent)
        else { return nil }
        return NSImage(cgImage: cgImage, size: NSSize(width: output.extent.width, height: output.extent.height))
    }
}
