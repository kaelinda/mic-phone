import Combine
import Foundation
import Network

public enum FeedbackKind: Equatable { case pressed, released, error }
public struct RemoteFeedback: Equatable {
    public let kind: FeedbackKind
    private let id = UUID()
    init(_ value: FeedbackKind) { kind = value }
}

public struct KnownMac: Identifiable, Equatable {
    public let id: String
    public let name: String
    public let nearby: Bool
    public let current: Bool
}

@MainActor
public final class PhoneRemote: ObservableObject {
    @Published public private(set) var connected = false
    public var paired: Bool { trusted != nil }
    public var macID: String? { trusted?.fingerprint }
    public var macName: String { knownMacs.first?.name ?? "" }
    @Published public private(set) var knownMacs: [KnownMac] = []
    public var canSwitchMac: Bool {
        !isPairing && activeID == nil && pendingID == nil && switchingPresetID == nil &&
            (audioState == .idle || voiceMode)
    }
    @Published public private(set) var status = "未配对"
    @Published public private(set) var message: String?
    @Published public private(set) var macPaused = false
    @Published public private(set) var retryAt: Date?
    @Published public private(set) var restored = false
    @Published public private(set) var localNetworkDenied = false
    public var isConnecting: Bool { channel != nil && !connected }
    public var isPairing: Bool { ticket != nil }
    private var setup: PhoneSetup?

    public func updateSetup(mode: SetupMode, microphone: MicrophonePermission, armed: Bool) {
        setup = PhoneSetup(mode: mode, microphone: mode.needsAudio ? microphone : .unknown, armed: armed)
    }

    public var canReconnect: Bool { paired && ticket == nil && channel == nil }
    // A drop and rejoin can both happen between two SwiftUI render passes.
    public var connectionID: UUID? { connected ? channel?.session : nil }
    @Published public private(set) var canPost = false
    @Published public private(set) var waitingForHeartbeat = false
    @Published public private(set) var buttons: [RemoteButton] = []
    @Published public private(set) var presets: [ShortcutPreset] = []
    @Published public private(set) var selectedPresetID: UUID?
    @Published public private(set) var switchingPresetID: UUID?
    public var canSelectPreset: Bool {
        connected && !waitingForHeartbeat && presets.count > 1 && switchingPresetID == nil &&
        activeID == nil && confirmedID == nil && pendingID == nil &&
        (audioState == .idle || voiceMode)
    }
    @Published public private(set) var activeID: String?
    @Published public private(set) var confirmedID: String?
    @Published public private(set) var pendingID: String?
    @Published public private(set) var feedback: RemoteFeedback?

    @Published public private(set) var audioState: AudioState = .idle
    @Published public private(set) var audioError: String?
    @Published public private(set) var audioAvailable = false
    @Published public private(set) var voiceAvailable = false
    @Published public private(set) var skydiveEnabled = false
    public func canControlSkydive(_ action: SkydiveAction) -> Bool {
        guard skydiveEnabled, foreground, connected, canPost, !waitingForHeartbeat,
              !voiceMode, !recoveringVoice, switchingPresetID == nil,
              activeID == nil, confirmedID == nil, pendingID == nil else { return false }
        return action == .stop || (audioState == .streaming && macReception != .waiting &&
                                   macInput?.isMicPhone == true && macInput?.isChanging == false)
    }
    @Published public private(set) var voiceMode = false
    @Published public private(set) var recoveringVoice = false
    @Published public private(set) var macInput: MacInputStatus?
    @Published public private(set) var macReception: MacReception = .waiting
    @Published public private(set) var macInputUsage: InputUsage?
    public var voiceReady: Bool {
        voiceMode && audioState == .streaming && connected && canPost && hasVoiceKey
    }
    private var hasVoiceKey: Bool {
        buttons.contains { $0.isMain && !$0.codes.isEmpty && $0.trigger != .tap }
    }

