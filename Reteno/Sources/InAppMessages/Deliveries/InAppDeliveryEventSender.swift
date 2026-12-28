//
//  InAppDeliveryEventSender.swift
//  Reteno
//

import Foundation

/// Sends queued in-app events with retries, each under the identity it was queued with.
final class InAppDeliveryEventSender {
    
    typealias RequestServiceProvider = (InAppIdentity) -> MobileRequestService
    typealias ClickServiceProvider = (InAppIdentity) -> SendingServices
    
    private let store: InAppDeliveryStore
    private let requestServiceProvider: RequestServiceProvider
    private let clickServiceProvider: ClickServiceProvider
    private let deviceToken: () -> String
    private let now: () -> Date
    private let queue = DispatchQueue(label: "com.reteno.in-app-delivery-events")
    
    private var requestServices: [InAppIdentity: MobileRequestService] = [:]
    private var clickServices: [InAppIdentity: SendingServices] = [:]
    private var isSending = false
    private var isFlushRequested = false
    private var scheduledFlush: DispatchWorkItem?
    
    init(
        store: InAppDeliveryStore,
        requestServiceProvider: @escaping RequestServiceProvider = InAppDeliveryEventSender.makeRequestService,
        clickServiceProvider: @escaping ClickServiceProvider = InAppDeliveryEventSender.makeClickService,
        deviceToken: @escaping () -> String = { RetenoNotificationsHelper.deviceToken() ?? "" },
        now: @escaping () -> Date = Date.init
    ) {
        self.store = store
        self.requestServiceProvider = requestServiceProvider
        self.clickServiceProvider = clickServiceProvider
        self.deviceToken = deviceToken
        self.now = now
    }
    
    static func makeClickService(for identity: InAppIdentity) -> SendingServices {
        SendingServices(requestManager: NetworkBuilder.build(apiKey: identity.apiKey))
    }
    
    static func makeRequestService(for identity: InAppIdentity) -> MobileRequestService {
        let requestIdentity = identity.requestIdentity
        return MobileRequestService(
            requestManager: NetworkBuilder.buildApiManagerWithDeviceIdInHeaders(
                apiKey: identity.apiKey,
                identity: { requestIdentity }
            ),
            identity: { requestIdentity }
        )
    }
    
    func flush(completion: (() -> Void)? = nil) {
        queue.async { [weak self] in
            guard let self else {
                completion?()
                return
            }
            
            guard !isSending else {
                isFlushRequested = true
                completion.map { completion in self.queue.async { completion() } }
                return
            }
            
            isSending = true
            scheduledFlush?.cancel()
            scheduledFlush = nil
            
            let date = now()
            let dueEvents = store.pendingEvents().filter { $0.event.nextAttemptDate <= date }
            sendNext(dueEvents[...]) { [weak self] in
                guard let self else {
                    completion?()
                    return
                }
                
                isSending = false
                if isFlushRequested {
                    isFlushRequested = false
                    flush(completion: completion)
                } else {
                    scheduleNextFlush()
                    completion?()
                }
            }
        }
    }
    
    private func sendNext(
        _ events: ArraySlice<(identity: InAppIdentity, event: QueuedInAppEvent)>,
        completion: @escaping () -> Void
    ) {
        guard let (identity, event) = events.first else {
            completion()
            return
        }
        
        send(event.interaction, as: identity) { [weak self] result, response in
            guard let self else { return }
            
            queue.async {
                switch result {
                case .success:
                    self.store.removeEvent(id: event.id, for: identity)
                    
                case .failure(let error):
                    let statusCode = (error as? APIStatusError)?.statusCode
                    if InAppEventRetryPolicy.isRetryable(statusCode: statusCode) {
                        let retryAfter = response.flatMap { InAppEventRetryPolicy.retryAfter(from: $0.headers, now: self.now()) }
                        let isQueued = self.store.registerFailedAttempt(eventId: event.id, for: identity, retryAfter: retryAfter)
                        if !isQueued {
                            Logger.log("In-app event \(event.interaction.status.rawValue) dropped after the last attempt", eventType: .warning)
                        }
                    } else {
                        Logger.log("In-app event \(event.interaction.status.rawValue) dropped: \(error.localizedDescription)", eventType: .warning)
                        self.store.removeEvent(id: event.id, for: identity)
                    }
                }
                self.sendNext(events.dropFirst(), completion: completion)
            }
        }
    }
    
    private func send(
        _ interaction: NewInteraction,
        as identity: InAppIdentity,
        completion: @escaping (Result<Bool, Error>, ResponseData?) -> Void
    ) {
        guard interaction.status == .clicked else {
            let requestService = requestServices[identity] ?? requestServiceProvider(identity)
            requestServices[identity] = requestService
            requestService.sendInteraction(interaction: interaction, completionHandler: completion)
            return
        }
        
        let clickService = clickServices[identity] ?? clickServiceProvider(identity)
        clickServices[identity] = clickService
        let status = NotificationStatus(
            interactionId: interaction.id,
            status: .clicked,
            date: interaction.time,
            action: interaction.action.map {
                NotificationStatus.Action(type: $0.type, targetComponentId: $0.targetComponentId, url: $0.url)
            }
        )
        clickService.updateInteractionStatus(status: status, token: deviceToken(), completionHandler: completion)
    }
    
    private func scheduleNextFlush() {
        guard let nextDate = store.pendingEvents().map(\.event.nextAttemptDate).min() else { return }
        
        let workItem = DispatchWorkItem { [weak self] in self?.flush() }
        scheduledFlush = workItem
        queue.asyncAfter(deadline: .now() + max(nextDate.timeIntervalSince(now()), 1), execute: workItem)
    }
    
}
