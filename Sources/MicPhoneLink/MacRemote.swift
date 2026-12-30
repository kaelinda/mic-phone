#if os(macOS)
import Combine
import CryptoKit
import Foundation
import Network

private extension CaptureIssue {
    var diagnostic: String {
        switch self {
        case .systemInterruption: return "iOS 系统中断了收音"
        case .mediaServicesLost: return "iPhone 音频服务不可用"
        case .routeChanged: return "iPhone 音频设备已变化"
        case .engineUnavailable: return "iPhone 录音引擎不可用"
        case .noInput: return "iPhone 麦克风没有返回音频"
        case .format: return "iPhone 麦克风采样格式异常"
        case .activationFailed: return "iPhone 无法启用音频会话"
        case .permissionDenied: return "iPhone 未授权使用麦克风"
        }
    }
}

@MainActor
public final class MacRemote: ObservableObject {
    public let diagnostics = MacDiagnostics()
    public var lastPressUsedHID: (() -> Bool)?
    // Only the host knows which key errors are safe to display and share.
    public var keyFailureDescription: ((Error) -> String)?
    /// Voice and stop are app-specific. Never fall back to the frontmost app.
    public var pressInSkydive: (([UInt16]) throws -> Void)?
    @Published public private(set) var skydiveEnabled: Bool
    private static let skydiveKey = "skydiveRemote.v1"
    @Published public private(set) var listening = false
    // A waiting listener is still alive and resumes itself when the path recovers.
    public var listenerActive: Bool { starting || listener != nil }
    @Published public private(set) var connected = false
    public var connectionID: UUID? { connected ? session.id : nil }
    @Published public private(set) var localNetworkDenied = false
    @Published public private(set) var phoneSetup: PhoneSetup?
    @Published public private(set) var trial: DeviceTrial?
    @Published public private(set) var pairingExpired = false
    @Published public private(set) var paired = false
    @Published public private(set) var phoneName = ""
    @Published public private(set) var pairingCode: String?
    @Published public private(set) var expiresAt: Date?
    @Published public private(set) var status = "尚未配对" {
        didSet {
            if oldValue != status { diagnostics.record("连接", status, failed: status == "启动失败") }
        }
    }
    @Published public private(set) var message: String?
    @Published public private(set) var activeID: String?
    @Published public private(set) var buttons: [RemoteButton]
    @Published private var library: PresetLibrary
    private let presetDefaults: UserDefaults?
    public var presets: [ShortcutPreset] { library.items }
    public var selectedPresetID: UUID? { library.selectedID }
    public var defaultPresetID: UUID? { library.defaultID }
    public var canEditPresets: Bool { session.active == nil && !releaseFailed }

    @Published public private(set) var audioState: AudioState = .idle
    @Published public private(set) var audioAvailable = false
    @Published public private(set) var audioLevel = 0.0
    @Published public private(set) var audioStarted: Date?
    @Published public private(set) var audioError: String?
    @Published public private(set) var voiceMode = false

    private struct TrustedPhone: Codable {
        let name: String
        let digest: Data
    }

    private let press: ([UInt16]) throws -> Void
    private let release: () throws -> Void
    private let store: SecretStore
    private let loadIdentity: () throws -> ServerIdentity
    private let loopback: Bool
    private var trusted: TrustedPhone?
    private var canPost: Bool
    private var layout: Layout
    private var listener: NWListener?
    private var starting = false
    private var generation = UUID()
    private var pending: [ObjectIdentifier: Channel] = [:]
    private var peer: Channel?
    private var session = ControlSession(now: 0)
    private var heartbeat: Task<Void, Never>?
    private var expiry: Task<Void, Never>?
    private var awaitingHeartbeat = false
    private var reconnectSince: TimeInterval?
    private var slowHeartbeat = false
    @Published public private(set) var qrRequested = false
    private var fingerprint = ""
    private var openTicket: PairingCode?
    private var ticketDeadline: TimeInterval = 0
    private var releaseFailed = false
    private var verifyingTrial: UUID?
    private var heldKeyDescription = ""

    private var available: () -> Bool = { false }
    private var openOutput: (() throws -> AudioOutput)?
    private var receiver: AudioReceiver?
    weak var inputRouting: InputRouting?

    private var advertisedLayout: Layout {
        var value = layout
        value.audioAvailable = audioAvailable
        value.voiceAvailable = true
        value.skydiveEnabled = skydiveEnabled
        value.waitingForHeartbeat = awaitingHeartbeat
        value.presets = presets
        value.selectedPresetID = selectedPresetID
        return value
    }

    private var canStartVoice: Bool {
        canPost && !releaseFailed && buttons.contains { $0.isMain && !$0.codes.isEmpty && $0.trigger != .tap }
    }

    var testEndpoint: NWEndpoint? {
        guard loopback, let port = listener?.port else { return nil }
        return .hostPort(host: "127.0.0.1", port: port)
    }

