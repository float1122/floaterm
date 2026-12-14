import AppKit
import Combine
import SwiftUI

/// The "프리셋" menu bar menu and the preset section of the terminal context menu.
final class FloatMenu: NSObject, NSMenuDelegate, NSMenuItemValidation {
    static let shared = FloatMenu()

    private struct Action {
        let preset: FloatPreset
        let target: FloatPresetLauncher.Target
        weak var pane: Ghostty.SurfaceView?
    }

    private let rootMenu = NSMenu(title: "프리셋")

    /// Called once at launch: inserts the menu before the Window menu.
    func install() {
        guard let mainMenu = NSApp.mainMenu else { return }
        rootMenu.delegate = self
        let item = NSMenuItem(title: "프리셋", action: nil, keyEquivalent: "")
        item.submenu = rootMenu
        let windowIndex = mainMenu.items.firstIndex { $0.submenu == NSApp.windowsMenu } ?? mainMenu.items.count
        mainMenu.insertItem(item, at: windowIndex)
        rebuild(rootMenu)

        // Window menu: merge every other window into the current one as splits.
        if let windowsMenu = NSApp.windowsMenu {
            let merge = NSMenuItem(title: "모든 창을 현재 창에 분할로 합치기", action: #selector(mergeAllIntoKeyWindow), keyEquivalent: "")
            merge.target = self
            windowsMenu.insertItem(.separator(), at: 0)
            windowsMenu.insertItem(merge, at: 0)
            windowsMenu.addItem(.separator())
            let memory = NSMenuItem(title: "기억", action: #selector(toggleMemory), keyEquivalent: "")
            memory.target = self
            windowsMenu.addItem(memory)
        }
        installTodoMenu(in: mainMenu)
    }

    /// 할 일 is its own menu bar item, right after Window (⌥⌘T lives here).
    private func installTodoMenu(in mainMenu: NSMenu) {
        let todoMenu = NSMenu(title: "할 일")
        todoMenu.addItem(Self.makeTodoItem(target: self))
        let item = NSMenuItem(title: "할 일", action: nil, keyEquivalent: "")
        item.submenu = todoMenu
        let windowIndex = mainMenu.items.firstIndex { $0.submenu == NSApp.windowsMenu } ?? (mainMenu.items.count - 1)
        mainMenu.insertItem(item, at: min(windowIndex + 1, mainMenu.items.count))
    }

    /// "할 일 목록" with ⌥⌘T. The target runs `toggleTodos`.
    static func makeTodoItem(target: AnyObject) -> NSMenuItem {
        let item = NSMenuItem(title: "할 일 목록", action: #selector(toggleTodos), keyEquivalent: "t")
        item.keyEquivalentModifierMask = [.command, .option]
        item.target = target
        return item
    }

    /// 「비서 칸 열기 / Open assistant pane」: a new claude tab with the assistant role. The target runs `openAssistant`.
    static func makeAssistantItem(target: AnyObject) -> NSMenuItem {
        let item = NSMenuItem(title: FloatAssistantLauncher.menuTitle, action: #selector(openAssistant), keyEquivalent: "")
        item.image = NSImage(systemSymbolName: "person.crop.circle.badge.checkmark", accessibilityDescription: nil)
        item.target = target
        return item
    }

    @objc private func openAssistant() {
        FloatAssistantLauncher.open()
    }

    @objc private func toggleTodos() {
        FloatTodoWindowController.toggle()
    }

    @objc private func toggleMemory() {
        FloatMemoryWindowController.toggle()
    }

    @objc private func mergeAllIntoKeyWindow() {
        guard let controller = NSApp.keyWindow?.windowController as? BaseTerminalController else { return }
        for source in controller.floatMergeCandidates {
            controller.floatMerge(from: source)
        }
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        guard menuItem.action == #selector(mergeAllIntoKeyWindow) else { return true }
        let controller = NSApp.keyWindow?.windowController as? BaseTerminalController
        return !(controller?.floatMergeCandidates.isEmpty ?? true)
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        rebuild(menu)
    }

    private func rebuild(_ menu: NSMenu) {
        menu.removeAllItems()
        let presets = FloatPresetStore.shared.presets

        if FloatUpdater.shared.isUpdateReady {
            menu.addItem(updateItem())
            menu.addItem(.separator())
        }

        if presets.isEmpty {
            let empty = NSMenuItem(title: "프리셋 없음", action: nil, keyEquivalent: "")
            empty.isEnabled = false
            menu.addItem(empty)
        } else {
            menu.addItem(sectionHeader("새 탭으로 열기"))
            for (index, preset) in presets.enumerated() {
                let item = actionItem(preset, .tab, title: preset.name)
                if index < 9 {
                    item.keyEquivalent = String(index + 1)
                    item.keyEquivalentModifierMask = [.command, .control]
                }
                menu.addItem(item)
            }
            menu.addItem(.separator())
            menu.addItem(submenuItem("오른쪽 분할로 열기", presets, .split(.right), symbol: "rectangle.righthalf.inset.filled"))
            menu.addItem(submenuItem("아래 분할로 열기", presets, .split(.down), symbol: "rectangle.bottomhalf.inset.filled"))
            menu.addItem(submenuItem("새 창으로 열기", presets, .window, symbol: "macwindow.badge.plus"))
        }

        menu.addItem(.separator())
        menu.addItem(Self.makeAssistantItem(target: self))
        menu.addItem(.separator())
        menu.addItem(settingsItem("프리셋 관리…", .presets, key: "p"))
        menu.addItem(settingsItem("Claude 계정…", .accounts))
        menu.addItem(settingsItem("Claude 클라우드…", .cloud))
        menu.addItem(settingsItem("터미널 설정…", .terminal))
        menu.addItem(settingsItem("권한 센터…", .permissions))
        menu.addItem(settingsItem("Claude 사용량…", .usage))
        menu.addItem(settingsItem("기억…", .memory))
    }

    /// Adds FloatTerm pane actions to a terminal's right-click menu.
    func appendContextItems(to menu: NSMenu, for pane: Ghostty.SurfaceView) {
        menu.addItem(.separator())
        appendPaneItems(to: menu, for: pane, includeBasicSplits: false)
    }

    /// The menu behind the ⋯ button in each pane header.
    func paneMenu(for pane: Ghostty.SurfaceView) -> NSMenu {
        let menu = NSMenu(title: "패널")
        appendPaneItems(to: menu, for: pane, includeBasicSplits: true)
        return menu
    }

    private func appendPaneItems(to menu: NSMenu, for pane: Ghostty.SurfaceView, includeBasicSplits: Bool) {
        let presets = FloatPresetStore.shared.presets
        let controller = pane.window?.windowController as? BaseTerminalController

        if includeBasicSplits {
            menu.addItem(paneActionItem("오른쪽 분할", pane, .binding("new_split:right"), symbol: "rectangle.righthalf.inset.filled"))
            menu.addItem(paneActionItem("아래 분할", pane, .binding("new_split:down"), symbol: "rectangle.bottomhalf.inset.filled"))
            menu.addItem(paneActionItem("새 탭", pane, .binding("new_tab"), symbol: "plus.rectangle.on.rectangle"))
            menu.addItem(.separator())
        }

        if presets.isEmpty {
            menu.addItem(settingsItem("프리셋 추가…", .presets))
        } else {
            menu.addItem(submenuItem("프리셋 → 오른쪽 분할", presets, .split(.right), pane: pane, symbol: "rectangle.righthalf.inset.filled"))
            menu.addItem(submenuItem("프리셋 → 아래 분할", presets, .split(.down), pane: pane, symbol: "rectangle.bottomhalf.inset.filled"))
            menu.addItem(submenuItem("프리셋 → 새 탭", presets, .tab, pane: pane, symbol: "plus.rectangle.on.rectangle"))
        }
        menu.addItem(paneActionItem("이 세션을 프리셋으로 저장", pane, .saveSession(.new), symbol: "square.and.arrow.down"))
        if pane.floatLaunch?.presetName.isEmpty == false {
            menu.addItem(paneActionItem("현재 프리셋을 이 세션으로 업데이트", pane, .saveSession(.updateCurrent), symbol: "arrow.triangle.2.circlepath"))
        }

        let browser = FloatBrowserStore.shared.model(for: pane.id.uuidString)
        menu.addItem(.separator())
        menu.addItem(paneActionItem(browser?.isVisible == true ? "브라우저 숨기기" : "브라우저 열기", pane, .toggleBrowser, symbol: "globe"))
        if browser != nil {
            menu.addItem(paneActionItem("브라우저 닫기 (메모리 해제)", pane, .closeBrowser))
        }

        let profiles = FloatProfileStore.shared
        if profiles.all.count > 1 {
            let item = NSMenuItem(title: "Claude 계정 전환", action: nil, keyEquivalent: "")
            item.setImageIfDesired(systemSymbolName: "person.2.circle")
            let submenu = NSMenu(title: item.title)
            let current = currentProfile(of: pane)
            for profile in profiles.all {
                let email = profiles.accounts[profile.id]?.email ?? "로그인 안 됨"
                let entry = paneActionItem("\(profile.name) — \(email)", pane, .switchAccount(profile))
                entry.state = profile.id == current.id ? .on : .off
                submenu.addItem(entry)
            }
            item.submenu = submenu
            menu.addItem(.separator())
            menu.addItem(item)
        }

        let cloudProfile = currentProfile(of: pane)
        let cloudStatus = FloatCloudConnectRules.statusLabel(
            hasLoginCredentials: FloatClaudeLoginCache.shared.hasLogin(cloudProfile),
            tokenPreferred: FloatClaudeTokenPreference.shared.isPreferred(cloudProfile.id))
        menu.addItem(paneActionItem("Claude 클라우드 연결 (\(cloudStatus))", pane, .cloudConnect(cloudProfile), symbol: "cloud"))

        let controllerItem = paneActionItem("이 창을 컨트롤러로 지정", pane, .toggleController, symbol: "antenna.radiowaves.left.and.right")
        controllerItem.state = FloatController.isController(pane.id.uuidString) ? .on : .off
        menu.addItem(controllerItem)

        menu.addItem(.separator())
        if controller?.surfaceTree.isSplit == true {
            menu.addItem(paneActionItem("패널 확대/복원", pane, .binding("toggle_split_zoom"), symbol: "arrow.up.left.and.arrow.down.right"))
            menu.addItem(paneActionItem("새 창으로 분리", pane, .detach, symbol: "macwindow.badge.plus"))
        }

        let candidates = controller?.floatMergeCandidates ?? []
        if !candidates.isEmpty {
            let item = NSMenuItem(title: "다른 창을 여기로 합치기", action: nil, keyEquivalent: "")
            item.setImageIfDesired(systemSymbolName: "rectangle.stack.badge.plus")
            let submenu = NSMenu(title: item.title)
            if candidates.count > 1 {
                submenu.addItem(paneActionItem("모든 창", pane, .mergeAll))
                submenu.addItem(.separator())
            }
            for candidate in candidates {
                submenu.addItem(paneActionItem(FloatWindowTitles.title(for: candidate), pane, .merge(candidate)))
            }
            item.submenu = submenu
            menu.addItem(item)
        }

        menu.addItem(.separator())
        if FloatUpdater.shared.isUpdateReady {
            menu.addItem(updateItem())
        }
        let settings = settingsItem("Floaterm 설정…", .presets)
        settings.keyEquivalent = ""
        settings.setImageIfDesired(systemSymbolName: "gearshape")
        menu.addItem(settings)

        if includeBasicSplits {
            menu.addItem(paneActionItem("패널 닫기", pane, .binding("close_surface"), symbol: "xmark"))
        }
    }

    private enum PaneAction {
        case binding(String)
        case detach
        case merge(TerminalController)
        case mergeAll
        case switchAccount(FloatProfile)
        case cloudConnect(FloatProfile)
        case toggleBrowser
        case closeBrowser
        case saveSession(FloatSessionPreset.Mode)
        case toggleController
    }

    private func currentProfile(of pane: Ghostty.SurfaceView) -> FloatProfile {
        let store = FloatProfileStore.shared
        if let status = FloatUsageMonitor.shared.byPane[pane.id.uuidString] {
            return store.profile(configDirectory: status.configDirectory)
        }
        return store.profile(id: pane.floatLaunch?.profileID)
    }

    private struct PaneCommand {
        weak var pane: Ghostty.SurfaceView?
        let action: PaneAction
    }

    private func paneActionItem(_ title: String, _ pane: Ghostty.SurfaceView, _ action: PaneAction, symbol: String? = nil) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: #selector(runPaneAction(_:)), keyEquivalent: "")
        item.target = self
        item.representedObject = PaneCommand(pane: pane, action: action)
        if let symbol { item.setImageIfDesired(systemSymbolName: symbol) }
        return item
    }

    @objc private func runPaneAction(_ sender: NSMenuItem) {
        guard let command = sender.representedObject as? PaneCommand,
              let pane = command.pane,
              let controller = pane.window?.windowController as? BaseTerminalController else { return }
        switch command.action {
        case .binding(let action):
            controller.performAction(action, on: pane)
        case .detach:
            controller.floatDetach(pane)
        case .merge(let source):
            controller.floatMerge(from: source)
        case .mergeAll:
            for source in controller.floatMergeCandidates {
                controller.floatMerge(from: source)
            }
        case .switchAccount(let profile):
            FloatAccountSwitcher.switchPane(pane, to: profile, interactive: true)
        case .cloudConnect(let profile):
            FloatCloudConnect.shared.start(profile, pane: pane)
        case .toggleBrowser:
            FloatBrowserStore.shared.toggle(for: pane)
        case .closeBrowser:
            FloatBrowserStore.shared.close(for: pane.id.uuidString)
        case .saveSession(let mode):
            FloatSessionPresetAction.saveFromMenu(pane: pane, mode: mode)
        case .toggleController:
            FloatController.toggle(paneID: pane.id.uuidString)
        }
    }

    // MARK: Item builders

    private func sectionHeader(_ title: String) -> NSMenuItem {
        if #available(macOS 14.0, *) {
            return NSMenuItem.sectionHeader(title: title)
        }
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        return item
    }

    private func actionItem(_ preset: FloatPreset, _ target: FloatPresetLauncher.Target, title: String, pane: Ghostty.SurfaceView? = nil) -> NSMenuItem {
        let item = NSMenuItem(title: title.isEmpty ? "이름 없음" : title, action: #selector(runPreset(_:)), keyEquivalent: "")
        item.target = self
        item.representedObject = Action(preset: preset, target: target, pane: pane)
        item.toolTip = preset.command.isEmpty ? preset.resolvedFolder : "\(preset.command)  —  \(preset.folder)"
        return item
    }

    private func submenuItem(_ title: String, _ presets: [FloatPreset], _ target: FloatPresetLauncher.Target, pane: Ghostty.SurfaceView? = nil, symbol: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.setImageIfDesired(systemSymbolName: symbol)
        let submenu = NSMenu(title: title)
        for preset in presets {
            submenu.addItem(actionItem(preset, target, title: preset.name, pane: pane))
        }
        item.submenu = submenu
        return item
    }

    private func settingsItem(_ title: String, _ tab: FloatSettingsWindowController.Tab, key: String = "") -> NSMenuItem {
        let item = NSMenuItem(title: title, action: #selector(openSettings(_:)), keyEquivalent: key)
        if !key.isEmpty { item.keyEquivalentModifierMask = [.command, .shift, .option] }
        item.target = self
        item.representedObject = tab
        return item
    }

    private func updateItem() -> NSMenuItem {
        let item = NSMenuItem(title: "🔄 새 버전 적용 (재시작)", action: #selector(applyUpdate), keyEquivalent: "")
        item.target = self
        return item
    }

    @objc private func applyUpdate() {
        FloatUpdater.shared.confirmAndApply()
    }

    @objc private func runPreset(_ sender: NSMenuItem) {
        guard let action = sender.representedObject as? Action else { return }
        FloatPresetLauncher.launch(action.preset, target: action.target, at: action.pane, source: "menu")
    }

    @objc private func openSettings(_ sender: NSMenuItem) {
        let tab = sender.representedObject as? FloatSettingsWindowController.Tab ?? .presets
        FloatSettingsWindowController.show(tab)
    }
}

/// Top-level "🔄 새 버전 업그레이드" menu bar item, placed right after Help.
/// Shown only while FloatUpdater has a staged update, so the user does not forget it.
final class FloatUpgradeMenu: NSObject, NSMenuDelegate {
    static let shared = FloatUpgradeMenu()

    static let itemTitle = "🔄 새 버전 업그레이드"
    static let readyInfo = "준비된 새 버전이 있어"
    private static let helpTitles = ["Help", "도움말"]

    private let item = NSMenuItem(title: FloatUpgradeMenu.itemTitle, action: nil, keyEquivalent: "")
    private let submenu = NSMenu(title: FloatUpgradeMenu.itemTitle)
    private var cancellables = Set<AnyCancellable>()
    /// Guards against re-entry: moving the item posts menu change notifications.
    private var syncing = false

    /// Called once at launch, after FloatMenu.install().
    func install() {
        submenu.delegate = self
        item.submenu = submenu
        FloatUpdater.shared.$isUpdateReady
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.sync() }
            .store(in: &cancellables)
        // Ghostty and other features add or remove menus; keep the item after Help.
        NotificationCenter.default.publisher(for: NSMenu.didChangeItemNotification)
            .sink { [weak self] _ in self?.sync() }
            .store(in: &cancellables)
        sync()
    }

    /// Places the item after Help while an update is staged, removes it otherwise.
    /// Does nothing when the item is already where it should be.
    private func sync() {
        guard !syncing, let mainMenu = NSApp.mainMenu else { return }
        syncing = true
        defer { syncing = false }

        let others = mainMenu.items.filter { $0 !== item }
        let helpIndex = Self.helpIndex(in: others, helpMenu: NSApp.helpMenu)
        guard let index = Self.desiredIndex(isReady: FloatUpdater.shared.isUpdateReady, helpIndex: helpIndex, otherCount: others.count) else {
            if item.menu != nil { item.menu?.removeItem(item) }
            return
        }
        if item.menu === mainMenu, mainMenu.index(of: item) == index { return }
        item.menu?.removeItem(item)
        mainMenu.insertItem(item, at: index)
    }

    // MARK: Pure logic (unit tested)

    /// Index of the Help menu item among `items`, matched by submenu identity when the
    /// help menu is known, otherwise by title.
    static func helpIndex(in items: [NSMenuItem], helpMenu: NSMenu?) -> Int? {
        items.firstIndex { item in
            if let helpMenu { return item.submenu === helpMenu }
            return helpTitles.contains(item.title)
        }
    }

    /// Index right after Help, or the end when there is no Help menu.
    static func insertionIndex(helpIndex: Int?, itemCount: Int) -> Int {
        helpIndex.map { $0 + 1 } ?? itemCount
    }

    /// Target index among the other menu items, or nil when the item should be hidden.
    static func desiredIndex(isReady: Bool, helpIndex: Int?, otherCount: Int) -> Int? {
        guard isReady else { return nil }
        return insertionIndex(helpIndex: helpIndex, itemCount: otherCount)
    }

    static func infoTitle(stagedAt: Date?) -> String {
        guard let stagedAt else { return readyInfo }
        return "\(readyInfo) · \(stagedAt.formatted(date: .omitted, time: .shortened))"
    }

    // MARK: Submenu

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let apply = NSMenuItem(title: "지금 적용 (재시작)", action: #selector(applyNow), keyEquivalent: "")
        apply.target = self
        menu.addItem(apply)
        menu.addItem(.separator())
        let info = NSMenuItem(title: Self.infoTitle(stagedAt: FloatUpdater.shared.stagedAt), action: nil, keyEquivalent: "")
        info.isEnabled = false
        menu.addItem(info)
    }

    @objc private func applyNow() {
        FloatUpdater.shared.confirmAndApply()
    }
}

/// Menu bar band: the cats with CPU, RAM and disk readings. When macOS hides it for lack of room
/// (e.g. right of the notch) it shrinks to the cats alone; see FloatBandLayout.
/// Claude plan usage lives in the click popover and the right-click menu, not in the band.
final class FloatStatusItem: NSObject {
    static let shared = FloatStatusItem()

    private var item: NSStatusItem?
    private var layout = FloatBandLayout()
    private var screenObserver: NSObjectProtocol?

    func start() {
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in
            self?.layout.screenChanged()
            self?.refresh()
        }
        refresh()
        startSampling()
    }

    func refresh() {
        guard let reading = FloatSystemModel.shared.reading else {
            if let item { NSStatusBar.system.removeStatusItem(item) }
            item = nil
            return
        }
        let item = self.item ?? NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        self.item = item
        var pingko: NSAttributedString?
        var aka: NSAttributedString?
        if !Self.catsOff {
            pingko = Self.catSegment(pingkoAttachment, image: pingkoImage)
            aka = Self.catSegment(akaAttachment, image: akaImage)
        }
        lastTitle = Self.bandTitle(reading, disk: FloatSystemModel.shared.disk, pingko: pingko, aka: aka, mode: layout.mode)
        item.button?.attributedTitle = lastTitle
        item.button?.toolTip = Self.monitorTooltip(reading)
        item.button?.imagePosition = .noImage
        item.button?.target = self
        item.button?.action = #selector(buttonClicked(_:))
        item.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
    }

    /// Cat frames arrive every tick: swap both attachments' images and redraw the same title.
    private func showCats(pingko: NSImage, aka: NSImage) {
        pingkoImage = pingko
        akaImage = aka
        guard !Self.catsOff, let button = item?.button else { return }
        pingkoAttachment.image = pingko
        akaAttachment.image = aka
        button.attributedTitle = lastTitle
        button.needsDisplay = true
    }

    /// Full: cats with the CPU/RAM/swap/disk readings. Compact: the two cats alone, no numbers.
    /// With the cats off there is nothing to shrink to, so the readings stay.
    static func bandTitle(_ reading: FloatSystemReading, disk: (available: Int64, total: Int64)?,
                          pingko: NSAttributedString?, aka: NSAttributedString?,
                          mode: FloatBandLayout.Mode) -> NSAttributedString {
        guard mode == .compact, let pingko, let aka else {
            return monitorTitle(reading, disk: disk, pingko: pingko, aka: aka)
        }
        let font = NSFont.monospacedDigitSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .medium)
        let result = NSMutableAttributedString(attributedString: pingko)
        result.append(NSAttributedString(string: "\u{2009}", attributes: [.font: font]))
        result.append(aka)
        return result
    }

    /// One cat as an inline attachment. The frame is sized up front, so a frame change never moves the text.
    static func catSegment(_ attachment: NSTextAttachment, image: NSImage?) -> NSAttributedString {
        attachment.image = image
        let size = FloatCatArt.catSize
        attachment.bounds = NSRect(x: 0, y: -3, width: size.width, height: size.height)
        return NSAttributedString(attachment: attachment)
    }

    /// Left click: the usage popover. Right click: the menu (accounts, cat switch).
    @objc private func buttonClicked(_ sender: NSStatusBarButton) {
        guard let event = NSApp.currentEvent else { return }
        if event.type == .rightMouseUp {
            NSMenu.popUpContextMenu(menu(), with: event, for: sender)
        } else {
            togglePopover(from: sender)
        }
    }

    // MARK: CPU, memory and disk readings

    static let catsOffKey = "floatCatsOff"
    static var catsOff: Bool { UserDefaults.standard.bool(forKey: catsOffKey) }

    private var sampleTimer: Timer?
    private var processTimer: Timer?
    private var popover: NSPopover?
    private var lastDiskRead: Date?
    private let sampler = FloatSystemSampler()
    private let processSampler = FloatProcessSampler()
    private let cats = FloatCatAnimator()
    /// Each cat is its own inline image: 핑코 right before the CPU reading, 아카 right before the RAM reading.
    private let pingkoAttachment = NSTextAttachment()
    private let akaAttachment = NSTextAttachment()
    private var pingkoImage: NSImage?
    private var akaImage: NSImage?
    private var lastTitle = NSAttributedString()

    /// Every 2 seconds: CPU and memory, the cats' pace, and the disk (read at most every 30 seconds).
    private func startSampling() {
        cats.onImages = { [weak self] pingko, aka in self?.showCats(pingko: pingko, aka: aka) }
        sampleTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in self?.sample() }
        sample()
    }

    private func sample() {
        let reading = sampler.sample()
        let model = FloatSystemModel.shared
        model.reading = reading
        if lastDiskRead.map({ Date().timeIntervalSince($0) >= 30 }) ?? true {
            lastDiskRead = Date()
            model.disk = FloatDiskSampler.read().map { (available: $0.available, total: $0.total) }
        }
        cats.setLoads(cpu: reading.cpuPercent, ram: reading.ramPressure)
        refresh()
        updateLayout()
        updateCats()
    }

    private var bandVisible: Bool {
        item?.button?.window?.occlusionState.contains(.visible) ?? false
    }

    /// Too little room (hidden band) drops the numbers; FloatBandLayout retries them later.
    private func updateLayout() {
        guard !Self.catsOff, item != nil else { return }
        let before = layout.mode
        if layout.observe(visible: bandVisible, now: Date()) != before {
            refresh()
        }
    }

    /// Cats run only while the bar is on screen and the cat switch is on. Off: they leave the bar.
    private func updateCats() {
        let onScreen = bandVisible
        if Self.catsOff {
            cats.stop()
        } else if onScreen {
            if !cats.isRunning { cats.start() }
        } else {
            cats.stop()
        }
    }

    @objc private func toggleCats() {
        UserDefaults.standard.set(!Self.catsOff, forKey: Self.catsOffKey)
        updateCats()
        refresh()
    }

    /// "핑코 CPU 37%  아카 RAM 11.2/16GB  스왑 2.1GB  디스크 42GB 남음": RAM colour follows the pressure level,
    /// swap is highlighted while it grows, disk turns red below 10% free. A given cat sits right before its reading.
    static func monitorTitle(_ reading: FloatSystemReading, disk: (available: Int64, total: Int64)?,
                             pingko: NSAttributedString? = nil, aka: NSAttributedString? = nil) -> NSAttributedString {
        let font = NSFont.monospacedDigitSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .medium)
        let dim: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.secondaryLabelColor]
        func part(_ text: String, _ color: NSColor) -> NSAttributedString {
            NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: color])
        }
        let thinSpace = NSAttributedString(string: "\u{2009}", attributes: dim)
        let result = NSMutableAttributedString()
        if let pingko {
            result.append(pingko)
            result.append(thinSpace)
        }
        result.append(NSAttributedString(string: "CPU \(Int(reading.cpuPercent.rounded()))%", attributes: dim))
        let usedGB = Double(reading.memory.used) / 1_000_000_000
        let totalGB = Double(reading.memory.total) / 1_000_000_000
        let ramColor: NSColor = switch reading.pressure {
        case .normal: .secondaryLabelColor
        case .warning: .systemOrange
        case .critical: .systemRed
        }
        result.append(NSAttributedString(string: "  "))
        if let aka {
            result.append(aka)
            result.append(thinSpace)
        }
        result.append(part(String(format: "RAM %.1f/%.0fGB", usedGB, totalGB), ramColor))
        if reading.swap.used > 0 {
            let gb = Double(reading.swap.used) / 1_000_000_000
            result.append(NSAttributedString(string: "  "))
            result.append(part(String(format: "스왑 %.1fGB", gb), reading.swapGrowing ? .systemOrange : .secondaryLabelColor))
        }
        if let disk {
            let low = FloatDiskMath.isLow(available: disk.available, total: disk.total)
            result.append(NSAttributedString(string: "  "))
            result.append(part("디스크 \(FloatDiskMath.gigabytes(disk.available)) 남음", low ? .systemRed : .secondaryLabelColor))
        }
        return result
    }

    static func monitorTooltip(_ reading: FloatSystemReading) -> String {
        let usedGB = Double(reading.memory.used) / 1_000_000_000
        let totalGB = Double(reading.memory.total) / 1_000_000_000
        return "핑코 · CPU \(Int(reading.cpuPercent.rounded()))%\n아카 · RAM \(String(format: "%.1f/%.0fGB", usedGB, totalGB)) · 압력 \(reading.pressure.label)"
    }

    private func togglePopover(from button: NSStatusBarButton) {
        if let popover, popover.isShown {
            popover.performClose(nil)
            return
        }
        let popover = NSPopover()
        popover.behavior = .transient
        popover.delegate = self
        popover.contentViewController = NSHostingController(rootView: FloatUsagePopoverView(model: FloatSystemModel.shared))
        self.popover = popover
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        startProcessSampling()
    }

    /// The process list is sampled only while the popover is open.
    private func startProcessSampling() {
        sampleProcesses()
        processTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in self?.sampleProcesses() }
    }

    private func sampleProcesses() {
        FloatSystemModel.shared.rows = processSampler.sample(now: Date(), paneRoots: paneRoots())
    }

    private func paneRoots() -> [Int32: String] {
        var roots: [Int32: String] = [:]
        for entry in FloatControllerTools.allPanes() {
            guard let root = FloatPaneRoots.shared.root(for: entry.pane.id.uuidString) else { continue }
            roots[root.pid] = FloatTodoLabels.primaryLabel(
                preset: entry.pane.floatLaunch?.presetName ?? "",
                folder: FloatTodoLabels.folderName(cwd: entry.pane.pwd),
                title: entry.pane.title,
                isController: false)
        }
        return roots
    }

    private func menu() -> NSMenu {
        let menu = NSMenu()
        func line(_ label: String, _ window: FloatRateWindow?) {
            guard let window else { return }
            var text = "   \(label): \(FloatUsageStyle.remaining(window))% 남음"
            if let reset = window.resetsAt {
                text += " · 리셋 \(reset.formatted(date: .omitted, time: .shortened))"
            }
            let item = NSMenuItem(title: text, action: nil, keyEquivalent: "")
            item.isEnabled = false
            menu.addItem(item)
        }
        for row in FloatUsageMonitor.shared.allAccountRows() {
            let header = NSMenuItem(title: row.title, action: nil, keyEquivalent: "")
            header.isEnabled = false
            menu.addItem(header)
            if let quota = row.quota {
                line("5시간", quota.fiveHour)
                line("주간", quota.sevenDay)
                if quota.isSaved {
                    let saved = NSMenuItem(title: "   마지막 저장: \(quota.updatedAt.formatted(date: .abbreviated, time: .shortened))", action: nil, keyEquivalent: "")
                    saved.isEnabled = false
                    menu.addItem(saved)
                }
            } else {
                let none = NSMenuItem(title: "   아직 데이터 없음", action: nil, keyEquivalent: "")
                none.isEnabled = false
                menu.addItem(none)
            }
        }
        menu.addItem(.separator())
        let open = NSMenuItem(title: "Claude 사용량…", action: #selector(openUsage), keyEquivalent: "")
        open.target = self
        menu.addItem(open)
        let cats = NSMenuItem(title: "고양이 끄기 (핑코·아카)", action: #selector(toggleCats), keyEquivalent: "")
        cats.target = self
        cats.state = Self.catsOff ? .on : .off
        menu.addItem(cats)
        return menu
    }
}

extension FloatStatusItem: NSPopoverDelegate {
    func popoverDidClose(_ notification: Notification) {
        processTimer?.invalidate()
        processTimer = nil
    }

    @objc private func openUsage() {
        FloatSettingsWindowController.show(.usage)
    }
}

/// Entry point called from AppDelegate.
enum FloatTerm {
    /// True inside the unit-test host, which launches this app too.
    static var isUnitTestHost: Bool {
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
    }

    static func applicationDidFinishLaunching() {
#if DEBUG
        // Preview hook for screenshots (see float/build.sh --preview-todo): only the to-do window,
        // against the scratch folder named by FLOATTERM_PREVIEW_SUPPORT_DIR. Starts no services.
        if ProcessInfo.processInfo.environment["FLOATTERM_PREVIEW_TODO"] == "1" {
            FloatTodoWindowController.show()
            return
        }
#endif
        // The test host must start no services: each one adds menu bar items and touches the user's Claude setup.
        // (A test run had stacked a second quota strip in the menu bar this way.)
        guard !isUnitTestHost else { return }
        try? FloatPaths.ensureSupportDirectory()
        // Load the saved limits before any UI shows quota (fallback when a login is offline).
        _ = FloatLimitStore.shared
        FloatMenu.shared.install()
        // Report unsigned presets so the controller can review them after launch.
        DispatchQueue.main.async {
            FloatPresetStore.shared.handleLaunch()
            FloatPresetStore.shared.notifyKeyMissingWhenAWindowExists()
        }
        FloatCloudMenu.shared.install()
        FloatUpgradeMenu.shared.install()
        FloatWelcomeWindowController.installAndShowIfFirstLaunch()
        FloatClaudeBridge.upgradeIfInstalled()
        FloatShell.warmUp()
        FloatDefaultPlugins.startAtLaunch()  // default plugin set per login, in the background; retries next launch on failure
        FloatPaneLoginCoordinator.shared.start()
        FloatUsageMonitor.shared.start()
        FloatStatusItem.shared.start()
        FloatNotifier.shared.start()
        FloatApprovedScriptTools.recoverAtLaunch()  // approved-script runs with no end row → one owner notice each
        FloatControlServer.shared.start()
        FloatMainStallWatchdog.shared.start()
        FloatSessionTracker.shared.start()
        FloatTokenBurnMonitor.shared.start()
        FloatEventRecorder.shared.start()
        FloatBrowserLifecycleController.shared.start()
        FloatResourceGuard.shared.start()
        FloatUpdater.shared.start()
        FloatUpdateResume.shared.start()
        MainActor.assumeIsolated { FloatTodoDeliveryController.shared.start() }
        FloatPaneRoleRenamer.shared.start()
        FloatScheduleDelivery.shared.start()
        if !FloatTerm.isUnitTestHost { FloatProxyDecisionCenter.shared.start() }  // proxy decisions: timer, pane lines, phone answers
        FloatPeerService.shared.start()  // listens on the tailnet address only while a peer is paired
        FloatMobileServer.shared.start()  // same rule: tailnet address only, while a phone is paired or invited
        if !FloatTerm.isUnitTestHost { FloatMobilePairBot.shared.start() }  // owner-bot question for a waiting pairing's six digits (owner chat only)
        FloatAPIServer.shared.start()  // local app API: loopback + api.sock only, while an app is connected (skips the test host)
        FloatMemoryBridge.upgradeIfInstalled()
        if !FloatTerm.isUnitTestHost { FloatAvatarStore.refreshHint() }
        if !FloatTerm.isUnitTestHost { FloatPracticeCollector.startLive() }  // practice.d collectors + finished to-dos
        if !FloatTerm.isUnitTestHost { FloatListsLive.start() }  // auto lists: built-ins + lists.d collectors
        MainActor.assumeIsolated { FloatMemory.shared.startIfEnabled() }
#if DEBUG
        // Screenshot hook for isolated test apps: opens one settings tab (e.g. "memory") at launch.
        if let tab = ProcessInfo.processInfo.environment["FLOATTERM_OPEN_SETTINGS"].flatMap(FloatSettingsWindowController.Tab.init) {
            FloatSettingsWindowController.show(tab)
        }
#endif
    }
}
