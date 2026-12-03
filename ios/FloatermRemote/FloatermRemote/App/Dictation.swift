import AVFoundation
import Foundation
import Speech

/// Voice input for the chat composer (§15 ⑤): iOS speech recognition into text the owner checks before
/// sending. Recognition runs only on the device. Nothing is recorded or kept.
@MainActor
final class Dictation: ObservableObject {
    @Published private(set) var listening = false
    @Published private(set) var text = ""
    @Published var problem: String?

    private let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "ko-KR"))
    private let engine = AVAudioEngine()
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?

    private let deviceSupport: (() -> Bool)?

    init(deviceSupport: (() -> Bool)? = nil) {
        self.deviceSupport = deviceSupport
    }

    static let unsupportedNote = "이 기기는 기기 안 받아쓰기를 지원 안 해"
    var supportsOnDevice: Bool { deviceSupport?() ?? (recognizer?.supportsOnDeviceRecognition == true) }

    static func onDeviceRequest() -> SFSpeechAudioBufferRecognitionRequest {
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.requiresOnDeviceRecognition = true
        return request
    }

    func toggle() {
        listening ? stop() : start()
    }

    func start() {
        guard supportsOnDevice else { problem = Self.unsupportedNote; return }
        problem = nil
        SFSpeechRecognizer.requestAuthorization { status in
            Task { @MainActor in
                guard status == .authorized else {
                    self.problem = "설정에서 음성 인식을 허용해 줘"
                    return
                }
                AVAudioApplication.requestRecordPermission { granted in
                    Task { @MainActor in
                        guard granted else {
                            self.problem = "설정에서 마이크를 허용해 줘"
                            return
                        }
                        self.begin()
                    }
                }
            }
        }
    }

    private func begin() {
        guard supportsOnDevice else { problem = Self.unsupportedNote; return }
        guard let recognizer, recognizer.isAvailable else {
            problem = "지금은 음성 인식을 쓸 수 없어"
            return
        }
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.record, mode: .measurement, options: .duckOthers)
            try session.setActive(true, options: .notifyOthersOnDeactivation)
            let request = Self.onDeviceRequest()
            request.shouldReportPartialResults = true
            self.request = request
            let input = engine.inputNode
            input.installTap(onBus: 0, bufferSize: 1024, format: input.outputFormat(forBus: 0)) { buffer, _ in
                request.append(buffer)
            }
            engine.prepare()
            try engine.start()
            text = ""
            listening = true
            task = recognizer.recognitionTask(with: request) { result, error in
                Task { @MainActor in
                    if let result { self.text = result.bestTranscription.formattedString }
                    if error != nil || result?.isFinal == true { self.stop() }
                }
            }
        } catch {
            problem = "마이크를 열지 못했어"
            stop()
        }
    }

    func stop() {
        guard listening || task != nil else { return }
        engine.stop()
        engine.inputNode.removeTap(onBus: 0)
        request?.endAudio()
        task?.cancel()
        request = nil
        task = nil
        listening = false
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }
}