    public convenience init(buttons: [RemoteButton], canPost: Bool,
                            press: @escaping ([UInt16]) throws -> Void, release: @escaping () throws -> Void,
                            presetDefaults: UserDefaults? = nil) {
        self.init(buttons: buttons, canPost: canPost, press: press, release: release,
                  store: .keychain("mac.trusted.phone.v1"), loadIdentity: ServerIdentity.loadOrCreate,
                  loopback: false, presetDefaults: presetDefaults)
    }

    init(buttons: [RemoteButton], canPost: Bool, press: @escaping ([UInt16]) throws -> Void,
         release: @escaping () throws -> Void, store: SecretStore,
         loadIdentity: @escaping () throws -> ServerIdentity, loopback: Bool, presetDefaults: UserDefaults? = nil) {
        let saved = PresetLibrary(buttons: buttons, defaults: presetDefaults)
        let mapped = saved.applying(to: buttons)
        self.presetDefaults = presetDefaults
        self.skydiveEnabled = presetDefaults?.bool(forKey: Self.skydiveKey) ?? false
        self.library = saved
        self.buttons = mapped
        self.layout = Layout(mapped)
        self.canPost = canPost
        self.press = press
        self.release = release
        self.store = store
        self.loadIdentity = loadIdentity
        self.loopback = loopback
        diagnostics.record("按键", canPost ? "允许模拟按键" : "未授权模拟按键", failed: !canPost)
        do {
            if let data = try store.read() {
                trusted = try JSONDecoder().decode(TrustedPhone.self, from: data)
                paired = true
                phoneName = trusted?.name ?? ""
                status = "已暂停"
            }
        } catch {
            message = error.localizedDescription
            diagnostics.record("配对", "读取已配对设备失败", failed: true)
        }
    }

    public func start() {
        guard !listenerActive else { return }
        starting = true
        localNetworkDenied = false
        let key = UUID()
        generation = key
        status = "正在准备加密连接"
        message = nil
        Task { [weak self, loadIdentity] in
            do {
                let identity = try await Task.detached(priority: .userInitiated, operation: loadIdentity).value
                guard let self, self.generation == key else { return }
                self.starting = false
                try self.listen(identity)
            } catch {
                guard let self, self.generation == key else { return }
                self.starting = false
                self.hidePairing()
                self.status = "启动失败"
                self.message = error.localizedDescription
            }
        }
    }

