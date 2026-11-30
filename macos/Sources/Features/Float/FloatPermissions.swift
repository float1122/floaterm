import AppKit
import ApplicationServices
import AVFoundation
import CoreGraphics
import IOKit.hid
import SwiftUI

/// macOS privacy permissions. Programs started inside FloatTerm are attributed
/// to FloatTerm by TCC, so granting a permission here lets Claude Code and the
/// tools it runs (screenshots, UI automation, file access...) use it.
enum FloatPermission: String, CaseIterable, Identifiable {
    case accessibility
    case screenRecording
    case fullDiskAccess
    case downloadsFolder
    case inputMonitoring
    case automation
    case camera
    case microphone

    var id: String { rawValue }

    enum Status: Equatable {
        case granted
        case denied
        case notDetermined
        /// Cannot be read up front (e.g. Automation is granted per target app).
        case perTarget
    }

    var title: String {
        switch self {
        case .accessibility: "손쉬운 사용"
        case .screenRecording: "화면 기록"
        case .fullDiskAccess: "전체 디스크 접근"
        case .downloadsFolder: "다운로드 폴더"
        case .inputMonitoring: "입력 모니터링"
        case .automation: "자동화 (AppleScript)"
        case .camera: "카메라"
        case .microphone: "마이크"
        }
    }

    var detail: String {
        switch self {
        case .accessibility: "다른 앱 클릭·키 입력 제어 (computer use, UI 자동화)"
        case .screenRecording: "스크린샷·화면 캡처"
        case .fullDiskAccess: "보호된 폴더(메일, 사파리, ~/Library 일부) 읽기"
        case .downloadsFolder: "내장 브라우저 다운로드 저장 (전체 디스크 접근을 켜면 따로 필요 없어)"
        case .inputMonitoring: "전역 키보드 이벤트 감지"
        case .automation: "osascript로 다른 앱 조작 — '요청'을 누르면 System Events·Finder 허용 창이 떠 (다른 앱은 처음 제어할 때 물어봐)"
        case .camera: "카메라 사용"
        case .microphone: "마이크 사용"
        }
    }

    var systemSymbol: String {
        switch self {
        case .accessibility: "accessibility"
        case .screenRecording: "rectangle.dashed.badge.record"
        case .fullDiskAccess: "internaldrive"
        case .downloadsFolder: "arrow.down.circle"
        case .inputMonitoring: "keyboard"
        case .automation: "gearshape.2"
        case .camera: "camera"
        case .microphone: "mic"
        }
    }

    private var settingsAnchor: String {
        switch self {
        case .accessibility: "Privacy_Accessibility"
        case .screenRecording: "Privacy_ScreenCapture"
        case .fullDiskAccess: "Privacy_AllFiles"
        case .downloadsFolder: "Privacy_FilesAndFolders"
        case .inputMonitoring: "Privacy_ListenEvent"
        case .automation: "Privacy_Automation"
        case .camera: "Privacy_Camera"
        case .microphone: "Privacy_Microphone"
        }
    }

    var settingsURL: URL? {
        URL(string: "x-apple.systempreferences:com.apple.preference.security?\(settingsAnchor)")
    }

    /// Whether the system offers an in-app prompt for this permission.
    var canPrompt: Bool {
        switch self {
        case .accessibility, .screenRecording, .inputMonitoring, .camera, .microphone, .downloadsFolder: true
        case .fullDiskAccess: false
        case .automation: true
        }
    }

