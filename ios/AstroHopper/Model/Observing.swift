import Foundation
import Observation

/// Atmospheric refraction: near the horizon, objects appear higher than
/// their true position, by about half a degree at the horizon itself.
enum Refraction {
    /// Refraction in degrees for a true altitude in degrees (Sæmundsson's
    /// formula, for average temperature and pressure).
    static func correction(trueAltitude h: Double) -> Double {
        guard h > -2 else { return 0 }
        let hc = max(h, -1)
        return 1.02 / tan((hc + 10.3 / (hc + 5.11)) * deg2rad) / 60
    }

    static func apparentAltitude(_ h: Double) -> Double { h + correction(trueAltitude: h) }

    /// The apparent direction of a true east-north-up direction: raised
    /// toward the zenith, with the azimuth unchanged.
    static func apparent(_ v: Vec3) -> Vec3 {
        let horizontal = (v.x * v.x + v.y * v.y).squareRoot()
        guard horizontal > 1e-9 else { return v }
        let h = asin(max(-1, min(1, v.z))) * rad2deg
        let r = correction(trueAltitude: h)
        guard r > 0 else { return v }
        let a = (h + r) * deg2rad
        let scale = cos(a) / horizontal
        return Vec3(v.x * scale, v.y * scale, sin(a))
    }
}

/// When objects enter and leave a range of altitudes.
enum Visibility {
    /// Apparent altitude in degrees of an object at a time.
    typealias Altitude = (Date) -> Double

    /// The first time within `hours` that `inside` changes from its value
    /// now, found to within about 15 seconds; nil if it doesn't change.
    static func nextChange(from start: Date, hours: Double = 24, step: TimeInterval = 300,
                           inside: (Date) -> Bool) -> Date? {
        let now = inside(start)
        var t0 = start
        let end = start.addingTimeInterval(hours * 3600)
        while t0 < end {
            let t1 = min(t0.addingTimeInterval(step), end)
            if inside(t1) != now {
                var lo = t0, hi = t1
                while hi.timeIntervalSince(lo) > 15 {
                    let mid = lo.addingTimeInterval(hi.timeIntervalSince(lo) / 2)
                    if inside(mid) == now { lo = mid } else { hi = mid }
                }
                return hi
            }
            t0 = t1
        }
        return nil
    }

    /// When the object is highest within the next `hours`, and how high.
    static func highest(from start: Date, hours: Double = 12, altitude: Altitude) -> (date: Date, altitude: Double) {
        var best = (date: start, altitude: altitude(start))
        var t = start
        let end = start.addingTimeInterval(hours * 3600)
        while t < end {
            t = t.addingTimeInterval(300)
            let a = altitude(t)
            if a > best.altitude { best = (t, a) }
        }
        // refine around the best sample
        var lo = best.date.addingTimeInterval(-300), hi = best.date.addingTimeInterval(300)
        for _ in 0..<20 {
            let m1 = lo.addingTimeInterval(hi.timeIntervalSince(lo) / 3)
            let m2 = hi.addingTimeInterval(-hi.timeIntervalSince(lo) / 3)
            if altitude(m1) < altitude(m2) { lo = m1 } else { hi = m2 }
        }
        let peak = lo.addingTimeInterval(hi.timeIntervalSince(lo) / 2)
        let date = min(max(peak, start), end)
        return (date, altitude(date))
    }
}

/// One object the user has observed.
struct LogEntry: Codable, Identifiable, Equatable {
    var id = UUID()
    /// The catalog name, matched against targets and watch list items.
    var name: String
    var date: Date
    var eyepiece: String
    var note: String
}

/// The observing log, kept only on this device.
@MainActor
@Observable
final class ObservingLog {
    private(set) var entries: [LogEntry] = []
    @ObservationIgnored private let url: URL?

    /// `url` nil keeps the log in memory only (for tests).
    init(url: URL? = ObservingLog.defaultURL) {
        self.url = url
        if let url, let data = try? Data(contentsOf: url),
           let saved = try? JSONDecoder().decode([LogEntry].self, from: data) {
            entries = saved
        }
    }

    nonisolated static var defaultURL: URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("observing_log.json")
    }

    /// Newest first.
    var sorted: [LogEntry] { entries.sorted { $0.date > $1.date } }

    func add(_ entry: LogEntry) {
        entries.append(entry)
        save()
    }

    func update(_ entry: LogEntry) {
        guard let i = entries.firstIndex(where: { $0.id == entry.id }) else { return }
        entries[i] = entry
        save()
    }

    func delete(_ ids: Set<UUID>) {
        entries.removeAll { ids.contains($0.id) }
        save()
    }

    /// The most recent observation of an object.
    func latest(_ name: String) -> LogEntry? {
        let key = normalizeName(name)
        return entries.filter { normalizeName($0.name) == key }.max { $0.date < $1.date }
    }

    /// The log as plain text, for sharing.
    var text: String {
        sorted.map { e in
            var line = "\(e.date.formatted(date: .abbreviated, time: .shortened))  \(e.name)"
            if !e.eyepiece.isEmpty { line += "  [\(e.eyepiece)]" }
            if !e.note.isEmpty { line += "\n    \(e.note)" }
            return line
        }.joined(separator: "\n")
    }

    private func save() {
        guard let url else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? JSONEncoder().encode(entries).write(to: url, options: .atomic)
    }
}
