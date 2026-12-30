import Foundation

public struct ShortcutPreset: Identifiable, Codable, Equatable, Sendable {
    public static let limit = 12
    public let id: UUID
    public var title: String
    public var keyLabel: String
    public var codes: [UInt16]

    public init(id: UUID = UUID(), title: String, keyLabel: String, codes: [UInt16]) {
        self.id = id
        self.title = title
        self.keyLabel = keyLabel
        self.codes = codes
    }
}

#if os(macOS)
// The Mac owns the bindings and remembers the choice for its one paired phone.
struct PresetLibrary: Codable, Equatable {
    private static let key = "shortcutPresets.v1"
    private(set) var items: [ShortcutPreset] = []
    private(set) var defaultID: UUID?
    var selectedID: UUID?

    init(buttons: [RemoteButton], defaults: UserDefaults?) {
        if let data = defaults?.data(forKey: Self.key),
           let saved = try? JSONDecoder().decode(Self.self, from: data) {
            self = saved
        } else if let main = buttons.first(where: \.isMain), !main.codes.isEmpty {
            // Migrate the existing main key once. Its UUID must survive app restarts.
            _ = save(ShortcutPreset(title: main.title, keyLabel: main.keyLabel, codes: main.codes))
            persist(to: defaults)
        }
    }

    func persist(to defaults: UserDefaults?) {
        guard let defaults, let data = try? JSONEncoder().encode(self) else { return }
        defaults.set(data, forKey: Self.key)
    }

    func applying(to buttons: [RemoteButton]) -> [RemoteButton] {
        guard let index = buttons.firstIndex(where: \.isMain) else { return buttons }
        let selected = items.first { $0.id == selectedID }
        var result = buttons
        result[index].keyLabel = selected?.keyLabel ?? "未设置"
        result[index].codes = selected?.codes ?? []
        return result
    }

    mutating func save(_ item: ShortcutPreset) -> Bool {
        guard let title = RemoteButton.cleanTitle(item.title), !item.codes.isEmpty,
              Set(item.codes).count == item.codes.count,
              !items.contains(where: { $0.id != item.id && $0.title.caseInsensitiveCompare(title) == .orderedSame })
        else { return false }
        var value = item
        value.title = title
        if let index = items.firstIndex(where: { $0.id == item.id }) {
            items[index] = value
        } else {
            guard items.count < ShortcutPreset.limit else { return false }
            items.append(value)
            if items.count == 1 {
                defaultID = item.id
                selectedID = item.id
            }
        }
        return true
    }

    mutating func remove(_ id: UUID) -> Bool {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return false }
        items.remove(at: index)
        if defaultID == id { defaultID = items.first?.id }
        if selectedID == id { selectedID = defaultID }
        return true
    }

    mutating func move(_ id: UUID, by offset: Int) -> Bool {
        guard offset == 1 || offset == -1, let index = items.firstIndex(where: { $0.id == id }),
              items.indices.contains(index + offset) else { return false }
        items.swapAt(index, index + offset)
        return true
    }

    mutating func makeDefault(_ id: UUID) -> Bool {
        guard items.contains(where: { $0.id == id }) else { return false }
        defaultID = id
        return true
    }
}
#endif
