@preconcurrency import AVFoundation
import LGTMSync
import SwiftUI

/// Shown until the phone is paired: scan the Mac's code, or paste its link.
struct PairingView: View {
    @Environment(PhoneModel.self) private var model
    @State private var scanning = false
    @State private var link = ""
    @State private var error: String?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Button("Scan Pairing Code", systemImage: "qrcode.viewfinder") { scanning = true }
                } footer: {
                    Text("On the Mac, open LGTM › Settings › iPhone and choose Pair iPhone.")
                }
                Section {
                    TextField("lgtm://pair?…", text: $link)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .onSubmit { pair(link) }
                } header: {
                    Text("Or paste the link")
                } footer: {
                    if let error { Text(error).foregroundStyle(.red) }
                }
            }
            .navigationTitle("Pair with Your Mac")
            .sheet(isPresented: $scanning) {
                QRScanner { code in
                    scanning = false
                    pair(code)
                }
                .ignoresSafeArea()
            }
        }
    }

    private func pair(_ text: String) {
        guard let url = URL(string: text.trimmingCharacters(in: .whitespacesAndNewlines)), let pairing = Pairing(url: url) else {
            error = "That isn't an LGTM pairing code."
            return
        }
        do {
            try model.pair(pairing)
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }
}

/// The camera, reporting the first QR code it reads.
struct QRScanner: UIViewControllerRepresentable {
    let found: (String) -> Void

    func makeUIViewController(context: Context) -> ScannerController {
        let controller = ScannerController()
        controller.found = found
        return controller
    }

    func updateUIViewController(_ controller: ScannerController, context: Context) {}

    final class ScannerController: UIViewController, AVCaptureMetadataOutputObjectsDelegate {
        var found: ((String) -> Void)?
        private let session = AVCaptureSession()
        private var reported = false

        override func viewDidLoad() {
            super.viewDidLoad()
            view.backgroundColor = .black
            guard let camera = AVCaptureDevice.default(for: .video), let input = try? AVCaptureDeviceInput(device: camera),
                  session.canAddInput(input)
            else {
                showUnavailable()
                return
            }
            session.addInput(input)
            let output = AVCaptureMetadataOutput()
            guard session.canAddOutput(output) else { return }
            session.addOutput(output)
            output.setMetadataObjectsDelegate(self, queue: .main)
            output.metadataObjectTypes = [.qr]
            let preview = AVCaptureVideoPreviewLayer(session: session)
            preview.videoGravity = .resizeAspectFill
            preview.frame = view.layer.bounds
            view.layer.addSublayer(preview)
            let session = session
            Task.detached { session.startRunning() }
        }

        override func viewDidLayoutSubviews() {
            super.viewDidLayoutSubviews()
            view.layer.sublayers?.first { $0 is AVCaptureVideoPreviewLayer }?.frame = view.layer.bounds
        }

        override func viewWillDisappear(_ animated: Bool) {
            super.viewWillDisappear(animated)
            let session = session
            Task.detached { session.stopRunning() }
        }

        nonisolated func metadataOutput(
            _ output: AVCaptureMetadataOutput, didOutput objects: [AVMetadataObject], from connection: AVCaptureConnection
        ) {
            let code = objects.compactMap { ($0 as? AVMetadataMachineReadableCodeObject)?.stringValue }.first
            MainActor.assumeIsolated {
                guard let code, !reported else { return }
                reported = true
                found?(code)
            }
        }

        private func showUnavailable() {
            let label = UILabel()
            label.text = "No camera. Paste the pairing link instead."
            label.textColor = .white
            label.numberOfLines = 0
            label.textAlignment = .center
            label.frame = view.bounds.insetBy(dx: 24, dy: 0)
            label.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            view.addSubview(label)
        }
    }
}