    private struct Peer: Codable {
        var name: String
        let fingerprint: String
        let token: Data
        var paused: Bool = false
    }
    private let store: SecretStore
    private let endpoint: (String) -> NWEndpoint
    // The first entry is the only automatic reconnect target. Other Macs require a tap.
    private var peers: [Peer] = []
    private var services: Set<String> = []
    private var trusted: Peer? { peers.first }
    private var ticket: PairingCode?
    private var channel: Channel?
    private var generation = UUID()
    @Published private var foreground = false
    private var inactiveExpiry: Task<Void, Never>?
    private var paused = false
    private var deadline: Task<Void, Never>?
    private var retry: Task<Void, Never>?
    private var browser: NWBrowser?
    private var interrupted = false
    private var attempts = 0
    private var sequence: UInt64 = 0
    private var layoutVersion = UUID()
    private var lastPing: TimeInterval?
    private var macWaitingForHeartbeat = false
    private var streamID: UUID?
    private var lastVoicePress: UInt64?
    private var audioChannel: Channel?
    private var audioSequence: UInt64 = 0
    private var audioOrigin: UInt64 = 0
    private var audioDeadline: Task<Void, Never>?
    private var voiceRetry: Task<Void, Never>?
    private var voiceAttempts = 0
    private var endedStream: UUID?
    private var readySince: TimeInterval?

    public convenience init() {
        self.init(store: .keychain("phone.trusted.mac.v1"), endpoint: {
            .service(name: serviceName($0), type: serviceType, domain: "local.", interface: nil)
        })
    }

    init(store: SecretStore, endpoint: @escaping (String) -> NWEndpoint) {
        self.store = store
        self.endpoint = endpoint
        do {
            if let data = try store.read() {
                let decoder = JSONDecoder()
                if let list = try? decoder.decode([Peer].self, from: data) {
                    peers = list
                } else {
                    // Existing installations stored a single Mac in this Keychain item.
                    peers = [try decoder.decode(Peer.self, from: data)]
                }
                refreshKnownMacs()
                paused = trusted?.paused == true
                if paused { message = "已手动断开，点击重新连接即可恢复" }
                status = "未连接"
            }
        } catch { message = error.localizedDescription }
    }

    private func refreshKnownMacs() {
        let byName = Dictionary(grouping: peers, by: \.name)
        knownMacs = peers.map { device in
            let duplicate = (byName[device.name]?.count ?? 0) > 1
            let name = duplicate ? "\(device.name) · \(device.fingerprint.prefix(6))" : device.name
            return KnownMac(id: device.fingerprint, name: name,
                            nearby: services.contains(serviceName(device.fingerprint)), current: device.fingerprint == macID)
        }
    }

    private func save(_ list: [Peer]) throws {
        if list.isEmpty { try store.clear() }
        else { try store.write(JSONEncoder().encode(list)) }
        peers = list
        refreshKnownMacs()
    }

    private func saveTarget(_ device: Peer) throws {
        try save([device] + peers.filter { $0.fingerprint != device.fingerprint })
    }

    public func activate() {
        inactiveExpiry?.cancel()
        inactiveExpiry = nil
        foreground = true
        watchForMac()
        if !macPaused && !paused && channel == nil { connect() }
    }

    /// A temporary interruption can keep the control link, never a held key.
    public func resignActive() {
        guard foreground else { return }
        foreground = false
        stopWatching()
        cancel()
        if audioState == .streaming && !voiceMode { return }
        guard channel != nil else { return close() }
        let due = ContinuousClock.now + .seconds(ControlSession.timeout)
        inactiveExpiry = Task { [weak self] in
            do { try await Task.sleep(until: due, clock: .continuous) }
            catch { return }
            guard !Task.isCancelled, let self, !self.foreground else { return }
            self.close(sending: .goodbye(forget: false, reason: .inactive))
        }
        stopAudio()
    }

    public func deactivate() {
        foreground = false
        stopWatching()
        if audioState == .streaming && !voiceMode { return }
        close(sending: .goodbye(forget: false, reason: .background))
    }

    public func pair(_ qr: String) throws {
        let code = try PairingCode.parse(qr)
        stopWatching()
        resetReconnect()
        close(sending: .goodbye(forget: false, reason: .pairing))
        ticket = code
        paused = false
        message = nil
        connect()
    }