    private func listen(_ identity: ServerIdentity) throws {
        fingerprint = identity.fingerprint
        let params = try identity.parameters()
        restrictToLAN(params)
        params.acceptLocalOnly = true
        if loopback { params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any) }
        let incoming = try NWListener(using: params)
        listener = incoming
        if !loopback {
            var service = NWListener.Service(name: serviceName(fingerprint), type: serviceType)
            service.noAutoRename = true
            incoming.service = service
        }
        incoming.stateUpdateHandler = { [weak self, weak incoming] state in
            MainActor.assumeIsolated {
                guard let self, let incoming, self.listener === incoming else { return }
                self.listenerDidChange(state)
            }
        }
        incoming.newConnectionHandler = { [weak self, weak incoming] connection in
            MainActor.assumeIsolated {
                guard let self, let incoming, self.listener === incoming, self.pending.count < 8 else {
                    connection.cancel()
                    return
                }
                self.accept(connection)
            }
        }
        incoming.start(queue: .main)
    }

    func listenerDidChange(_ state: NWListener.State) {
        guard listener != nil else { return }
        switch state {
        case .ready:
            localNetworkDenied = false
            listening = true
            status = connected ? "已连接" : "等待 iPhone 连接"
            if !releaseFailed { message = nil }
            if qrRequested { issueTicket() }
        case .waiting(let error):
            listening = false
            localNetworkDenied = error.localNetworkDenied
            status = "等待局域网"
            if !releaseFailed {
                message = localNetworkDenied ? "请在 Mac 系统设置中允许 Mic Phone 访问本地网络。" :
                    "请检查网络连接，局域网恢复后会自动继续。"
            }
            diagnostics.record("网络", "等待网络，错误码 \(error.errorCode)", failed: true)
        case .failed(let error):
            shutdown(status: "启动失败")
            localNetworkDenied = error.localNetworkDenied
            if !releaseFailed { message = "无法开启局域网连接，\(error.localizedDescription)" }
            diagnostics.record("网络", "监听失败，错误码 \(error.errorCode)", failed: true)
        default: break
        }
    }

    // Only a deliberate pause should prevent the phone retrying after sleep or a restart.
    public func pause() { shutdown(status: "已暂停", sending: .failed(.paused)) }
    public func stop() { shutdown(status: "已停止") }

    /// A policy denial can leave either a waiting listener or no listener at all.
    /// Only retry that failure; returning from Settings must not undo a manual pause.
    public func retryLocalNetwork(pairing: Bool) {
        guard localNetworkDenied, !connected else { return }
        if listenerActive { stop() }
        if pairing { showPairing() } else { start() }
    }

    private func shutdown(status: String, sending last: Message? = nil) {
        generation = UUID()
        starting = false
        listening = false
        localNetworkDenied = false
        hidePairing()
        drop("Mac \(status)", sending: last, unexpected: status == "启动失败")
        for connection in Array(pending.values) { connection.close() }
        listener?.cancel()
        listener = nil
        if !releaseFailed { message = nil }
        self.status = status
    }

    public func showPairing() {
        hidePairing()
        qrRequested = true
        if listening { issueTicket() } else { start() }
    }

    private func issueTicket() {
        let code = PairingCode(fingerprint: fingerprint)
        openTicket = code
        pairingCode = try? code.encoded()
        ticketDeadline = uptime() + 90
        expiresAt = Date().addingTimeInterval(90)
        qrRequested = false
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(90))
            self?.expirePairing(code.ticket)
        }
    }

    func expirePairing(_ ticket: Data) {
        guard openTicket?.ticket == ticket else { return }
        hidePairing()
        pairingExpired = true
    }

    public func hidePairing() {
        pairingExpired = false
        qrRequested = false
        openTicket = nil
        pairingCode = nil
        expiresAt = nil
    }

    public func disconnect() { drop("Mac 手动断开", sending: .failed(.disconnected), unexpected: false) }

    public func forget() {
        hidePairing()
        releaseNow()
        do { try store.clear() } catch {
            stop()
            message = "钥匙串移除失败，请重试。\(error.localizedDescription)"
            return
        }
        drop("解除配对", sending: .failed(.auth), unexpected: false)
        trusted = nil
        paired = false
        phoneName = ""
        if !releaseFailed { message = nil }
    }

    public func setSkydiveEnabled(_ enabled: Bool) {
        guard enabled != skydiveEnabled else { return }
        skydiveEnabled = enabled
        presetDefaults?.set(enabled, forKey: Self.skydiveKey)
        publishLayout(buttons)
    }

    public func setButtons(_ newValue: [RemoteButton]) {
        guard buttons != newValue else { return }
        // Existing callers may replace a single main key directly. Auxiliary
        // edits must leave the preset list, order and selection alone.
        if newValue.first(where: \.isMain) != buttons.first(where: \.isMain) {
            guard presets.count <= 1 else { return }
            library = PresetLibrary(buttons: newValue, defaults: nil)
            library.persist(to: presetDefaults)
        }
        publishLayout(newValue)
    }

    @discardableResult public func savePreset(_ preset: ShortcutPreset) -> Bool {
        editPresets { $0.save(preset) }
    }

    @discardableResult public func deletePreset(_ id: UUID) -> Bool {
        editPresets { $0.remove(id) }
    }

    @discardableResult public func movePreset(_ id: UUID, by offset: Int) -> Bool {
        editPresets { $0.move(id, by: offset) }
    }

    @discardableResult public func makeDefaultPreset(_ id: UUID) -> Bool {
        editPresets { $0.makeDefault(id) }
    }

    private func editPresets(_ edit: (inout PresetLibrary) -> Bool) -> Bool {
        var updated = library
        guard canEditPresets, edit(&updated) else { return false }
        applyPresets(updated)
        return true
    }

    private func applyPresets(_ updated: PresetLibrary, replyingTo id: UUID? = nil) {
        if updated.selectedID != selectedPresetID && trial?.mode.needsKeys == true { clearTrial() }
        if updated.selectedID != selectedPresetID,
           let next = updated.items.first(where: { $0.id == updated.selectedID }) {
            diagnostics.record("预设", "已切换 · \(next.title) · \(next.keyLabel)")
        }
        library = updated
        updated.persist(to: presetDefaults)
        publishLayout(updated.applying(to: buttons), replyingTo: id)
    }

    private func publishLayout(_ newValue: [RemoteButton], replyingTo id: UUID? = nil) {
        if trial?.mode.needsKeys == true, newValue.first(where: \.isMain) != buttons.first(where: \.isMain) {
            clearTrial()
        }
        layout = Layout(newValue)
        if buttons != newValue { buttons = newValue }
        var value = advertisedLayout
        value.selectionReply = id
        peer?.send(.layout(value, error: nil))
        if voiceMode && session.active == nil && !canStartVoice { endAudio("请先配置主按钮快捷键") }
    }

    public func updatePermission(_ granted: Bool) {
        if !granted || releaseFailed { releaseNow() }
        guard granted != canPost else { return }
        canPost = granted
        diagnostics.record("按键", granted ? "模拟按键已授权" : "模拟按键权限已关闭", failed: !granted)
        peer?.send(.permission(granted && !releaseFailed))
        if !granted && voiceMode { endAudio("请在 Mac 允许辅助功能权限") }
    }

    public func releaseNow() { releaseKey(cancelled: true) }

    public func clearTrial() {
        guard session.active == nil else { return }
        trial = nil
    }

    private func refreshTrial() {
        guard var result = trial, let receipt = receiver?.output?.receipt(at: uptime(), live: false),
              result.stream == receipt.stream, result.press == receipt.press else { return }
        result.reception = receipt.reception
        result.usage = receipt.usage
        if trial != result { trial = result }
    }

    public func recordKeyVerification(_ text: String, failed: Bool, confirmed: Bool = false) {
        diagnostics.record("松键校验", text, failed: failed)
        // The sender cancels its outstanding check before posting a new down.
        // A retry is a delivery attempt, not the final system state.
        guard let verifyingTrial, trial?.id == verifyingTrial, failed || confirmed else { return }
        trial?.releaseCheck = failed ? .warning(text) : .confirmed
        self.verifyingTrial = nil
    }

    private func releaseKey(cancelled: Bool, acknowledge: Bool = true) {
        guard let active = session.active else { return }
        do {
            try release()
            let held = uptime() - active.started
            session.end()
            verifyingTrial = nil
            if active.id == "main", trial?.press == active.number {
                verifyingTrial = trial?.id
                refreshTrial()
                trial?.released = true
                trial?.heldSeconds = held
                trial?.cancelled = cancelled || releaseFailed
            }
            activeID = nil
            if acknowledge { peer?.send(.ack(active.number, .released, reason: nil)) }
            let heldMS = Int((held * 1000).rounded())
            diagnostics.record("按键", "已释放 · 保持 \(heldMS) 毫秒 · \(heldKeyDescription)")
            heldKeyDescription = ""
            if releaseFailed {
                message = nil
                releaseFailed = false
                peer?.send(.permission(canPost))
            }
        } catch {
            if !releaseFailed {
                let reason = keyFailureDescription?(error) ?? "Mac 未确认释放，请检查辅助功能权限"
                diagnostics.record("按键", "释放失败，正在重试 · \(heldKeyDescription) · \(reason)", failed: true)
                releaseFailed = true
                message = reason
                peer?.send(.ack(active.number, .rejected, reason: reason))
                peer?.send(.permission(false))
            }
        }
        if voiceMode {
            if !cancelled && active.id == "main" && !releaseFailed { receiver?.voice?.drain() }
            else { receiver?.voice?.cancel() }
            audioStarted = nil
            audioLevel = 0
            if !canStartVoice { endAudio("请检查 Mac 辅助功能权限和主按钮快捷键") }
        }
    }

    private var latency: String {
        session.roundTripMS.map { "心跳往返 \($0) 毫秒" } ?? "尚无有效心跳"
    }

    private func drop(_ reason: String, sending last: Message? = nil, unexpected: Bool = true) {
        heartbeat?.cancel()
        expiry?.cancel()
        let old = peer
        peer = nil
        releaseNow()
        if !unexpected { reconnectSince = nil }
        if old != nil {
            let now = uptime()
            if unexpected && connected { reconnectSince = now }
            let gap = Int((now - session.lastReply) * 1_000)
            diagnostics.record("断开", "\(reason) · \(latency) · 已等待 \(gap) 毫秒", failed: unexpected)
        }
        awaitingHeartbeat = false
        slowHeartbeat = false
        endAudio(notify: last != nil)
        trial = nil
        phoneSetup = nil
        audioError = nil
        connected = false
        if listening { status = "等待 iPhone 连接" }
        old?.close(sending: last)
    }

    private func accept(_ connection: NWConnection) {
        let link = Channel(connection)
        let key = ObjectIdentifier(link)
        pending[key] = link
        link.onWaiting = { [weak self, weak link] in
            guard let self, let link, self.peer === link else { return }
            self.diagnostics.record("网络", "控制连接暂不可用，等待恢复 · \(self.latency)")
        }
        link.onClose = { [weak self, weak link] in
            self?.pending[key] = nil
            if let self, let link, self.peer === link {
                self.drop(link.closeReason ?? "控制连接关闭")
            }
        }
        link.onPacket = { [weak self, weak link] packet in
            guard let self, let link else { return }
            if self.peer === link { self.handle(packet.message, from: link) }
            else { self.authenticate(packet, from: link) }
        }
        link.start()
        DispatchQueue.main.asyncAfter(deadline: .now() + 8) { [weak link] in
            if link?.session == nil { link?.close() }
        }
    }

    private func authenticate(_ packet: Packet, from link: Channel) {
        if case let .audioBind(id, ticket) = packet.message {
            return bindAudio(link, sessionID: packet.session, id: id, ticket: ticket)
        }
        guard packet.session == nil, case let .hello(secret, pairing, name) = packet.message,
              secret.count == 32 else { return link.close() }
        var issued: Data?
        if pairing {
            guard let openTicket, openTicket.ticket == secret, uptime() < ticketDeadline
            else { return link.close(sending: .failed(.auth)) }
            releaseNow()
            guard !releaseFailed else { return link.close(sending: .failed(.busy)) }
            hidePairing()
            let token = newSecret()
            let device = TrustedPhone(name: RemoteButton.cleanTitle(name) ?? "iPhone", digest: Data(SHA256.hash(data: token)))
            do { try store.write(JSONEncoder().encode(device)) }
            catch {
                message = error.localizedDescription
                return link.close(sending: .failed(.auth))
            }
            drop("已重新配对", sending: .failed(.auth), unexpected: false)
            trusted = device
            phoneName = device.name
            paired = true
            issued = token
            if selectedPresetID != defaultPresetID {
                var updated = library
                updated.selectedID = defaultPresetID
                applyPresets(updated)
            }
        } else {
            guard trusted?.digest == Data(SHA256.hash(data: secret))
            else { return link.close(sending: .failed(.auth)) }
            drop("iPhone 已建立新会话", sending: .failed(.disconnected))
        }
        guard !releaseFailed else { return link.close(sending: .failed(.busy)) }
        pending[ObjectIdentifier(link)] = nil
        session = ControlSession(now: uptime())
        link.session = session.id
        peer = link
        message = nil
        status = "正在确认连接"
        link.send(.welcome(name: Host.current().localizedName ?? "Mac", token: issued, layout: advertisedLayout, permission: canPost))
        armDeadline()
        let id = session.id
        heartbeat = Task { [weak self] in
            while !Task.isCancelled {
                guard self?.session.id == id, self?.peer != nil else { return }
                self?.ping()
                do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
            }
        }
    }

    private func ping() {
        guard checkHeartbeat(at: uptime()) else { return }
        checkAudio()
        refreshTrial()
        let now = uptime()
        let input = inputRouting.map {
            MacInputStatus(name: $0.currentName, isMicPhone: $0.currentIsMicPhone,
                           isChanging: $0.isChanging || $0.isRetrying, automatic: $0.enabled)
        }
        let receipt = receiver?.output?.receipt(at: now, live: audioStarted != nil)
        peer?.send(.ping(session.ping(at: now), input: input, receipt: receipt))
    }

    // Check before processing queued input too. A delayed timer must never let
    // a late pong renew a key that should have already been released.
    private func checkHeartbeat(at now: TimeInterval) -> Bool {
        if session.expired(at: now) {
            drop("控制心跳超时（\(ControlSession.timeout) 秒）")
            return false
        }
        if connected && !awaitingHeartbeat && session.keyExpired(at: now) {
            awaitingHeartbeat = true
            let held = session.active != nil
            peer?.send(.layout(advertisedLayout, error: nil))
            releaseNow()
            let action = held ? "已触发保护松键" : "暂缓新按键"
            diagnostics.record("网络", "心跳中断 \(ControlSession.keyTimeout) 秒，\(action)，保留连接 · \(latency)")
        }
        return true
    }

    private func armDeadline() {
        expiry?.cancel()
        let start = ContinuousClock.now
        expiry = Task { [weak self] in
            for interval in [ControlSession.keyTimeout, ControlSession.timeout] {
                do { try await Task.sleep(until: start + .seconds(interval), tolerance: .milliseconds(5), clock: .continuous) }
                catch { return }
                guard !Task.isCancelled, self?.checkHeartbeat(at: uptime()) == true else { return }
            }
        }
    }

    private func handle(_ message: Message, from link: Channel) {
        let now = uptime()
        guard checkHeartbeat(at: now) else { return }
        switch message {
        case let .pong(number, held, setup):
            let gap = now - session.lastReply
            guard session.accept(number, at: now) else { return }
            armDeadline()
            if awaitingHeartbeat {
                awaitingHeartbeat = false
                // A fresh pong can be followed by a queued tap in the same TCP
                // burst. Only commands made after this round trip carry the new ID.
                layout = Layout(buttons)
                link.send(.layout(advertisedLayout, error: nil))
                diagnostics.record("网络", "原连接已恢复 · 心跳间隔 \(Int(gap * 1_000)) 毫秒 · \(latency)")
            } else if !connected {
                if let reconnectSince {
                    diagnostics.record("重连", "耗时 \(Int((now - reconnectSince) * 1_000)) 毫秒 · \(latency)")
                    self.reconnectSince = nil
                } else {
                    diagnostics.record("网络", latency)
                }
            } else if !slowHeartbeat && (session.roundTripMS ?? 0) >= 500 {
                diagnostics.record("网络", "延迟升高 · \(latency)")
                slowHeartbeat = true
            }
            if (session.roundTripMS ?? 0) < 250 { slowHeartbeat = false }
            if phoneSetup != setup {
                phoneSetup = setup
                if let setup, trial?.mode != setup.mode { clearTrial() }
            }
            if !connected {
                connected = true
                status = "已连接"
                link.send(.permission(canPost && !releaseFailed))
            }
            if let active = session.active, active.number != held { releaseNow() }
        case let .action(kind, id, pressID, version) where session.ready:
            handleAction(kind, id: id, number: pressID, version: version, link: link)
        case let .skydive(action, stream, pressID, version) where session.ready:
            handleAction(.tap, id: action.id, number: pressID, version: version, link: link,
                         stream: stream, skydive: action)
        case let .voiceBegin(stream, pressID, version) where session.ready:
            handleAction(.begin, id: "main", number: pressID, version: version, link: link, stream: stream)
        case let .voiceEnd(number, cancelled, issue) where session.ready:
            if voiceMode, session.active?.number == number, session.active?.id == "main" {
                releaseKey(cancelled: cancelled)
                if cancelled, let issue {
                    diagnostics.record("手机收音", "\(issue.diagnostic) · 本句已取消，请重新按下", failed: true)
                }
            } else {
                link.send(.ack(number, .released, reason: nil))
            }
        case let .voiceOpen(id) where session.ready:
            offerAudio(id, to: link, voice: true)
        case let .audioOpen(id) where session.ready:
            offerAudio(id, to: link, voice: false)
        case let .audioStop(id, _, retryable, issue) where session.ready:
            guard id == receiver?.id else { return }
            if retryable == true {
                endAudio("手机端音频连接中断或超时", notify: false, retryable: true)
            } else {
                endAudio(issue?.diagnostic, notify: false)
            }
        case let .selectPreset(id, version) where session.ready:
            guard canEditPresets, version == layout.version, presets.contains(where: { $0.id == id }) else {
                var reply = advertisedLayout
                reply.selectionReply = id
                let reason = canEditPresets ? "预设已变化，请重新选择" : "请先释放按键再切换"
                diagnostics.record("预设", "切换失败 · \(reason)", failed: true)
                return link.send(.layout(reply, error: reason))
            }
            var updated = library
            updated.selectedID = id
            applyPresets(updated, replyingTo: id)
        case let .edit(edit, version) where session.ready:
            guard version == layout.version, let updated = layout.edited(edit) else {
                return link.send(.layout(advertisedLayout, error: "配置已变化或按钮无效，请检查后重试"))
            }
            setButtons(updated.buttons)
        case .goodbye(let remove, let reason):
            if remove { return forget() }
            switch reason {
            case .background: drop("iPhone 进入后台", unexpected: false)
            case .inactive: drop("iPhone 未回到前台（\(ControlSession.timeout) 秒）", unexpected: false)
            case .pairing: drop("iPhone 开始重新配对", unexpected: false)
            case .manual: drop("iPhone 手动断开", unexpected: false)
            case .heartbeat: drop("iPhone 等待 Mac 心跳超时")
            case nil: drop("iPhone 主动断开", unexpected: false)
            }
        default: drop("收到不符合当前会话的消息")
        }
    }

    private func handleAction(_ kind: Action, id: String, number: UInt64, version: UUID, link: Channel,
                              stream: UUID? = nil, skydive: SkydiveAction? = nil) {
        if kind == .end {
            if session.active?.number == number && session.active?.id == id { releaseKey(cancelled: voiceMode) }
            else { link.send(.ack(number, .released, reason: nil)) }
            return
        }
        guard session.claim(number) else {
            link.send(.ack(number, session.active?.number == number ? .pressed : .released, reason: nil))
            return
        }
        if id == "main" { clearTrial() }
        // Snapshot the configured mapping. Never log a phone-supplied ID or
        // look up the release against a layout edited during the hold.
        var detail = "#\(number)"
        func reject(_ reason: String) {
            receiver?.voice?.reject(number)
            diagnostics.record("按键", "操作被拒绝 · \(detail) · \(reason)", failed: true)
            link.send(.ack(number, .rejected, reason: reason))
        }
        guard !awaitingHeartbeat else { return reject("网络尚未恢复，请重新按下") }
        guard layout.version == version else { return reject("按键指令已过期，请重新按下") }
        guard let button = skydive?.button ?? buttons.first(where: { $0.id == id }) else { return reject("按钮已不存在") }
        let preset = button.isMain ? presets.first { $0.id == selectedPresetID } : nil
        detail += " · \(preset?.title ?? button.title) · \(button.keyLabel)"
        guard canPost else { return reject("请在 Mac 授权模拟按键") }
        guard !releaseFailed else { return reject("上次释放未确认，请检查 Mac") }
        guard session.active == nil else { return reject("上一个按键仍在保持，请先释放") }
        guard !button.codes.isEmpty else { return reject("请先在 Mac 配置快捷键") }
        guard (button.trigger == .tap) == (kind == .tap) else { return reject("按钮触发方式已变化，请重试") }
        var send = press
        if let skydive {
            guard skydiveEnabled, !voiceMode, stream == receiver?.id else {
                return reject("Skydive 设置或收音状态已变化，请重试")
            }
            if skydive != .stop {
                guard audioState == .streaming, let output = receiver?.output,
                      output.hasReceivedAudio, output.healthy() else {
                    return reject("请先开始无线收音")
                }
                guard let route = inputRouting, route.currentIsMicPhone, !route.isChanging, !route.isRetrying else {
                    return reject("请先将 Mac 系统输入切到 Mic Phone")
                }
            }
            if skydive != .open {
                guard let pressInSkydive else { return reject("请先在 Mac 打开 Skydive") }
                send = pressInSkydive
            }
        } else if let input = receiver {
            guard input.voice != nil else { return reject("无线麦克风正在收音") }
            guard !button.isMain || input.id == stream else { return reject("语音连接已变化，请重试") }
            guard input.output?.healthy() == true else { return reject("音频写入端未就绪") }
        } else if stream != nil {
            return reject("语音连接已断开，请重新开始收音")
        }
        do {
            // Both Esc taps run on the Mac in one turn. Only the final up acknowledges the command.
            if skydive == .stop {
                try send(button.codes)
                heldKeyDescription = detail
                session.begin(id, number: number, at: uptime())
                releaseKey(cancelled: false, acknowledge: false)
                guard !releaseFailed else { return }
            }
            try send(button.codes)
            self.message = nil
            heldKeyDescription = detail
            session.begin(id, number: number, at: uptime())
            activeID = id
            if button.isMain {
                trial = DeviceTrial(mode: voiceMode ? .voice : .keyboard, keyLabel: button.keyLabel,
                                    stream: stream, press: number)
            }
            let action = button.isMain ? "主按钮已按下" : "辅助按钮已按下"
            let mode = voiceMode && button.isMain ? "语音输入" : "仅按键"
            let route = skydive == .voice || skydive == .stop ? " · Skydive" :
                (lastPressUsedHID.map { $0() ? " · HID" : " · 会话" } ?? "")
            diagnostics.record("按键", "\(action) · \(mode)\(route) · \(detail)")
            if let input = receiver, let voice = input.voice {
                if button.isMain {
                    audioStarted = Date()
                    input.nextLevelUpdate = 0
                    if voice.begin(number, at: uptime()) != nil { audioLevel = input.output?.level ?? 0 }
                } else {
                    voice.cancel()
                }
            }
            if kind == .tap { releaseKey(cancelled: false) }
            else { link.send(.ack(number, .pressed, reason: nil)) }
        } catch {
            receiver?.voice?.reject(number)
            let reason = keyFailureDescription?(error) ?? "请检查权限或是否有按键冲突"
            diagnostics.record("按键", "按下失败 · \(detail) · \(reason)", failed: true)
            self.message = reason
            link.send(.ack(number, .rejected, reason: reason))
        }
    }
}

