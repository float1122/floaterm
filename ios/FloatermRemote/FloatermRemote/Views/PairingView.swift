import AVFoundation
import SwiftUI

/// Pairing (§4): scan the Mac's QR code (or paste its link), check the Mac, show the SAS, then wait for the
/// owner to compare and click on the Mac.
struct PairingView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss

    enum Step: Equatable {
        case scan
        case working(String)
        case compare(String)
        case failed(String)
    }

    @State private var step: Step = .scan
    @State private var pasted = ""
    @State private var task: Task<Void, Never>?

    var body: some View {
        NavigationStack {
            VStack(spacing: 20) {
                switch step {
                case .scan:
                    QRScanner { code in start(code) }
                        .frame(maxWidth: .infinity, minHeight: 280)
                        .clipShape(RoundedRectangle(cornerRadius: 16))
                    Text("맥의 Floaterm 설정 → 모바일에서 보이는 QR을 비춰").font(.footnote).foregroundStyle(.secondary)
                    HStack {
                        TextField("또는 floaterm://pair 링크 붙여넣기", text: $pasted)
                            .textInputAutocapitalization(.never).autocorrectionDisabled()
                            .textFieldStyle(.roundedBorder)
                        Button("연결") { start(pasted) }.disabled(pasted.isEmpty)
                    }
                case .working(let what):
                    ProgressView(what)
                case .compare(let sas):
                    Text("맥 화면의 숫자와 같은지 봐").font(.headline)
                    Text(sas).font(.system(size: 44, weight: .bold, design: .monospaced))
                    Text("같으면 맥에서 승인을 눌러. 다르면 이 화면을 닫아.").font(.footnote).foregroundStyle(.secondary)
                    ProgressView()
                case .failed(let reason):
                    Label(reason, systemImage: "exclamationmark.triangle").foregroundStyle(.red)
                    Button("다시 하기") { step = .scan }
                }
                Spacer()
            }
            .padding()
            .navigationTitle("맥 연결")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("닫기") { dismiss() } }
            .onDisappear { task?.cancel() }
        }
    }

    private func start(_ text: String) {
        guard case .scan = step else { return }
        let link: PairingLink
        switch PairingLink.parse(text) {
        case .success(let parsed): link = parsed
        case .failure(.host): return step = .failed("Tailscale 주소(*.ts.net, 100.x)만 받아")
        case .failure: return step = .failed("Floaterm 연결 QR이 아니야")
        }
        step = .working("맥 확인하는 중")
        task = Task {
            do {
                let keys = try RemoteKeyStore.create()
                let progress = try await RemoteClient.pairStart(link: link, keys: keys, name: UIDevice.current.name)
                step = .compare(progress.sas)
                let signatures = try RemoteClient.finishSignatures(progress)
                while !Task.isCancelled {
                    if case .paired(let mac) = try await RemoteClient.pairFinish(progress, signatures: signatures) {
                        try Task.checkCancellation()
                        guard let prefix = keys.storagePrefix else { throw RemoteKeyError.missing }
                        try RemoteKeyStore.activate(prefix: prefix, mac: mac)
                        model.paired(mac)
                        dismiss()
                        return
                    }
                    try await Task.sleep(for: .seconds(2))
                }
            } catch is CancellationError {
            } catch {
                step = .failed(AppModel.describe(error))
            }
        }
    }
}

/// Camera preview that reports the first QR code it sees.
struct QRScanner: UIViewRepresentable {
    let found: (String) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(found: found) }

    func makeUIView(context: Context) -> PreviewView {
        let view = PreviewView()
        view.previewLayer.videoGravity = .resizeAspectFill
        view.previewLayer.session = context.coordinator.session
        context.coordinator.start()
        return view
    }

    func updateUIView(_ view: PreviewView, context: Context) {}

    static func dismantleUIView(_ view: PreviewView, coordinator: Coordinator) { coordinator.stop() }

    final class PreviewView: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        var previewLayer: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }
    }

    final class Coordinator: NSObject, AVCaptureMetadataOutputObjectsDelegate {
        let session = AVCaptureSession()
        private let found: (String) -> Void
        private var done = false
        private let queue = DispatchQueue(label: "qr-scanner")

        init(found: @escaping (String) -> Void) { self.found = found }

        func start() {
            AVCaptureDevice.requestAccess(for: .video) { granted in
                guard granted else { return }
                self.queue.async { self.configure() }
            }
        }

        private func configure() {
            guard let camera = AVCaptureDevice.default(for: .video), let input = try? AVCaptureDeviceInput(device: camera),
                  session.canAddInput(input) else { return }
            session.addInput(input)
            let output = AVCaptureMetadataOutput()
            guard session.canAddOutput(output) else { return }
            session.addOutput(output)
            output.setMetadataObjectsDelegate(self, queue: .main)
            output.metadataObjectTypes = [.qr]
            session.startRunning()
        }

        func stop() { queue.async { self.session.stopRunning() } }

        func metadataOutput(_ output: AVCaptureMetadataOutput, didOutput objects: [AVMetadataObject], from connection: AVCaptureConnection) {
            guard !done, let code = objects.compactMap({ $0 as? AVMetadataMachineReadableCodeObject }).first?.stringValue else { return }
            done = true
            stop()
            found(code)
        }
    }
}