    public func connectMac(_ id: String) {
        guard foreground, canSwitchMac, let device = peers.first(where: { $0.fingerprint == id }),
              services.contains(serviceName(id)) else { return }
        if id == macID { return reconnect() }
        var target = device
        target.paused = false
        do { try saveTarget(target) }
        catch { message = error.localizedDescription; return }
        resetReconnect()
        close(sending: .goodbye(forget: false, reason: .manual))
        buttons = []
        paused = false
        connect()
    }

    public func reconnect() {
        guard canReconnect else { return }
        resetReconnect()
        close(sending: .goodbye(forget: false))
        message = nil
        rememberPause(false)
        connect()
    }

    public func disconnect() {
        resetReconnect()
        ticket = nil
        close(sending: .goodbye(forget: false, reason: .manual))
        message = "已手动断开，点击重新连接即可恢复"
        rememberPause(true)
        watchForMac()
    }

    private func rememberPause(_ value: Bool) {
        paused = value
        guard var device = trusted, device.paused != value else { return }
        device.paused = value
        do { try saveTarget(device) }
        catch { message = error.localizedDescription }
    }

    public func forget() {
        if let macID { forgetMac(macID) }
    }

    public func forgetMac(_ id: String) {
        guard !isPairing, peers.contains(where: { $0.fingerprint == id }) else { return }
        let current = id == macID
        do { try removePeer(id) }
        catch { message = error.localizedDescription; return }
        guard current else { return }
        resetReconnect()
        paused = true
        close(sending: .goodbye(forget: true))
        buttons = []
        message = nil
        watchForMac()
    }

    private func removePeer(_ id: String) throws {
        var remaining = peers.filter { $0.fingerprint != id }
        // Removing a Mac must never silently transfer control to another one.
        if id == macID, !remaining.isEmpty { remaining[0].paused = true }
        try save(remaining)
        if remaining.isEmpty { stopWatching() }
    }

    private func connect() {
        guard foreground, !paused, channel == nil,
              let pin = ticket?.fingerprint ?? trusted?.fingerprint,
              let secret = ticket?.ticket ?? trusted?.token else { return }
        retry?.cancel()
        retryAt = nil
        let pairing = ticket != nil
        localNetworkDenied = false
        status = "正在查找 Mac"
        message = nil
        let id = UUID()
        generation = id
        let parameters = LinkSecurity.clientParameters(fingerprint: pin) { [weak self] in
            guard let self, self.generation == id else { return }
            self.halt("Mac 身份已变化，请在电脑上重新扫码配对")
        }
        restrictToLAN(parameters)
        let link = Channel(NWConnection(to: endpoint(pin), using: parameters))
        channel = link
        link.onLocalNetworkDenied = { [weak self, weak link] in
            guard let self, let link, self.channel === link else { return }
            self.reportNetworkDenial()
        }
        link.onReady = { [weak self, weak link] in
            guard let self, let link, self.channel === link else { return }
            self.localNetworkDenied = false
            self.message = nil
            self.status = pairing ? "正在验证配对" : "正在验证 Mac"
            link.send(.hello(secret: secret, pairing: pairing, name: "iPhone"))
        }
        link.onPacket = { [weak self, weak link] data in
            guard let self, let link, self.channel === link else { return }
            self.receive(data, from: link)
        }
        link.onClose = { [weak self, weak link] in
            guard let self, let link, self.channel === link else { return }
            self.lost()
        }
        resetDeadline(seconds: 8)
        link.start()
    }

    private func close(sending last: Message? = nil, audioReason: String? = nil) {
        inactiveExpiry?.cancel()
        inactiveExpiry = nil
        generation = UUID()
        retry?.cancel()
        retryAt = nil
        restored = false
        deadline?.cancel()
        let old = channel
        channel = nil
        cancelRecovery()
        endAudio(audioReason, notify: false)
        macInput = nil
        audioAvailable = false
        voiceAvailable = false
        skydiveEnabled = false
        old?.close(sending: last)
        activeID = nil
        confirmedID = nil
        pendingID = nil
        presets = []
        selectedPresetID = nil
        switchingPresetID = nil
        connected = false
        canPost = false
        lastPing = nil
        macWaitingForHeartbeat = false
        waitingForHeartbeat = false
        status = macPaused ? "Mac 已暂停" : (paired ? "未连接" : "未配对")
    }

