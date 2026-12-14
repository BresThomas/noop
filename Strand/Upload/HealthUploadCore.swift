import Foundation
import WhoopStore

// The pure half of this fork's health upload: the JSON body and the once-a-day rule. No network,
// Keychain or UI, so StrandTests covers it on macOS. The iOS half is in StrandiOS/Upload.
// The schema is documented in README.md, "Health upload".

struct HealthUploadPayload: Encodable, Equatable {
    struct Session: Encodable, Equatable {
        let start: String
        let end: String
    }

    /// Nil properties are left out of the JSON (synthesized `encodeIfPresent`), never sent as zero.
    struct Day: Encodable, Equatable {
        let date: String
        var totalSleepMin: Double?
        var efficiency: Double?
        var deepMin: Double?
        var remMin: Double?
        var lightMin: Double?
        var restingHr: Int?
        var avgHrv: Double?
        var respRateBpm: Double?
        var spo2Pct: Double?
        var recovery: Double?
        var strain: Double?
        var sleepSessions: [Session]?
    }

    let source: String
    let version: Int
    let sentAt: String
    let timezone: String
    let days: [Day]

    static let dayCount = 7

    static func build(metrics: [DailyMetric], sleeps: [CachedSleepSession],
                      now: Date, timeZone: TimeZone) -> HealthUploadPayload {
        let stamp = ISO8601DateFormatter()
        stamp.formatOptions = [.withInternetDateTime]
        stamp.timeZone = timeZone
        func iso(_ ts: Int) -> String { stamp.string(from: Date(timeIntervalSince1970: TimeInterval(ts))) }

        let calendar = HealthUploadRule.calendar(timeZone)
        let dates: [String] = (0..<dayCount).reversed().compactMap { back in
            calendar.date(byAdding: .day, value: -back, to: now).map { HealthUploadRule.dayKey($0, timeZone) }
        }
        let rows = Dictionary(metrics.map { ($0.day, $0) }, uniquingKeysWith: { _, last in last })
        // A night belongs to the day it ends on, as in the app.
        let nights = Dictionary(grouping: sleeps.filter { $0.endTs > $0.effectiveStartTs }) {
            HealthUploadRule.dayKey(Date(timeIntervalSince1970: TimeInterval($0.endTs)), timeZone)
        }

        let days: [Day] = dates.compactMap { date in
            var day = Day(date: date)
            if let m = rows[date] {
                day.totalSleepMin = positive(m.totalSleepMin)
                // Some import paths store a percentage; the wire value is always a 0-1 fraction.
                day.efficiency = m.efficiency.flatMap {
                    $0.isFinite && $0 > 0 ? rounded($0 > 1.5 ? $0 / 100 : $0, places: 3) : nil
                }
                if day.totalSleepMin != nil {
                    day.deepMin = finite(m.deepMin)
                    day.remMin = finite(m.remMin)
                    day.lightMin = finite(m.lightMin)
                }
                day.restingHr = m.restingHr.flatMap { $0 > 0 ? $0 : nil }
                day.avgHrv = positive(m.avgHrv)
                day.respRateBpm = positive(m.respRateBpm)
                day.spo2Pct = positive(m.spo2Pct)
                day.recovery = finite(m.recovery)
                day.strain = finite(m.strain)
            }
            if let sessions = nights[date] {
                day.sleepSessions = sessions.sorted { $0.effectiveStartTs < $1.effectiveStartTs }
                    .map { Session(start: iso($0.effectiveStartTs), end: iso($0.endTs)) }
            }
            return day == Day(date: date) ? nil : day
        }

        return HealthUploadPayload(source: "noop", version: 1, sentAt: stamp.string(from: now),
                                   timezone: timeZone.identifier, days: days)
    }

    func jsonData() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(self)
    }

    private static func finite(_ value: Double?) -> Double? {
        guard let value, value.isFinite else { return nil }
        return rounded(value, places: 2)
    }

    private static func positive(_ value: Double?) -> Double? {
        finite(value).flatMap { $0 > 0 ? $0 : nil }
    }

    private static func rounded(_ value: Double, places: Int) -> Double {
        let scale = pow(10, Double(places))
        return (value * scale).rounded() / scale
    }
}

/// When an automatic send is allowed: a new finished night exists, and nothing was sent automatically
/// yet today. Every send starts a run on the receiving side, so the rule errs towards waiting.
enum HealthUploadRule {
    /// Shorter sessions are naps and do not start a run.
    static let minimumNightSeconds = 3 * 3600
    /// Strap data must continue this long past the end of a night before the night counts as over.
    /// Without it, a sync in the middle of the night would send a half night.
    static let awakeMarginSeconds = 60 * 60
    /// A night that ended this long ago is over even with no later data (strap taken off or flat).
    static let settledSeconds = 4 * 3600

    static func finishedNight(in sleeps: [CachedSleepSession], latestDataTs: Int?,
                              now: Int) -> CachedSleepSession? {
        sleeps.filter { night in
            guard night.endTs - night.effectiveStartTs >= minimumNightSeconds, night.endTs <= now else { return false }
            if now - night.endTs >= settledSeconds { return true }
            return now - night.endTs >= awakeMarginSeconds
                && (latestDataTs ?? 0) >= night.endTs + awakeMarginSeconds
        }.max { $0.endTs < $1.endTs }
    }

    /// New means it starts after the last delivered night ended, so a re-scored night is not sent twice.
    static func isNew(_ night: CachedSleepSession, lastSentNightEnd: Int?) -> Bool {
        lastSentNightEnd.map { night.effectiveStartTs >= $0 } ?? true
    }

    static func shouldSendAutomatically(night: CachedSleepSession?, lastSentNightEnd: Int?,
                                        lastAutoSendDay: String?, now: Date, timeZone: TimeZone) -> Bool {
        guard let night, isNew(night, lastSentNightEnd: lastSentNightEnd) else { return false }
        return lastAutoSendDay != dayKey(now, timeZone)
    }

    static func calendar(_ timeZone: TimeZone) -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        return calendar
    }

    static func dayKey(_ date: Date, _ timeZone: TimeZone) -> String {
        let c = calendar(timeZone).dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
    }

    /// The destination must be HTTPS with a host; anything else is refused.
    static func destination(_ text: String) -> URL? {
        guard let url = URL(string: text.trimmingCharacters(in: .whitespacesAndNewlines)),
              url.scheme?.lowercased() == "https", url.host?.isEmpty == false else { return nil }
        return url
    }
}