private final class AudioReceiver {
    let id: UUID
    var ticket: Data? = newSecret()
    var deadline = uptime() + 8
    var channel: Channel?
    var output: AudioOutput?
    var voice: VoicePlayback?
    var nextLevelUpdate: TimeInterval = 0

    init(id: UUID) {
        self.id = id
    }
}

extension MacRemote {
    public var diagnosticState: String {
        let input: String
        if let routing = inputRouting {
            input = routing.currentIsMicPhone ? "Mic Phone" :
                (routing.hasCurrentInput ? "其他设备" : "未检测到")
        } else {
            input = "未知"
        }
        let network = connected ? " · \(latency)" : ""
        return "\(status)\(network) · 模拟按键\(canPost ? "已授权" : "未授权") · 系统输入 \(input) · 自动切换\(inputRouting?.enabled == true ? "开" : "关")"
    }

    public func recheckMicrophone() {
        inputRouting?.refresh()
        refreshAudioAvailability()
        diagnostics.record("重新检测", audioAvailable ? "虚拟麦克风可用" : "虚拟麦克风不可用", failed: !audioAvailable)
        diagnostics.refreshDriverFiles()
    }

    func configureAudio(available: @escaping () -> Bool, open: @escaping () throws -> AudioOutput) {
        self.available = available
        openOutput = open
        refreshAudioAvailability()
    }

