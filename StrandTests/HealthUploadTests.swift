import XCTest
import WhoopStore
@testable import Strand

final class HealthUploadTests: XCTestCase {
    private let paris = TimeZone(identifier: "Europe/Paris")!

    private func date(_ iso: String) -> Date { ISO8601DateFormatter().date(from: iso)! }
    private func ts(_ iso: String) -> Int { Int(date(iso).timeIntervalSince1970) }

    private func night(_ start: String, _ end: String) -> CachedSleepSession {
        CachedSleepSession(startTs: ts(start), endTs: ts(end), efficiency: nil, restingHr: nil,
                           avgHrv: nil, stagesJSON: nil)
    }

    private func metric(_ day: String, totalSleepMin: Double? = nil, efficiency: Double? = nil,
                        deepMin: Double? = nil, restingHr: Int? = nil, avgHrv: Double? = nil,
                        recovery: Double? = nil) -> DailyMetric {
        DailyMetric(day: day, totalSleepMin: totalSleepMin, efficiency: efficiency, deepMin: deepMin,
                    remMin: nil, lightMin: nil, disturbances: nil, restingHr: restingHr, avgHrv: avgHrv,
                    recovery: recovery, strain: nil, exerciseCount: nil)
    }

    private func build(_ metrics: [DailyMetric], _ sleeps: [CachedSleepSession]) -> HealthUploadPayload {
        HealthUploadPayload.build(metrics: metrics, sleeps: sleeps,
                                  now: date("2026-03-10T08:00:00+01:00"), timeZone: paris)
    }

    // MARK: Payload

    func testEnvelopeAndSessionsCarryTheLocalOffset() {
        let payload = build([], [night("2026-03-09T23:00:00+01:00", "2026-03-10T07:00:00+01:00")])
        XCTAssertEqual(payload.source, "noop")
        XCTAssertEqual(payload.version, 1)
        XCTAssertEqual(payload.sentAt, "2026-03-10T08:00:00+01:00")
        XCTAssertEqual(payload.timezone, "Europe/Paris")
        XCTAssertEqual(payload.days.map(\.date), ["2026-03-10"], "the night belongs to the day it ends")
        XCTAssertEqual(payload.days[0].sleepSessions,
                       [.init(start: "2026-03-09T23:00:00+01:00", end: "2026-03-10T07:00:00+01:00")])
    }

    func testOnlyTheLastSevenDaysOldestFirst() {
        let rows = (1...12).map { metric(String(format: "2026-03-%02d", $0), restingHr: 50) }
        XCTAssertEqual(build(rows.shuffled(), []).days.map(\.date),
                       (4...10).map { String(format: "2026-03-%02d", $0) })
    }

    func testMissingValuesAreOmittedNotZero() throws {
        let data = try build([metric("2026-03-10", totalSleepMin: 0, deepMin: 0, restingHr: 0,
                                     avgHrv: 61.234, recovery: .nan),
                              metric("2026-03-09")], []).jsonData()
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let days = try XCTUnwrap(object["days"] as? [[String: Any]])
        XCTAssertEqual(days.count, 1, "a day with nothing to say is left out")
        XCTAssertEqual(Set(days[0].keys), ["date", "avgHrv"])
        XCTAssertEqual(days[0]["avgHrv"] as? Double, 61.23)
    }

    func testEfficiencyIsAlwaysAFraction() {
        let days = build([metric("2026-03-09", efficiency: 91.2), metric("2026-03-10", efficiency: 0.912)], []).days
        XCTAssertEqual(days.map(\.efficiency), [0.912, 0.912])
    }

    func testBodyStaysSmall() throws {
        let rows = (4...10).map {
            metric(String(format: "2026-03-%02d", $0), totalSleepMin: 431.55, efficiency: 0.9123,
                   deepMin: 80.5, restingHr: 52, avgHrv: 68.44, recovery: 71.5)
        }
        let naps = (0..<40).map { _ in night("2026-03-10T02:00:00+01:00", "2026-03-10T06:00:00+01:00") }
        XCTAssertLessThan(try build(rows, naps).jsonData().count, 20_000)
    }

    // MARK: Once-a-day rule

    private var lastNight: CachedSleepSession {
        night("2026-03-09T23:00:00+01:00", "2026-03-10T07:00:00+01:00")
    }

    private func finished(at now: String, dataUntil: String?) -> CachedSleepSession? {
        HealthUploadRule.finishedNight(in: [lastNight], latestDataTs: dataUntil.map(ts), now: ts(now))
    }

    func testANightInProgressIsNotFinished() {
        // Mid-night sync: the session ends where the data ends.
        XCTAssertNil(finished(at: "2026-03-10T07:02:00+01:00", dataUntil: "2026-03-10T07:01:00+01:00"))
        // Old data read long enough after the end, but nothing shows the wearer got up.
        XCTAssertNil(finished(at: "2026-03-10T09:00:00+01:00", dataUntil: "2026-03-10T07:00:00+01:00"))
    }

    func testANightIsFinishedOnceDataContinuesPastIt() {
        XCTAssertEqual(finished(at: "2026-03-10T08:05:00+01:00", dataUntil: "2026-03-10T08:04:00+01:00"), lastNight)
    }

    func testANightIsFinishedAfterFourHoursWithoutLaterData() {
        XCTAssertEqual(finished(at: "2026-03-10T11:00:00+01:00", dataUntil: nil), lastNight)
    }

    func testANapIsNotANight() {
        let nap = night("2026-03-10T13:00:00+01:00", "2026-03-10T14:00:00+01:00")
        XCTAssertNil(HealthUploadRule.finishedNight(in: [nap], latestDataTs: nil,
                                                    now: ts("2026-03-10T20:00:00+01:00")))
    }

    private func shouldSend(_ night: CachedSleepSession?, lastEnd: Int? = nil, lastDay: String? = nil,
                            now: String = "2026-03-10T09:00:00+01:00") -> Bool {
        HealthUploadRule.shouldSendAutomatically(night: night, lastSentNightEnd: lastEnd,
                                                 lastAutoSendDay: lastDay, now: date(now), timeZone: paris)
    }

    func testSendsANewNightOnceAndOnlyOncePerLocalDay() {
        XCTAssertTrue(shouldSend(lastNight))
        XCTAssertFalse(shouldSend(nil))
        XCTAssertFalse(shouldSend(lastNight, lastEnd: lastNight.endTs), "already delivered")
        XCTAssertFalse(shouldSend(lastNight, lastEnd: lastNight.endTs - 600), "re-scored, same night")
        XCTAssertFalse(shouldSend(lastNight, lastDay: "2026-03-10"), "already sent today")
        XCTAssertTrue(shouldSend(lastNight, lastDay: "2026-03-09"))
    }

    func testTheDayIsTheLocalOne() {
        // 00:30 in Paris is still the previous day in UTC.
        XCTAssertFalse(shouldSend(lastNight, lastDay: "2026-03-11", now: "2026-03-11T00:30:00+01:00"))
        XCTAssertTrue(shouldSend(lastNight, lastDay: "2026-03-10", now: "2026-03-11T00:30:00+01:00"))
    }

    func testOnlyHTTPSDestinationsAreAccepted() {
        XCTAssertNotNil(HealthUploadRule.destination(" https://example.com/hook \n"))
        XCTAssertNil(HealthUploadRule.destination("http://example.com/hook"))
        XCTAssertNil(HealthUploadRule.destination("https://"))
        XCTAssertNil(HealthUploadRule.destination(""))
    }
}
