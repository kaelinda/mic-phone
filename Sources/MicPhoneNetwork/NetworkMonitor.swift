import Combine
import Foundation
import Network

/// One sampler for both windows. No external requests until the user enables
/// monitoring or requests a single check. None of this touches the phone link.
@MainActor
public final class NetworkMonitor: ObservableObject {
    @Published public private(set) var history = NetworkHistory()
    @Published public private(set) var enabled: Bool
    @Published public private(set) var allowMetered: Bool
    @Published public private(set) var checking = false
    @Published public private(set) var available = false
    private let preferences: UserDefaults
    private let paths = NWPathMonitor()
    private var current: NWPath?
    private var paused = false
    private var worker: Task<Void, Never>?

    private enum Key {
        static let enabled = "networkHealth.enabled"
        static let metered = "networkHealth.allowMetered"
    }

    public init(preferences: UserDefaults = .standard) {
        self.preferences = preferences
        enabled = preferences.bool(forKey: Key.enabled)
        allowMetered = preferences.bool(forKey: Key.metered)
    }

    public func start() {
        paths.pathUpdateHandler = { [weak self] path in
            Task { @MainActor in
                guard let self, self.current != path else { return }
                self.current = path
                self.schedule(active: self.enabled || self.checking)
            }
        }
        paths.start(queue: DispatchQueue(label: "MicPhone.Network.Path", qos: .utility))
    }

    public func stop() {
        paused = true
        checking = false
        worker?.cancel()
        worker = nil
        paths.cancel()
    }

    public func suspend(_ suspended: Bool) {
        guard suspended != paused else { return }
        paused = suspended
        history.clearMeasurements()
        schedule(active: enabled)
    }

    public func setEnabled(_ value: Bool) {
        guard enabled != value else { return }
        enabled = value
        preferences.set(value, forKey: Key.enabled)
        history.log(value ? "开始持续检测" : "暂停持续检测", at: Date())
        schedule(active: value)
    }

    public func setAllowMetered(_ value: Bool) {
        guard allowMetered != value else { return }
        allowMetered = value
        preferences.set(value, forKey: Key.metered)
        history.clearMeasurements()
        schedule(active: enabled)
    }

    public func checkNow() {
        guard !checking else { return }
        schedule(active: true)
    }

    public func refreshInventory() {
        if !enabled && !checking { schedule(active: false) }
    }

    private func schedule(active: Bool) {
        worker?.cancel()
        checking = false
        guard !paused, let path = current else { return }
        checking = active
        let metered = allowMetered
        worker = Task { [weak self] in
            repeat {
                let next = ContinuousClock.now + .seconds(3)
                let snapshot = await NetworkSampler.read(path)
                guard !Task.isCancelled, self != nil else { return }
                self?.history.update(snapshot, at: Date())
                self?.available = true
                guard active else { return }
                self?.checking = true
                let results = await NetworkSampler.measure(snapshot, path: path, allowMetered: metered)
                guard !Task.isCancelled else { return }
                // Proxy changes don't always trigger a path callback.
                let latest = await NetworkSampler.read(path)
                guard !Task.isCancelled else { return }
                if latest == snapshot {
                    self?.history.record(results, at: Date())
                } else {
                    self?.history.update(latest, at: Date())
                }
                self?.checking = false
                guard self?.enabled == true else { return }
                do { try await Task.sleep(until: next, clock: .continuous) }
                catch { return }
            } while !Task.isCancelled
        }
    }
}

// Nonisolated functions keep SystemConfiguration and probe setup off the main actor.
enum NetworkSampler {
    static func read(_ path: NWPath) async -> NetworkSnapshot {
        NetworkInventory.read(path: path)
    }

    static func measure(_ snapshot: NetworkSnapshot, path: NWPath, allowMetered: Bool) async -> [String: LineSample] {
        let time = Date()
        return await withTaskGroup(of: (String, LineSample).self) { group in
            for line in snapshot.lines where snapshot.canCheck(line, allowMetered: allowMetered) {
                let plan = snapshot.plan(for: line, allowMetered: allowMetered)
                let interface = path.availableInterfaces.first { $0.name == line.device }
                group.addTask {
                    async let gateway = LocalChecks.gateway(line)
                    async let dns: ProbeResult = plan == .localOnly ? .unavailable :
                        LocalChecks.dns(line, system: plan == .system)
                    async let web = external(plan, interface: interface, allowMetered: allowMetered)
                    let result = await web
                    let sample = await LineSample(time: time, gateway: gateway, dns: dns,
                                                  internet: result.internet, https: result.https,
                                                  alternate: result.alternate)
                    return (line.id, sample)
                }
            }
            var result: [String: LineSample] = [:]
            for await (id, sample) in group { result[id] = sample }
            return result
        }
    }

    private static func external(_ plan: CheckPlan, interface: NWInterface?, allowMetered: Bool) async -> ExternalResult {
        switch plan {
        case .system:
            return await ExternalChecks.system(allowMetered: allowMetered)
        case .scoped:
            if let interface { return await ExternalChecks.scoped(interface, allowMetered: allowMetered) }
        default: break
        }
        return ExternalResult(internet: .unavailable, https: .unavailable, alternate: .unavailable)
    }
}