    func currentStatus() -> Status {
        switch self {
        case .accessibility:
            return AXIsProcessTrusted() ? .granted : .denied
        case .screenRecording:
            return CGPreflightScreenCaptureAccess() ? .granted : .denied
        case .fullDiskAccess:
            return Self.hasFullDiskAccess() ? .granted : .denied
        case .downloadsFolder:
            // Reading could pop the consent prompt on the main thread; only
            // report what we know without touching the folder.
            return Self.downloadsReadable ?? .notDetermined
        case .inputMonitoring:
            switch IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) {
            case kIOHIDAccessTypeGranted: return .granted
            case kIOHIDAccessTypeDenied: return .denied
            default: return .notDetermined
            }
        case .automation:
            return Self.automationRequested ? .perTarget : .notDetermined
        case .camera:
            return Self.status(AVCaptureDevice.authorizationStatus(for: .video))
        case .microphone:
            return Self.status(AVCaptureDevice.authorizationStatus(for: .audio))
        }
    }

    func request(completion: @escaping () -> Void) {
        switch self {
        case .accessibility:
            let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
            _ = AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
            completion()
        case .screenRecording:
            _ = CGRequestScreenCaptureAccess()
            completion()
        case .inputMonitoring:
            _ = IOHIDRequestAccess(kIOHIDRequestTypeListenEvent)
            completion()
        case .camera:
            AVCaptureDevice.requestAccess(for: .video) { _ in DispatchQueue.main.async(execute: completion) }
        case .microphone:
            AVCaptureDevice.requestAccess(for: .audio) { _ in DispatchQueue.main.async(execute: completion) }
        case .downloadsFolder:
            let path = FloatDownloads.directory.path
            DispatchQueue.global(qos: .userInitiated).async {
                let ok = (try? FileManager.default.contentsOfDirectory(atPath: path)) != nil
                DispatchQueue.main.async {
                    Self.downloadsReadable = ok ? .granted : .denied
                    completion()
                }
            }
        case .automation:
            // Automation can't be granted ahead of time: macOS lists an app only
            // after it sends its first Apple Event. Send harmless ones to the
            // apps Claude Code automates most, so the prompts appear now.
            Self.automationRequested = true
            DispatchQueue.global(qos: .userInitiated).async {
                for app in Self.automationTargets {
                    let process = Process()
                    process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
                    process.arguments = ["-e", "tell application \"\(app)\" to get name"]
                    process.standardOutput = FileHandle.nullDevice
                    process.standardError = FileHandle.nullDevice
                    try? process.run()
                    process.waitUntilExit()
                }
                DispatchQueue.main.async(execute: completion)
            }
        case .fullDiskAccess:
            openSettings()
            completion()
        }
    }

    func openSettings() {
        guard let url = settingsURL else { return }
        NSWorkspace.shared.open(url)
    }

    /// Apps Claude Code most often drives via osascript.
    static let automationTargets = ["System Events", "Finder"]

    private static var automationRequested: Bool {
        get { UserDefaults.standard.bool(forKey: "FloatAutomationRequested") }
        set { UserDefaults.standard.set(newValue, forKey: "FloatAutomationRequested") }
    }

    /// Asks for everything Claude Code may need, one after another.
    static func requestAll(completion: @escaping () -> Void) {
        let queue = allCases.filter { $0.canPrompt && $0.currentStatus() != .granted }
        func next(_ index: Int) {
            guard index < queue.count else {
                if !hasFullDiskAccess() { FloatPermission.fullDiskAccess.openSettings() }
                return completion()
            }
            queue[index].request { next(index + 1) }
        }
        next(0)
    }

    /// Last known result of reading ~/Downloads (nil = not checked yet).
    private static var downloadsReadable: Status?

    private static func status(_ status: AVAuthorizationStatus) -> Status {
        switch status {
        case .authorized: .granted
        case .notDetermined: .notDetermined
        default: .denied
        }
    }

    /// TCC.db is only readable with Full Disk Access.
    private static func hasFullDiskAccess() -> Bool {
        let path = NSHomeDirectory() + "/Library/Application Support/com.apple.TCC/TCC.db"
        guard let handle = FileHandle(forReadingAtPath: path) else { return false }
        try? handle.close()
        return true
    }
}

struct FloatPermissionsView: View {
    @State private var statuses: [FloatPermission: FloatPermission.Status] = [:]

    private let refreshTimer = Timer.publish(every: 2, on: .main, in: .common).autoconnect()

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top) {
                Text("터미널 안에서 실행되는 프로그램(Claude Code 포함)은 Floaterm의 권한을 그대로 써. macOS는 앱이 스스로 권한을 켤 수 없어서, 허용 창은 네가 한 번씩 눌러줘야 해. 안 켜둔 권한은 프로그램이 처음 쓰려 할 때 macOS가 다시 물어봐.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer()
                Button("필요한 권한 한 번에 요청") {
                    FloatPermission.requestAll(completion: refresh)
                }
                .controlSize(.large)
            }

            List(FloatPermission.allCases) { permission in
                FloatPermissionRow(
                    permission: permission,
                    status: statuses[permission] ?? .notDetermined,
                    onChange: refresh)
            }
            .listStyle(.inset)

            Text("손쉬운 사용·화면 기록·전체 디스크 접근은 켠 뒤 이미 실행 중인 프로그램을 다시 시작해야 반영될 수 있어.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(16)
        .onAppear(perform: refresh)
        .onReceive(refreshTimer) { _ in refresh() }
    }

    private func refresh() {
        statuses = Dictionary(uniqueKeysWithValues: FloatPermission.allCases.map { ($0, $0.currentStatus()) })
    }
}

private struct FloatPermissionRow: View {
    let permission: FloatPermission
    let status: FloatPermission.Status
    let onChange: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: permission.systemSymbol)
                .frame(width: 22)
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text(permission.title).font(.body.weight(.medium))
                Text(permission.detail).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            statusBadge
            if status != .granted {
                let shouldPrompt = permission.canPrompt && status == .notDetermined
                Button(shouldPrompt ? "요청" : "설정 열기") {
                    if shouldPrompt {
                        permission.request(completion: onChange)
                    } else {
                        // Requesting first registers FloatTerm in the Settings list
                        // so the user only has to flip the switch.
                        if permission.canPrompt { permission.request(completion: onChange) }
                        permission.openSettings()
                    }
                }
            }
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder
    private var statusBadge: some View {
        switch status {
        case .granted:
            Label("허용됨", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
        case .denied:
            Label("꺼짐", systemImage: "xmark.circle").foregroundStyle(.orange)
        case .notDetermined:
            Label("미요청", systemImage: "questionmark.circle").foregroundStyle(.secondary)
        case .perTarget:
            Label("앱별", systemImage: "ellipsis.circle").foregroundStyle(.secondary)
        }
    }
}