    private func halt(_ reason: String) {
        resetReconnect()
        paused = true
        ticket = nil
        close()
        message = reason
        feedback = RemoteFeedback(.error)
        watchForMac()
    }

    private func reportNetworkDenial() {
        localNetworkDenied = true
        status = "本地网络受限"
        message = "请在 iPhone 设置中允许 Mic Phone 访问本地网络，然后返回。"
    }

    private func lost(heartbeatTimeout: Bool = false) {
        if connected {
            interrupted = true
            feedback = RemoteFeedback(.error)
        }
        close(sending: heartbeatTimeout ? .goodbye(forget: false, reason: .heartbeat) : nil,
              audioReason: "连接中断，收音已停止")
        guard foreground, !paused else { return }
        // Keep a pending QR ticket for the trip to Settings. A fresh foreground
        // attempt will validate its lifetime and the pinned Mac identity.
        if localNetworkDenied { return reportNetworkDenial() }
        if macPaused { return waitForResume() }
        if ticket != nil && attempts >= 2 {
            halt("未能完成配对，请确认两端在同一局域网并重新扫码")
            return
        }
        status = "等待重连"
        message = ticket != nil ? "正在重试配对，请保持 Mac 配对页面打开。" :
            "请确认 Mac 已唤醒并打开 Mic Phone，两端接入同一局域网。"
        watchForMac()
        let wait = min(10, 1 << min(attempts, 4))
        attempts += 1
        retryAt = Date().addingTimeInterval(TimeInterval(wait))
        retry = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(wait)) } catch { return }
            guard !Task.isCancelled else { return }
            self?.connect()
        }
    }

    private func resetReconnect() {
        localNetworkDenied = false
        macPaused = false
        interrupted = false
        attempts = 0
    }

    private func waitForResume() {
        macPaused = true
        status = "Mac 已暂停"
        message = "请在 Mac 点「恢复连接」。发现这台 Mac 后会自动重连。"
        stopWatching()
        watchForMac()
    }

    // Keep discovery alive across network changes, including during retries and
    // manual pauses. Only connect() can verify the pinned certificate and token.
    private func watchForMac() {
        guard foreground, browser == nil, ticket == nil, let trusted,
              case .service = endpoint(trusted.fingerprint) else { return }
        let parameters = NWParameters()
        restrictToLAN(parameters)
        let search = NWBrowser(for: .bonjour(type: serviceType, domain: "local."), using: parameters)
        browser = search
        search.stateUpdateHandler = { [weak self, weak search] state in
            MainActor.assumeIsolated {
                guard let self, let search, self.browser === search else { return }
                switch state {
                case .waiting(let error):
                    self.updateServices([])
                    if error.localNetworkDenied && !self.connected { self.reportNetworkDenial() }
                case .ready where self.localNetworkDenied:
                    self.localNetworkDenied = false
                    self.message = nil
                    self.status = self.macPaused ? "Mac 已暂停" : "未连接"
                    if !self.paused && !self.macPaused { self.connect() }
                case .failed(let error):
                    self.stopWatching()
                    if error.localNetworkDenied {
                        if !self.connected { self.reportNetworkDenial() }
                    } else {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
                            self?.watchForMac()
                        }
                    }
                default: break
                }
            }
        }
        search.browseResultsChangedHandler = { [weak self, weak search] results, changes in
            MainActor.assumeIsolated {
                guard let self, let search, self.browser === search else { return }
                self.updateServices(Set(results.compactMap { result in
                    guard case let .service(name, _, _, _) = result.endpoint else { return nil }
                    return name
                }))
                for change in changes {
                    guard case let .added(result) = change,
                          case let .service(name, _, _, _) = result.endpoint else { continue }
                    if self.macPaused {
                        // The service may linger briefly in the Bonjour cache after pause.
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self, weak search] in
                            guard let self, let search, self.browser === search,
                                  search.browseResults.contains(result) else { return }
                            self.serviceAppeared(name)
                        }
                    } else {
                        self.serviceAppeared(name)
                    }
                }
            }
        }
        search.start(queue: .main)
    }

    func updateServices(_ names: Set<String>) {
        guard foreground, ticket == nil else { return }
        let known = names.intersection(peers.map { serviceName($0.fingerprint) })
        if services != known {
            services = known
            refreshKnownMacs()
        }
    }

    func serviceAppeared(_ name: String) {
        guard foreground, !paused, macPaused || retryAt != nil, ticket == nil,
              let trusted, name == serviceName(trusted.fingerprint) else { return }
        // The service can remain advertised even if its first handshake fails.
        // Resume the normal backoff instead of waiting for a second announcement.
        if macPaused {
            macPaused = false
            interrupted = true
        }
        connect()
    }

    private func stopWatching() {
        browser?.cancel()
        browser = nil
        if !services.isEmpty {
            services = []
            refreshKnownMacs()
        }
    }

    private func resetDeadline(seconds: Int) {
        deadline?.cancel()
        let start = ContinuousClock.now
        let monitoring = lastPing != nil
        deadline = Task { [weak self] in
            do {
                if monitoring {
                    try await Task.sleep(until: start + .seconds(ControlSession.keyTimeout), clock: .continuous)
                    guard !Task.isCancelled else { return }
                    self?.pauseKeys()
                }
                try await Task.sleep(until: start + .seconds(seconds), clock: .continuous)
            } catch { return }
            guard !Task.isCancelled else { return }
            self?.lost(heartbeatTimeout: monitoring)
        }
    }

    private func pauseKeys() {
        guard !waitingForHeartbeat else { return }
        waitingForHeartbeat = true
        cancel()
    }

    private func checkHeartbeat() {
        guard let lastPing else { return }
        let age = uptime() - lastPing
        if age >= Double(ControlSession.timeout) { return lost(heartbeatTimeout: true) }
        if age >= Double(ControlSession.keyTimeout) { pauseKeys() }
    }

    private func resumeKeysIfReady() {
        guard waitingForHeartbeat, !macWaitingForHeartbeat, let lastPing,
              uptime() - lastPing < Double(ControlSession.keyTimeout) else { return }
        waitingForHeartbeat = false
        restored = true
    }

    private func receive(_ packet: Packet, from link: Channel) {
        checkHeartbeat()
        guard channel === link else { return }
        switch packet.message {
        case .failed(.auth):
            if ticket == nil, let macID {
                let revoked = macName
                do { try removePeer(macID) }
                catch { return halt(error.localizedDescription) }
                buttons = []
                return halt("「\(revoked)」已撤销配对，连接这台 Mac 需要重新扫码")
            }
            halt("配对码已失效，请在 Mac 生成新二维码")
        case .failed(.disconnected):
            halt("Mac 已断开连接，点击重新连接即可恢复")
            rememberPause(true)
        case .failed(.paused) where link.session != nil:
            close()
            waitForResume()
        case .failed(.busy): lost()
        case .failed(.protocolMismatch): halt("请更新两端的 Mic Phone")
        case let .welcome(name, token, layout, permission) where link.session == nil:
            guard let id = packet.session else { return lost() }
            // A rollback must already carry the new session ID if local storage fails.
            link.session = id
            if let code = ticket {
                guard let token, token.count == 32 else { return lost() }
                let device = Peer(name: name, fingerprint: code.fingerprint, token: token)
                do { try saveTarget(device) }
                catch {
                    close(sending: .goodbye(forget: true))
                    halt(error.localizedDescription)
                    return
                }
                ticket = nil
            } else if var device = trusted, device.name != name {
                device.name = name
                do { try saveTarget(device) }
                catch { return halt(error.localizedDescription) }
            }
            sequence = 0
            apply(layout)
            canPost = permission
            status = "正在确认连接"
            resetDeadline(seconds: ControlSession.timeout)
        case let .ping(serial, input, receipt) where link.session != nil:
            lastPing = uptime()
            resetDeadline(seconds: ControlSession.timeout)
            link.send(.pong(serial, held: activeID == nil ? nil : sequence, setup: setup))
            resumeKeysIfReady()
            if macInput != input { macInput = input }
            // The two sockets run independently. Ignore feedback for an old
            // stream or phrase, including after a rapid lift and re-press.
            if let receipt, receipt.stream == streamID, receipt.press == lastVoicePress {
                if macReception != receipt.reception { macReception = receipt.reception }
                if macInputUsage != receipt.usage { macInputUsage = receipt.usage }
            }
        case .permission(let value) where link.session != nil:
            if !connected && lastPing != nil {
                restored = interrupted || macPaused
                resetReconnect()
                connected = true
                watchForMac()
                status = "已连接"
                message = nil
            }
            canPost = value
            if !value {
                cancel()
                cancelRecovery()
            }
        case let .layout(layout, error) where link.session != nil:
            apply(layout)
            message = error
        case let .audioTicket(id, ticket) where connected:
            if streamID == id {
                // Earlier stop messages on this ordered channel have now arrived.
                endedStream = nil
                bindAudio(id, ticket: ticket)
            }
        case let .audioStop(id, reason, retryable, _) where connected:
            if streamID == id {
                endAudio(reason, notify: false, retryable: retryable == true)
            } else if endedStream == id && retryable != true {
                // A deliberate Mac stop can race an EOF on the audio socket.
                cancelRecovery()
                endAudio(reason)
                audioError = reason
            }
        case let .ack(number, kind, reason) where connected:
            // A quick lift may have queued an end behind a rejected begin.
            // Consume only the first terminal acknowledgement for this operation.
            guard number == sequence, activeID != nil || pendingID != nil else { return }
            switch kind {
            case .pressed:
                if let activeID, confirmedID == nil {
                    confirmedID = activeID
                    feedback = RemoteFeedback(.pressed)
                }
            case .released, .rejected:
                activeID = nil
                confirmedID = nil
                pendingID = nil
                message = reason
                feedback = RemoteFeedback(kind == .rejected ? .error : .released)
                scheduleVoiceRetry()
            }
        default: lost()
        }
    }

    private func apply(_ layout: Layout) {
        if voiceMode && activeID == nil &&
            (selectedPresetID != layout.selectedPresetID ||
             buttons.first(where: \.isMain)?.codes != layout.buttons.first(where: \.isMain)?.codes) {
            // Late heartbeats from the last phrase must not label the new shortcut.
            resetReceipt()
        }
        layoutVersion = layout.version
        macWaitingForHeartbeat = layout.waitingForHeartbeat == true
        if macWaitingForHeartbeat { pauseKeys() }
        else { resumeKeysIfReady() }
        audioAvailable = layout.audioAvailable == true
        voiceAvailable = layout.voiceAvailable == true
        skydiveEnabled = layout.skydiveEnabled == true
        buttons = layout.buttons
        if !audioAvailable || !voiceAvailable || !hasVoiceKey { cancelRecovery() }
        presets = layout.presets ?? []
        selectedPresetID = layout.selectedPresetID
        if let reply = layout.selectionReply, reply == switchingPresetID {
            switchingPresetID = nil
        }
    }

    public func selectPreset(_ id: UUID) {
        checkHeartbeat()
        guard foreground, canSelectPreset, id != selectedPresetID, presets.contains(where: { $0.id == id }),
              let channel else { return }
        message = nil
        switchingPresetID = id
        channel.send(.selectPreset(id: id, version: layoutVersion))
    }

    public func edit(_ edit: AuxiliaryEdit) {
        guard foreground, connected, !waitingForHeartbeat, switchingPresetID == nil else { return }
        channel?.send(.edit(edit, version: layoutVersion))
    }

    public func begin(_ id: String) { perform(.begin, id) }
    public func tap(_ id: String) { perform(.tap, id) }

    public func controlSkydive(_ action: SkydiveAction) {
        checkHeartbeat()
        guard canControlSkydive(action), let channel else { return }
        message = nil
        feedback = nil
        sequence += 1
        pendingID = action.id
        channel.send(.skydive(action, stream: streamID, press: sequence, version: layoutVersion))
    }

    private func perform(_ kind: Action, _ id: String) {
        checkHeartbeat()
        guard foreground, !waitingForHeartbeat, !recoveringVoice, switchingPresetID == nil, audioState == .idle || voiceReady,
              canPost, connected, let channel,
              activeID == nil, confirmedID == nil,
              let button = buttons.first(where: { $0.id == id }), !button.codes.isEmpty,
              (button.trigger == .tap) == (kind == .tap) else { return }
        message = nil
        restored = false
        sequence += 1
        pendingID = kind == .tap ? id : nil
        if kind == .begin { activeID = id }
        if voiceMode, button.isMain, let streamID {
            // Auxiliary keys share the control sequence but never start a phrase.
            resetReceipt(press: sequence)
            audioSequence = 0
            channel.send(.voiceBegin(streamID, press: sequence, version: layoutVersion))
        } else {
            channel.send(.action(kind, id: id, press: sequence, version: layoutVersion))
        }
    }

    public func end(_ id: String) {
        if voiceMode && id == "main" { endVoice()?(nil) }
        else { finish(id, cancelled: false) }
    }

    /// Release immediately. The converter can still hand off samples captured
    /// before lift, then nil. Never let its callback write into a later press.
    public func endVoice() -> ((Data?) -> Void)? {
        guard voiceMode, activeID == "main", let streamID else { return nil }
        let press = sequence
        let deadline = uptime() + 0.06
        finish("main", cancelled: false)
        var done = false
        return { [weak self] samples in
            guard let self, !done, self.streamID == streamID, self.sequence == press,
                  uptime() < deadline else { return }
            if let samples {
                self.sendFrame(samples)
            } else {
                done = true
                self.audioChannel?.sendAudio(AudioFrame.endMarker(press: press))
            }
        }
    }

    /// End just this press. The next gesture can reuse the silent voice stream.
    public func cancelVoice(issue: CaptureIssue) {
        guard voiceMode else { return }
        finish("main", cancelled: true, issue: issue)
    }

    private func finish(_ id: String, cancelled: Bool, issue: CaptureIssue? = nil) {
        guard activeID == id else { return }
        // Queue key-up before publishing state, stopping capture or draining PCM.
        if voiceMode && id == "main" {
            channel?.send(.voiceEnd(press: sequence, cancelled: cancelled, issue: issue))
        } else {
            channel?.send(.action(.end, id: id, press: sequence, version: layoutVersion))
        }
        activeID = nil
        confirmedID = nil
        pendingID = id
    }

    public func cancel() {
        if let activeID { finish(activeID, cancelled: true) }
    }
}