    public func refreshAudioAvailability() {
        let value = available()
        guard value != audioAvailable else { return }
        audioAvailable = value
        audioError = nil
        if !value { endAudio("虚拟麦克风已断开，请在 Mac 检查驱动") }
        peer?.send(.layout(advertisedLayout, error: nil))
    }

    private func offerAudio(_ id: UUID, to link: Channel, voice: Bool) {
        guard receiver == nil, session.active == nil, !releaseFailed, !voice || canStartVoice else {
            return link.send(.audioStop(id, reason: "请先结束当前操作"))
        }
        refreshAudioAvailability()
        guard audioAvailable else {
            diagnostics.record("收音", "虚拟麦克风不可用，未开启音频连接", failed: true)
            return link.send(.audioStop(id, reason: "请在 Mac 检查 Mic Phone 虚拟麦克风"))
        }
        let input = AudioReceiver(id: id)
        clearTrial()
        receiver = input
        voiceMode = voice
        diagnostics.record("收音", voice ? "手机请求语音输入" : "手机请求无线麦克风")
        audioError = nil
        audioState = .connecting
        if let ticket = input.ticket { link.send(.audioTicket(id, ticket)) }
    }

    private func bindAudio(_ link: Channel, sessionID: UUID?, id: UUID, ticket: Data) {
        guard connected, sessionID == session.id, !session.expired(at: uptime()),
              let input = receiver, input.id == id, input.ticket == ticket,
              uptime() < input.deadline, let openOutput else { return link.close() }
        input.ticket = nil
        pending[ObjectIdentifier(link)] = nil
        link.session = sessionID
        input.channel = link
        link.onClose = { [weak self, weak input] in
            guard let self, let input, self.receiver === input else { return }
            self.audioTransportLost()
        }
        do {
            let output = try openOutput()
            output.diagnostics = diagnostics
            input.output = output
            diagnostics.record("收音", "音频连接成功，写入端已打开")
            if voiceMode {
                input.voice = VoicePlayback(stream: id, output: output)
                // Ready includes silence between utterances. Keep the same
                // default-input ownership until the foreground session ends.
                input.deadline = .infinity
                audioState = .streaming
            } else {
                output.beginReception(stream: id, press: nil)
                trial = DeviceTrial(mode: .wireless, keyLabel: "", stream: id, press: nil)
                input.deadline = uptime() + 5
            }
            link.receiveAudio(stream: id, voice: voiceMode) { [weak self, weak input] event, dropped in
                guard let self, let input, self.receiver === input else { return }
                if dropped > 0 {
                    self.diagnostics.record("音频积压", "Mac 接收队列已满，跳过 \(dropped * 10) 毫秒音频")
                }
                switch event {
                case .success(let packet): self.receiveAudio(packet, from: input)
                case .failure(.disconnected): self.audioTransportLost()
                case .failure(let error): self.endAudio(error.message)
                }
            }
            link.send(.audioReady(id))
        } catch {
            endAudio(error.localizedDescription)
            refreshAudioAvailability()
        }
    }

