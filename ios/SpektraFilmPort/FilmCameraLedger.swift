import Foundation

/// Virtual roll metadata only. Build134 remains the sole owner of RAW bytes.
/// Called by the UI and the main-thread capture callback.
struct FilmCameraRoll: Codable, Identifiable {
    let id: UUID
    let opened: Date
    var closed: Date?
    var capacity: Int
    var frames: [String]
    var isFull: Bool { capacity > 0 && frames.count >= capacity }
    var title: String { "胶卷 " + String(id.uuidString.prefix(6)) }
    var counter: String { "\(frames.count) / " + (capacity == 0 ? "∞" : String(capacity)) }
}

struct FilmCameraLedger: Codable {
    private static let key = "FilmCamera.rollLedger.v1"
    static let capacities = [12, 24, 36, 0]
    var rolls: [FilmCameraRoll]
    var current: FilmCameraRoll { rolls[rolls.count - 1] }

    private static func fresh(_ capacity: Int = 36) -> FilmCameraRoll {
        FilmCameraRoll(id: UUID(), opened: Date(), closed: nil, capacity: capacity, frames: [])
    }

    static func load() -> FilmCameraLedger {
        if let data = UserDefaults.standard.data(forKey: key),
           let value = try? JSONDecoder().decode(Self.self, from: data),
           !value.rolls.isEmpty {
            return value
        }
        return FilmCameraLedger(rolls: [fresh()])
    }

    private func persist() throws {
        UserDefaults.standard.set(try JSONEncoder().encode(self), forKey: Self.key)
    }

    mutating func setCapacity(_ capacity: Int) throws {
        guard Self.capacities.contains(capacity), current.frames.isEmpty else { return }
        rolls[rolls.count - 1].capacity = capacity
        try persist()
    }

    mutating func rewind() throws {
        guard !current.frames.isEmpty else { return }
        let capacity = current.capacity
        rolls[rolls.count - 1].closed = Date()
        rolls.append(Self.fresh(capacity))
        try persist()
    }

    mutating func record(_ raw: URL) throws {
        let name = raw.lastPathComponent
        guard raw.pathExtension.lowercased() == "dng",
              name.hasPrefix("SF-RAW-"),
              !rolls.contains(where: { $0.frames.contains(name) }) else { return }
        // Minimal mode has no capacity limit or manual roll controls.
        rolls[rolls.count - 1].capacity = 0
        rolls[rolls.count - 1].frames.append(name)
        try persist()
    }

    /// Update only metadata after the actual managed RAW deletion succeeds.
    mutating func forget(_ raw:URL) throws {
        for i in rolls.indices {
            rolls[i].frames.removeAll { $0 == raw.lastPathComponent }
        }
        rolls.removeAll { $0.closed != nil && $0.frames.isEmpty }
        if rolls.isEmpty {rolls=[Self.fresh(0)]}
        try persist()
    }

    func roll(for raw: URL) -> FilmCameraRoll? {
        rolls.first { $0.frames.contains(raw.lastPathComponent) }
    }

    func frameNumber(for raw: URL) -> Int? {
        guard let index = roll(for: raw)?.frames.firstIndex(of: raw.lastPathComponent) else { return nil }
        return index + 1
    }
}
