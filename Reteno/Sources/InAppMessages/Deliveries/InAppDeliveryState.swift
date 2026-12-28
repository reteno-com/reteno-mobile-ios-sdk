//
//  InAppDeliveryState.swift
//  Reteno
//

import Foundation

/// Local state of the server deliveries of one identity.
struct InAppDeliveryRecord: Codable {
    
    let identity: InAppIdentity
    /// First expiry seen for each IID; later discoveries can't extend it.
    var expiries: [String: Date] = [:]
    /// IIDs that were viewed, failed or refused by the backend, with the time it happened.
    var used: [String: Date] = [:]
    /// Events waiting to be sent, oldest first.
    var pendingEvents: [QueuedInAppEvent] = []
    
    init(identity: InAppIdentity) {
        self.identity = identity
    }
    
    var isEmpty: Bool {
        expiries.isEmpty && used.isEmpty && pendingEvents.isEmpty
    }
    
}

/// In-app event waiting to be sent.
struct QueuedInAppEvent: Codable, Equatable {
    
    let id: String
    let interaction: NewInteraction
    var attempts: Int
    var nextAttemptDate: Date
    
    init(id: String = UUID().uuidString, interaction: NewInteraction, attempts: Int = 0, nextAttemptDate: Date) {
        self.id = id
        self.interaction = interaction
        self.attempts = attempts
        self.nextAttemptDate = nextAttemptDate
    }
    
}

/// Retry rules for queued delivery events.
enum InAppEventRetryPolicy {
    
    static let maxAttempts = 8
    static let minDelay: TimeInterval = 30
    static let maxDelay: TimeInterval = 60 * 60
    
    static func isRetryable(statusCode: Int?) -> Bool {
        guard let statusCode, statusCode > 0 else { return true }
        
        return statusCode == 408 || statusCode == 429 || (500...599).contains(statusCode)
    }
    
    static func delay(afterAttempts attempts: Int, retryAfter: TimeInterval?) -> TimeInterval {
        let exponent = Double(max(attempts - 1, 0))
        let backoff = min(minDelay * pow(2, exponent), maxDelay)
        
        return min(max(backoff, retryAfter ?? 0, minDelay), maxDelay)
    }
    
    static func retryAfter(from headers: [String: String], now: Date = Date()) -> TimeInterval? {
        guard let value = headers.getHeaderValue(for: "Retry-After")?.trimmingCharacters(in: .whitespaces),
              !value.isEmpty
        else { return nil }
        
        if let seconds = TimeInterval(value) {
            return max(seconds, 0)
        }
        
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        
        return formatter.date(from: value).map { max($0.timeIntervalSince(now), 0) }
    }
    
}

/// Delivery state and queued in-app events of every identity, kept under one storage key so a used marker and its
/// event are always written together.
final class InAppDeliveryStore {
    
    private let storage: KeyValueStorage
    private let now: () -> Date
    
    init(storage: KeyValueStorage, now: @escaping () -> Date = Date.init) {
        self.storage = storage
        self.now = now
    }
    
    // MARK: Expiry
    
    @discardableResult
    func recordExpiries(_ expiries: [String: Date], for identity: InAppIdentity) -> [String: Date] {
        var saved: [String: Date] = [:]
        update(identity) { record in
            for (iid, date) in expiries where record.expiries[iid] == nil {
                record.expiries[iid] = date
            }
            saved = record.expiries
        }
        
        return saved
    }
    
    func expiry(of iid: String, for identity: InAppIdentity) -> Date? {
        record(for: identity)?.expiries[iid]
    }
    
    // MARK: Used marker
    
    func isUsed(_ iid: String, for identity: InAppIdentity) -> Bool {
        record(for: identity)?.used[iid] != nil
    }
    
    func queue(_ interaction: NewInteraction, for identity: InAppIdentity) {
        let date = now()
        update(identity) { record in
            record.pendingEvents.append(QueuedInAppEvent(interaction: interaction, nextAttemptDate: date))
        }
    }
    
    func markUsed(_ iid: String, queueing interaction: NewInteraction, for identity: InAppIdentity) {
        let date = now()
        update(identity) { record in
            if record.used[iid] == nil {
                record.used[iid] = date
            }
            record.pendingEvents.append(QueuedInAppEvent(interaction: interaction, nextAttemptDate: date))
        }
    }
    
    func retire(_ iid: String, for identity: InAppIdentity) {
        let date = now()
        update(identity) { record in
            if record.used[iid] == nil {
                record.used[iid] = date
            }
        }
    }
    
    // MARK: Queued events

    func pendingEvents() -> [(identity: InAppIdentity, event: QueuedInAppEvent)] {
        storage.getInAppDeliveryRecords().flatMap { record in
            record.pendingEvents.map { (record.identity, $0) }
        }
    }
    
    func removeEvent(id: String, for identity: InAppIdentity) {
        update(identity) { record in
            record.pendingEvents.removeAll { $0.id == id }
        }
    }
    
    @discardableResult
    func registerFailedAttempt(eventId: String, for identity: InAppIdentity, retryAfter: TimeInterval?) -> Bool {
        let date = now()
        var isQueued = false
        update(identity) { record in
            guard let index = record.pendingEvents.firstIndex(where: { $0.id == eventId }) else { return }
            
            let attempts = record.pendingEvents[index].attempts + 1
            guard attempts < InAppEventRetryPolicy.maxAttempts else {
                record.pendingEvents.remove(at: index)
                return
            }
            
            record.pendingEvents[index].attempts = attempts
            record.pendingEvents[index].nextAttemptDate = date.addingTimeInterval(
                InAppEventRetryPolicy.delay(afterAttempts: attempts, retryAfter: retryAfter)
            )
            isQueued = true
        }
        
        return isQueued
    }
    
    // MARK: Cleanup
    
    /// How long markers of an expired delivery are kept.
    static let expiredRetention: TimeInterval = 30 * 24 * 60 * 60
    
    func prune() {
        let date = now().addingTimeInterval(-Self.expiredRetention)
        storage.updateInAppDeliveryRecords { records in
            for index in records.indices {
                let expiredIids = records[index].expiries.filter { $0.value <= date }.map(\.key)
                for iid in expiredIids {
                    records[index].expiries[iid] = nil
                    records[index].used[iid] = nil
                }
            }
            records.removeAll { $0.isEmpty }
        }
    }
    
    // MARK: Private
    
    private func record(for identity: InAppIdentity) -> InAppDeliveryRecord? {
        storage.getInAppDeliveryRecords().first { $0.identity == identity }
    }
    
    private func update(_ identity: InAppIdentity, _ modify: (inout InAppDeliveryRecord) -> Void) {
        storage.updateInAppDeliveryRecords { records in
            if let index = records.firstIndex(where: { $0.identity == identity }) {
                modify(&records[index])
            } else {
                var record = InAppDeliveryRecord(identity: identity)
                modify(&record)
                records.append(record)
            }
            records.removeAll { $0.isEmpty }
        }
    }
    
}
