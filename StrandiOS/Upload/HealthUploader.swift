#if os(iOS)
import Foundation
import Security
import UIKit
import WhoopStore

/// Sends the last seven days to the owner's webhook. The URL is a secret: it lives only in the
/// Keychain (this device only, so never in a backup or export) and is never logged.
@MainActor
final class HealthUploader: ObservableObject {
    static let shared = HealthUploader()

    private enum Key {
        static let enabled = "healthUpload.enabled"
        static let lastAt = "healthUpload.lastAt"
        static let lastResult = "healthUpload.lastResult"
        static let lastAutoSendDay = "healthUpload.lastAutoSendDay"
        static let lastSentNightEnd = "healthUpload.lastSentNightEnd"
    }

    private let defaults = UserDefaults.standard
    private let session = URLSession(configuration: .ephemeral)

    @Published var enabled: Bool { didSet { defaults.set(enabled, forKey: Key.enabled) } }
    @Published private(set) var lastAt: Date?
    @Published private(set) var lastResult: String?
    @Published private(set) var sending = false

    private init() {
        enabled = defaults.bool(forKey: Key.enabled)
        lastAt = defaults.object(forKey: Key.lastAt) as? Date
        lastResult = defaults.string(forKey: Key.lastResult)
    }

    /// `manual` is "Send now": it ignores the switch and the once-a-day rule.
    func send(from model: AppModel, manual: Bool) async {
        guard !sending, manual || enabled else { return }
        guard let url = HealthUploadRule.destination(Self.storedURL) else {
            if manual { record("Failed: enter an https:// URL first") }
            return
        }
        // Automatic sends wait for scores that are up to date: a half-scored night must not go out.
        let scoresStale = model.intelligence.computing || model.live.backfilling
            || (RescoreBackgroundScheduler.isRescoreOwed && !RescoreBackgroundScheduler.isOwedAfterCompletedPass)
        if !manual && scoresStale { return }

        // Claimed before the first await, so two triggers cannot both send.
        sending = true
        defer { sending = false }
        let assertion = UIApplication.shared.beginBackgroundTask(withName: "noop.healthupload")
        defer { UIApplication.shared.endBackgroundTask(assertion) }

        if !model.repo.loaded { await model.repo.refresh() }
        let now = Date()
        let nowTs = Int(now.timeIntervalSince1970)
        let timeZone = TimeZone.current
        let weekAgo = nowTs - HealthUploadPayload.dayCount * 86_400
        let recent = model.repo.sleeps.filter { $0.endTs >= weekAgo }
        // Data after the latest ended night is what proves the wearer got up.
        let latestEnd = recent.map(\.endTs).filter { $0 <= nowTs }.max()
        var latestData: Int?
        if let latestEnd { latestData = await model.repo.hrFingerprint(from: latestEnd, to: nowTs)?.maxTs }
        let night = HealthUploadRule.finishedNight(in: recent, latestDataTs: latestData, now: nowTs)
        let lastNightEnd = defaults.object(forKey: Key.lastSentNightEnd) as? Int

        if !manual && !HealthUploadRule.shouldSendAutomatically(
            night: night, lastSentNightEnd: lastNightEnd,
            lastAutoSendDay: defaults.string(forKey: Key.lastAutoSendDay),
            now: now, timeZone: timeZone) { return }

        let payload = HealthUploadPayload.build(metrics: model.repo.days, sleeps: recent,
                                                now: now, timeZone: timeZone)
        guard !payload.days.isEmpty else {
            record("Failed: no data in the last 7 days")
            return
        }
        let outcome = await post(payload, to: url)
        record(outcome.message)
        model.live.append(log: AppModel.stamped("Health upload: \(outcome.message)"))
        guard outcome.ok else { return }   // nothing marked, so the next sync retries
        if let night { defaults.set(max(night.endTs, lastNightEnd ?? 0), forKey: Key.lastSentNightEnd) }
        if !manual { defaults.set(HealthUploadRule.dayKey(now, timeZone), forKey: Key.lastAutoSendDay) }
    }

    /// The message carries a status or error code only: an error description could quote the URL.
    private func post(_ payload: HealthUploadPayload, to url: URL) async -> (ok: Bool, message: String) {
        do {
            var request = URLRequest(url: url, timeoutInterval: 20)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try payload.jsonData()
            let (_, response) = try await session.data(for: request, delegate: RefuseRedirects())
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            return (200..<300).contains(status)
                ? (true, "Sent (HTTP \(status))")
                : (false, "Failed: HTTP \(status)")
        } catch let error as URLError {
            return (false, "Failed: network error \(error.code.rawValue)")
        } catch {
            return (false, "Failed: could not send")
        }
    }

    private func record(_ result: String) {
        lastAt = Date()
        lastResult = result
        defaults.set(lastAt, forKey: Key.lastAt)
        defaults.set(result, forKey: Key.lastResult)
    }

    // MARK: - Destination URL (Keychain)

    private static var keychainQuery: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "com.noop.healthupload",
         kSecAttrAccount as String: "destination-url"]
    }

    static var storedURL: String {
        var query = keychainQuery
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data else { return "" }
        return String(data: data, encoding: .utf8) ?? ""
    }

    /// Replace the stored URL; empty removes it. Readable after first unlock, so a locked phone can send.
    static func storeURL(_ text: String) {
        SecItemDelete(keychainQuery as CFDictionary)
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        var attributes = keychainQuery
        attributes[kSecValueData as String] = Data(trimmed.utf8)
        attributes[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(attributes as CFDictionary, nil)
    }
}

/// A redirected POST becomes a GET that answers 200 without the body arriving, so none is followed.
private final class RefuseRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
#endif