extension PhoneRemote {
    public func startAudio() { cancelRecovery(); openAudio(voice: false) }
    public func startVoice() { cancelRecovery(); openAudio(voice: true) }

    private func cancelRecovery() {
        voiceRetry?.cancel()
        voiceRetry = nil
        endedStream = nil
        voiceAttempts = 0
        if recoveringVoice { recoveringVoice = false }
    }

    private var canRecoverVoice: Bool {
        foreground && connected && canPost && audioAvailable && voiceAvailable && hasVoiceKey
    }

    // Never repeat the old press. Wait for key-up acknowledgement on the
    // existing control channel before requesting a fresh, silent voice stream.
    private func scheduleVoiceRetry() {
        guard recoveringVoice, voiceRetry == nil, audioState == .idle, pendingID == nil else { return }
        guard canRecoverVoice, activeID == nil, confirmedID == nil, voiceAttempts < 3 else {
            return cancelRecovery()
        }
        let delay = 500 << voiceAttempts
        voiceAttempts += 1
        voiceRetry = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(delay)) } catch { return }
            guard !Task.isCancelled, let self else { return }
            self.voiceRetry = nil
            guard self.recoveringVoice, self.canRecoverVoice, self.audioState == .idle,
                  self.activeID == nil, self.pendingID == nil, self.confirmedID == nil else {
                return self.cancelRecovery()
            }
            self.openAudio(voice: true)
        }
    }

    private func openAudio(voice: Bool) {
        guard audioState == .idle, foreground, connected, let channel else { return }
        if voice && (!voiceAvailable || !canPost || !hasVoiceKey) {
            audioError = "请检查 Mac 版本、辅助功能权限和主按钮快捷键"
            return
        }
        guard audioAvailable else {
            audioError = "请在 Mac 检查 Mic Phone 虚拟麦克风"
            return
        }
        guard activeID == nil, pendingID == nil else {
            audioError = "请先松开按键"
            return
        }
        let id = UUID()
        streamID = id
        audioError = nil
        voiceMode = voice
        audioState = .connecting
        audioDeadline = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(8)) } catch { return }
            guard !Task.isCancelled, let self, self.streamID == id else { return }
            self.endAudio("音频连接超时，请重新开始收音", retryable: true)
        }
        channel.send(voice ? .voiceOpen(id) : .audioOpen(id))
    }

    private func bindAudio(_ id: UUID, ticket: Data) {
        guard audioChannel == nil, ticket.count == 32, let session = channel?.session,
              let pin = trusted?.fingerprint else { return endAudio("音频连接未通过验证") }
        let parameters = LinkSecurity.clientParameters(fingerprint: pin) { [weak self] in
            guard let self, self.streamID == id else { return }
            self.endAudio("Mac 身份验证失败，请检查配对")
        }
        restrictToLAN(parameters)
        let link = Channel(NWConnection(to: endpoint(pin), using: parameters))
        audioChannel = link
        link.session = session
        link.onReady = { [weak link] in link?.send(.audioBind(id, ticket)) }
        link.onPacket = { [weak self, weak link] packet in
            guard let self, let link, self.audioChannel === link else { return }
            guard case let .audioReady(accepted) = packet.message, accepted == id, self.audioState == .connecting,
                  self.foreground else { return self.endAudio("音频连接异常") }
            self.audioDeadline?.cancel()
            self.audioSequence = 0
            self.readySince = uptime()
            if self.recoveringVoice {
                self.restored = true
                self.recoveringVoice = false
            }
            self.audioState = .streaming
        }
        link.onClose = { [weak self, weak link] in
            guard let self, let link, self.audioChannel === link else { return }
            self.endAudio("音频连接已断开，请重新开始收音", retryable: true)
        }
        link.start()
    }

    public func sendAudio(_ samples: Data) {
        guard !voiceMode || activeID == "main" else { return }
        sendFrame(samples)
    }

    private func sendFrame(_ samples: Data) {
        guard audioState == .streaming, let streamID, let audioChannel else { return }
        guard samples.count == AudioFrame.sampleBytes else { return endAudio("麦克风采样格式异常", issue: .format) }
        let now = DispatchTime.now().uptimeNanoseconds
        if audioSequence == 0 { audioOrigin = now }
        let frame = AudioFrame.encode(stream: streamID, sequence: audioSequence + 1,
                                      elapsed: (now - audioOrigin) / 1_000, samples: samples,
                                      press: voiceMode ? sequence : nil)
        if audioChannel.sendAudio(frame) { audioSequence += 1 }
    }

    public func stopAudio() {
        cancelRecovery()
        endAudio()
    }

    public func stopAudio(issue: CaptureIssue) {
        cancelRecovery()
        endAudio(issue: issue)
    }

    private func resetReceipt(press: UInt64? = nil) {
        lastVoicePress = press
        macReception = .waiting
        macInputUsage = nil
    }

    private func endAudio(_ reason: String? = nil, notify: Bool = true, retryable: Bool = false,
                          issue: CaptureIssue? = nil) {
        guard let id = streamID else { return }
        if voiceMode { cancel() }
        // A flapping link may briefly reach audioReady on every attempt.
        // Only a stable connection earns a fresh retry budget.
        if let readySince, uptime() - readySince >= 10 { voiceAttempts = 0 }
        readySince = nil
        if retryable && voiceMode && canRecoverVoice && voiceAttempts < 3 {
            endedStream = id
            recoveringVoice = true
        } else {
            cancelRecovery()
        }
        streamID = nil
        resetReceipt()
        audioDeadline?.cancel()
        let old = audioChannel
        audioChannel = nil
        audioError = reason
        audioState = .idle
        voiceMode = false
        if notify { channel?.send(.audioStop(id, reason: nil, retryable: retryable ? true : nil, issue: issue)) }
        old?.endAudio(notified: notify)
        scheduleVoiceRetry()
        if !foreground && inactiveExpiry == nil && channel != nil {
            close(sending: .goodbye(forget: false, reason: .background))
        }
    }
}
