import AppKit
import Combine
import MicPhoneCore
import MicPhoneLink
import MicPhoneNetwork
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    let lab = KeyboardLab()
    private lazy var assistant = PermissionAssistant(lab: lab)
    let receiver = NSWindow(contentRect: .zero, styleMask: [.titled, .closable, .miniaturizable],
                            backing: .buffered, defer: false)
    let panel = FloatingControls(contentRect: .zero,
                                 styleMask: [.titled, .closable, .nonactivatingPanel, .utilityWindow],
                                 backing: .buffered, defer: false)
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let popover = NSPopover()
    private let reminder = InputReminder()
    private let network = NetworkMonitor()
    private let navigation = DesktopNavigation()
    private let settings = NSWindow(contentRect: .zero,
                                    styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                                    backing: .buffered, defer: false)
    private var remote: MacRemote?
    private var routing: InputRouting?
    private var subscriptions = Set<AnyCancellable>()
    private var interruptions = Set<Notification.Name>()
    private var resumeAfterWake = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        configureMenus()
        configureLab()
        observeSystem()
        #if DEBUG
        if CommandLine.arguments.contains("--self-check") {
            showReceiver()
            showPanel()
            runCheck()
            return
        }
        #endif
        network.start()
        network.$history.combineLatest(network.$enabled, network.$available, network.$allowMetered)
            .map { history, enabled, available, allowMetered in
                enabled && available ? history.menuTitle(allowMetered: allowMetered) : ""
            }
            .removeDuplicates()
            .sink { [weak self] value in self?.item.button?.title = value }
            .store(in: &subscriptions)
        let remote = MacRemote(buttons: RemoteLayout.load(primary: KeyboardLab.savedShortcut ?? []), canPost: lab.granted,
                               press: lab.pressRemote, release: lab.releaseRemote, presetDefaults: .standard)
        remote.lastPressUsedHID = { [lab] in lab.remoteUsesHID }
        remote.pressInSkydive = lab.pressInSkydive
        remote.keyFailureDescription = { ($0 as? KeyFailure)?.errorDescription ?? "发键出错，请重新检测" }
        lab.onRemoteVerification = { [weak remote] text, result in
            remote?.recordKeyVerification(text, failed: result == .failed, confirmed: result == .confirmed)
        }
        remote.useVirtualMicrophone()
        self.remote = remote
        let routing = InputRouting()
        routing.follow(remote)
        self.routing = routing
        remote.$audioState.combineLatest(remote.$audioStarted, routing.$recovery).sink { [weak self] state, started, recovery in
            let active = state == .streaming && started != nil
            let title: String
            let image: NSImage?
            if let recovery {
                title = "Mic Phone · " + recovery.title
                let symbol = recovery.isWarning ? "exclamationmark.triangle.fill" : "checkmark.circle.fill"
                let color: NSColor = recovery.isWarning ? .systemOrange : .systemGreen
                image = NSImage(systemSymbolName: symbol, accessibilityDescription: title)?
                    .withSymbolConfiguration(.init(paletteColors: [color]))
                image?.isTemplate = false
            } else {
                title = active ? "Mic Phone 正在收音" : (state == .streaming ? "Mic Phone 语音通道已连接" : "Mic Phone")
                image = NSImage(systemSymbolName: active ? "mic.fill" : "waveform", accessibilityDescription: title)
            }
            self?.item.button?.image = image
            self?.item.button?.toolTip = title
        }.store(in: &subscriptions)
        routing.$recovery.removeDuplicates().combineLatest(lab.$suspended.removeDuplicates())
            .sink { [weak self] recovery, suspended in
                guard let self else { return }
                self.reminder.update(recovery, remote: remote, routing: routing, suspended: suspended) { [weak self] in
                    guard let self, !self.popover.isShown, !self.lab.suspended else { return false }
                    return !self.settings.isKeyWindow || ![.overview, .microphone].contains(self.navigation.page)
                }
            }
            .store(in: &subscriptions)
        remote.$buttons.sink(receiveValue: RemoteLayout.save).store(in: &subscriptions)
        // A permission error can occur inside the session's own release callback.
        lab.$granted.removeDuplicates().receive(on: DispatchQueue.main).sink { granted in
            remote.updatePermission(granted)
        }.store(in: &subscriptions)

        settings.title = "Mic Phone"
        settings.titleVisibility = .hidden
        settings.titlebarAppearsTransparent = true
        settings.isReleasedWhenClosed = false
        settings.contentView = NSHostingView(rootView: RemoteSettings(
            navigation: navigation, remote: remote, routing: routing, lab: lab, network: network,
            showTest: { [weak self] in self?.showReceiver() }, releaseAll: { [weak self] in self?.cancel() },
            showMenu: { [weak self] in self?.togglePopover() }).environmentObject(assistant))
        settings.setContentSize(NSSize(width: 890, height: 614))
        if !settings.setFrameUsingName("MicPhoneDesktop") { settings.center() }
        settings.setFrameAutosaveName("MicPhoneDesktop")
        settings.delegate = self
        popover.behavior = .transient
        let content = NSHostingController(rootView: RemotePopover(
            remote: remote, routing: routing, lab: lab, network: network, navigate: { [weak self] page in
                self?.navigation.page = page
                self?.showSettings()
            },
            releaseAll: { [weak self] in self?.cancel() }, permissions: { [weak self] in
                self?.navigation.page = .overview
                self?.navigation.requestPermissions = true
                self?.showSettings()
            }))
        content.sizingOptions = .preferredContentSize
        popover.contentViewController = content
        if remote.paired && !UserDefaults.standard.bool(forKey: "pausedByUser") { remote.start() }
        showSettings()
    }

    private func configureLab() {
        receiver.title = "快捷键测试"
        receiver.isReleasedWhenClosed = false
        lab.window = receiver
        receiver.contentView = NSHostingView(rootView: ReceiverView(
            lab: lab, showPanel: { [weak self] in self?.showPanel() },
            releaseAll: { [weak self] in self?.cancel() }).environmentObject(assistant))
        receiver.setContentSize(NSSize(width: 536, height: 560))
        receiver.center()
        receiver.delegate = self
        panel.title = "按键控制器"
        panel.delegate = self
        panel.hidesOnDeactivate = false
        panel.level = .floating
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.contentView = NSHostingView(rootView: ControlView(lab: lab))
        panel.setContentSize(NSSize(width: 262, height: 468))
        if let screen = receiver.screen {
            let combined = receiver.frame.width + panel.frame.width + 18
            receiver.setFrameOrigin(NSPoint(x: max(screen.visibleFrame.minX, screen.visibleFrame.midX - combined/2),
                                            y: receiver.frame.minY))
        }
        NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp, .flagsChanged]) { [weak self] event in
            guard let self, self.receiver.isKeyWindow else { return event }
            return self.lab.receive(event)
        }
    }

    private func observeSystem() {
        let center = NSWorkspace.shared.notificationCenter
        center.addObserver(self, selector: #selector(refresh), name: NSWorkspace.didActivateApplicationNotification, object: nil)
        for name in [NSWorkspace.willSleepNotification, NSWorkspace.sessionDidResignActiveNotification,
                     NSWorkspace.screensDidSleepNotification] {
            center.addObserver(self, selector: #selector(suspend), name: name, object: nil)
        }
        for name in [NSWorkspace.didWakeNotification, NSWorkspace.sessionDidBecomeActiveNotification,
                     NSWorkspace.screensDidWakeNotification] {
            center.addObserver(self, selector: #selector(resume), name: name, object: nil)
        }
        DistributedNotificationCenter.default().addObserver(self, selector: #selector(suspend),
            name: Notification.Name("com.apple.screenIsLocked"), object: nil)
        DistributedNotificationCenter.default().addObserver(self, selector: #selector(resume),
            name: Notification.Name("com.apple.screenIsUnlocked"), object: nil)
    }

    @objc private func suspend(_ note: Notification) {
        interruptions.insert(note.name)
        guard !lab.suspended else { return }
        lab.suspended = true
        assistant.close()
        network.suspend(true)
        resumeAfterWake = remote?.listenerActive == true
        cancel()
        remote?.stop()
        lab.cancelReleaseChecks()
    }

    @objc private func resume(_ note: Notification) {
        switch note.name {
        case NSWorkspace.didWakeNotification: interruptions.remove(NSWorkspace.willSleepNotification)
        case NSWorkspace.sessionDidBecomeActiveNotification: interruptions.remove(NSWorkspace.sessionDidResignActiveNotification)
        case NSWorkspace.screensDidWakeNotification: interruptions.remove(NSWorkspace.screensDidSleepNotification)
        default: interruptions.remove(Notification.Name("com.apple.screenIsLocked"))
        }
        guard lab.suspended && interruptions.isEmpty else { return }
        lab.suspended = false
        network.suspend(false)
        routing?.refresh()
        refresh()
        if resumeAfterWake && remote?.paired == true { remote?.start() }
    }

    private func configureMenus() {
        item.button?.image = NSImage(systemSymbolName: "waveform", accessibilityDescription: "Mic Phone")
        item.button?.imagePosition = .imageLeading
        item.button?.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        item.button?.target = self
        item.button?.action = #selector(togglePopover)
        let menu = NSMenu()
        menu.addItem(withTitle: "Mic Phone 设置", action: #selector(showSettings), keyEquivalent: ",")
        menu.addItem(withTitle: "快捷键测试", action: #selector(showReceiver), keyEquivalent: "")
        menu.addItem(withTitle: "显示悬浮按钮", action: #selector(showPanel), keyEquivalent: "")
        menu.addItem(withTitle: "立即释放", action: #selector(cancel), keyEquivalent: "")
        menu.addItem(.separator())
        menu.addItem(withTitle: "退出 Mic Phone", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        for entry in menu.items where entry.action != nil && entry.keyEquivalent != "q" { entry.target = self }
        let bar = NSMenu()
        bar.addItem(NSMenuItem())
        bar.items[0].submenu = menu
        let edit = NSMenu(title: "编辑")
        edit.addItem(withTitle: "剪切", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "复制", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "粘贴", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "全选", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        bar.addItem(withTitle: edit.title, action: nil, keyEquivalent: "").submenu = edit
        NSApp.mainMenu = bar
    }

    @objc private func togglePopover() {
        guard let button = item.button else { return }
        if popover.isShown { popover.performClose(nil) }
        else {
            reminder.dismiss()
            network.refreshInventory()
            remote?.refreshAudioAvailability()
            routing?.refresh()
            refresh()
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        }
    }

    @objc private func showSettings() {
        if navigation.page == .overview || navigation.page == .microphone { reminder.dismiss() }
        popover.performClose(nil)
        network.refreshInventory()
        remote?.refreshAudioAvailability()
        routing?.refresh()
        NSApp.activate()
        settings.makeKeyAndOrderFront(nil)
        refresh()
    }

    @objc func showReceiver() {
        NSApp.activate()
        receiver.makeKeyAndOrderFront(nil)
        lab.refresh()
    }

    @objc func showPanel() {
        panel.setFrameTopLeftPoint(NSPoint(x: receiver.frame.maxX + 18, y: receiver.frame.maxY))
        if let screen = receiver.screen {
            panel.setFrame(panel.constrainFrameRect(panel.frame, to: screen), display: true)
        }
        panel.orderFrontRegardless()
    }

    @objc func refresh() {
        lab.refresh()
        assistant.foregroundChanged()
        if let target = lab.remoteTarget,
           target != NSWorkspace.shared.frontmostApplication?.processIdentifier || lab.remoteIssue != nil {
            cancel()
        }
    }
    @objc func cancel() {
        lab.cancel()
        if lab.remoteStarted != nil { remote?.releaseNow() }
    }
    func applicationDidBecomeActive(_ notification: Notification) {
        assistant.returned()
        remote?.refreshAudioAvailability()
        if let log = remote?.diagnostics, !log.inspecting { log.refreshDriverFiles() }
        routing?.refresh()
        refresh()
    }
    func applicationWillResignActive(_ notification: Notification) { cancel() }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        cancel()
        remote?.stop()
        reminder.dismiss()
        assistant.close()
        guard let routing, routing.isChanging else { return .terminateNow }
        Task {
            await routing.finishPendingChanges()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        network.stop()
        cancel()
        remote?.stop()
    }
    func windowDidResignKey(_ notification: Notification) { cancel() }
    func windowWillClose(_ notification: Notification) {
        if notification.object as? NSWindow === settings { remote?.hidePairing() }
        cancel()
    }
    func windowWillMiniaturize(_ notification: Notification) { cancel() }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showSettings()
        return true
    }
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.setActivationPolicy(.regular)
    app.delegate = delegate
    withExtendedLifetime(delegate) { app.run() }
}