    private func receiveAudio(_ packet: AudioFrame.Packet, from input: AudioReceiver) {
        let now = uptime()
        guard checkHeartbeat(at: now) else { return }
        guard now < (input.voice?.deadline ?? input.deadline) else { return audioTimedOut(input) }
        if let voice = input.voice {
            guard voice.receive(packet, highest: session.highest, at: now) != nil else { return }
        } else {
            guard input.output?.accept(packet, at: now) == true else { return }
            input.deadline = now + 2
            if audioState == .connecting {
                audioStarted = Date()
                audioState = .streaming
            }
        }
        if now >= input.nextLevelUpdate {
            audioLevel = input.output?.level ?? 0
            input.nextLevelUpdate = now + 0.06
        }
    }

    func audioTransportLost() {
        endAudio(AudioFrame.Failure.disconnected.message, retryable: true)
    }

    private func audioTimedOut(_ input: AudioReceiver) {
        guard input.channel != nil else { return endAudio("音频连接超时，请重新开始收音", retryable: true) }
        let reason = input.output?.hasReceivedAudio == true ? "连续 2 秒没有可用音频" : "等待首帧超过 5 秒"
        endAudio("收音超时（\(reason)），请检查手机和网络后重新开始", retryable: true)
    }

    private func checkAudio() {
        guard let input = receiver else { return }
        if uptime() >= (input.voice?.deadline ?? input.deadline) {
            audioTimedOut(input)
        } else if input.output?.healthy() == false {
            endAudio("虚拟麦克风已停止，请检查 Mac 音频设备")
            refreshAudioAvailability()
        }
    }

    public func stopAudio() { endAudio() }

    private func endAudio(_ reason: String? = nil, notify: Bool = true, retryable: Bool = false) {
        guard let input = receiver else { return }
        refreshTrial()
        if trial?.mode == .wireless, trial?.stream == input.id {
            trial?.released = true
            trial?.cancelled = reason != nil
        }
        receiver = nil
        if voiceMode {
            if !releaseFailed { releaseNow() }
            input.voice?.cancel()
            input.voice = nil
            voiceMode = false
        } else {
            input.output?.finishReception()
        }
        input.output = nil
        audioStarted = nil
        audioLevel = 0
        audioError = reason
        audioState = .idle
        diagnostics.record(retryable ? "网络" : "收音", reason ?? "已停止收音", failed: reason != nil)
        if notify { peer?.send(.audioStop(input.id, reason: reason, retryable: retryable ? true : nil)) }
        input.channel?.endAudio(notified: notify)
    }
}
#endif
