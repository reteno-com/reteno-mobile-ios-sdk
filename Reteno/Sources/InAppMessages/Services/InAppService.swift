//
//  InAppService.swift
//  Reteno
//
//  Created by Oleh Mytsovda on 30.01.2024.
//

import Foundation

final class InAppService {
    private static let cacheVersion = 1
    
    enum FetchResult: Equatable {
        case started
        /// The backend hasn't confirmed the device is registered under `identity` yet; nothing was requested.
        case registrationRequired(InAppIdentity)
    }
    
    enum DeliveryUnavailableReason: String {
        case identityChanged, unsupportedRules, missingExpiry, expired, used, outOfSchedule, rulesChanged
    }
    
    enum DeliveryContentResult {
        case content(InAppContent)
        /// The backend refused the delivery (`404`, it is retired) or answered with another one's content.
        case unavailable
        case failed(Error)
    }
    
    private let requestService: MobileRequestService
    private let storage: KeyValueStorage
    private let identityProvider: () -> InAppIdentity
    private let registry: InAppIdentityRegistry
    private let now: () -> Date
    let deliveryStore: InAppDeliveryStore
    let eventSender: InAppDeliveryEventSender
    
    private var showModels: [InAppShowModel] = []
    
    private var inAppSegments: [InAppAsyncCheck] = []
    private var segmentCheck: InAppAsyncCheck.AsyncRetry?
    private var lastTimeSegmentsUpdate: [Int: Date] = [:]
    private var messages: [Message] = []
    private var contents: [InAppContent] = []
    /// Identity the cached messages, contents and eTag belong to.
    private(set) var stateIdentity: InAppIdentity?
    
    var inAppContents: (([InAppContent], [InAppShowModel]) -> Void)?
    /// Called when a started fetch ended without `inAppContents` (request failed or the identity changed meanwhile).
    var onFetchEnded: (() -> Void)?
    /// Called after the in-app state was cleared because the identity changed.
    var onStateCleared: (() -> Void)?

    init(
        requestService: MobileRequestService,
        storage: KeyValueStorage,
        identityProvider: @escaping () -> InAppIdentity = { .current },
        registry: InAppIdentityRegistry? = nil,
        deliveryStore: InAppDeliveryStore? = nil,
        eventSender: InAppDeliveryEventSender? = nil,
        now: @escaping () -> Date = Date.init
    ) {
        self.requestService = requestService
        self.storage = storage
        self.identityProvider = identityProvider
        self.registry = registry ?? InAppIdentityRegistry(storage: storage)
        self.now = now
        let deliveryStore = deliveryStore ?? InAppDeliveryStore(storage: storage, now: now)
        self.deliveryStore = deliveryStore
        self.eventSender = eventSender ?? InAppDeliveryEventSender(store: deliveryStore, now: now)
        self.stateIdentity = storage.getInAppIdentity(forKey: .inAppStateIdentity)
        self.migrateCacheIfNeeded()
        self.checkForActiveCache()
        deliveryStore.prune()
    }
    
    @discardableResult
    func getInAppMessages() -> FetchResult {
        let identity = identityProvider()
        resetStateIfIdentityChanged(to: identity)
        
        guard registry.isConfirmed(identity) else {
            Logger.log("In-app messages are not requested until the device is registered under the current identity", eventType: .verbose)
            return .registrationRequired(identity)
        }
        
        let eTAg: String? = self.storage.getValue(forKey: StorageKeys.eTag.rawValue)
        requestService.getInAppMessages(eTag: eTAg) { [weak self] result in
            guard let self = self else { return }
            
            guard self.identityProvider() == identity, self.stateIdentity == identity else {
                self.onFetchEnded?()
                return
            }

            switch result {
            case .success(let success):
                self.messages = success.list.messages
                self.processingInApps(messages: success.list.messages, newList: .init(eTag: success.etag))

            case .failure(let failure):
                let isNotModified = (failure as? APIStatusError)?.statusCode == 304
                if isNotModified || self.messages.isEmpty {
                    self.restoreCache()
                }
                guard isNotModified || self.messages.isNotEmpty else {
                    self.onFetchEnded?()
                    return
                }
                
                self.processingInApps(messages: self.messages)
            }
        }
        
        return .started
    }
    
    func sendInteraction(
        with inApp: InApp,
        interactionId: String = UUID().uuidString,
        status: NewInteractionStatus = .opened,
        description: String? = nil,
        action: NewInteraction.Action? = nil
    ) {
        guard let inAppContent = inApp as? InAppContent else {
            return
        }
        
        let iid = inAppContent.serverAssignedIid ?? interactionId
        if status == .clicked || inAppContent.serverAssignedIid != nil {
            guard let identity = stateIdentity else { return }
            
            recordEvent(
                iid: iid,
                messageInstanceId: inAppContent.messageInstanceId,
                isServerAssigned: inAppContent.serverAssignedIid != nil,
                identity: identity,
                status: status,
                description: description,
                action: action
            )
            return
        }
        
        requestService.sendInteraction(
            interaction: .init(
                id: iid,
                time: now(),
                messageInstanceId: inAppContent.messageInstanceId,
                status: status,
                statusDescription: description
            )
        )
    }
    
    func recordEvent(
        iid: String,
        messageInstanceId: Int,
        isServerAssigned: Bool,
        identity: InAppIdentity,
        status: NewInteractionStatus,
        description: String? = nil,
        action: NewInteraction.Action? = nil
    ) {
        let interaction = NewInteraction(
            id: iid,
            time: now(),
            messageInstanceId: messageInstanceId,
            status: status,
            statusDescription: description,
            action: status == .clicked ? action : nil,
            serverAssignedIid: isServerAssigned && status != .clicked
        )
        if isServerAssigned, status != .clicked {
            deliveryStore.markUsed(iid, queueing: interaction, for: identity)
        } else {
            deliveryStore.queue(interaction, for: identity)
        }
        eventSender.flush()
    }
    
    func recordDeliveryEvent(
        iid: String,
        messageInstanceId: Int,
        identity: InAppIdentity,
        status: NewInteractionStatus,
        description: String? = nil,
        action: NewInteraction.Action? = nil
    ) {
        recordEvent(
            iid: iid,
            messageInstanceId: messageInstanceId,
            isServerAssigned: true,
            identity: identity,
            status: status,
            description: description,
            action: action
        )
    }
    
    func clearInApps() {
        storage.clearInApps()
        messages = []
        contents = []
        showModels = []
        inAppSegments = []
        lastTimeSegmentsUpdate = [:]
        storage.removeValue(forKey: StorageKeys.eTag.rawValue)
        storage.removeValue(forKey: StorageKeys.inAppCacheLastUpdate.rawValue)
    }
    
    func reprocessInAppMessages() {
        guard !messages.isEmpty, stateIdentity == identityProvider() else { return }
        processingInApps(messages: messages)
    }
    
    // MARK: Server deliveries
    
    func deliveryUnavailableReason(
        for message: Message,
        rulesFingerprint: String? = nil,
        ignoresUsedMarker: Bool = false
    ) -> DeliveryUnavailableReason? {
        guard let iid = message.iid else { return nil }
        
        guard let identity = stateIdentity, identity == identityProvider() else { return .identityChanged }
        guard !message.hasUnsupportedRules else { return .unsupportedRules }
        guard let expiry = deliveryStore.expiry(of: iid, for: identity) ?? message.expiresAt else { return .missingExpiry }
        guard expiry > now() else { return .expired }
        guard ignoresUsedMarker || !deliveryStore.isUsed(iid, for: identity) else { return .used }
        guard shedulerChecks([message]).isNotEmpty else { return .outOfSchedule }
        
        if let rulesFingerprint {
            guard let listed = messages.first(where: { $0.iid == iid }),
                  listed.rulesFingerprint == rulesFingerprint
            else { return .rulesChanged }
        }
        
        return nil
    }
    
    func fetchDeliveryContent(for message: Message, completion: @escaping (DeliveryContentResult) -> Void) {
        guard let iid = message.iid else {
            completion(.unavailable)
            return
        }
        
        let identity = stateIdentity
        let key = InAppDeliveryContentKey(iid: iid, messageInstanceId: message.messageInstanceId)
        requestService.getInAppDeliveryContent(deliveries: [key]) { [weak self] result in
            guard let self, self.identityProvider() == identity else {
                completion(.unavailable)
                return
            }
            
            switch result {
            case .success(let response):
                let content = response.contents.first { $0.iid == iid && $0.messageInstanceId == message.messageInstanceId }
                completion(content.map { .content($0) } ?? .unavailable)
                
            case .failure(let error):
                if (error as? APIStatusError)?.statusCode == 404 {
                    if let identity {
                        self.deliveryStore.retire(iid, for: identity)
                    }
                    completion(.unavailable)
                } else {
                    completion(.failed(error))
                }
            }
        }
    }
    
    // MARK: Processing
    
    private func resetStateIfIdentityChanged(to identity: InAppIdentity) {
        guard stateIdentity != identity else { return }
        
        if stateIdentity != nil {
            Logger.log("In-app state cleared: identity changed", eventType: .verbose)
        }
        clearInApps()
        stateIdentity = identity
        storage.setInAppIdentity(identity, forKey: .inAppStateIdentity)
        onStateCleared?()
    }
    
    /// List just received from the backend, to be cached together with its contents.
    private struct NewList {
        let eTag: String?
    }
    
    private func restoreCache() {
        messages = storage.getInAppMessages().filter { !$0.isServerDelivery }
        contents = storage.getInAppMessageContents()
    }
    
    private func cache(_ list: NewList) {
        let hasDelivery = messages.contains { $0.isServerDelivery }
        storage.replaceInAppCache(
            messages: messages.filter { !$0.isServerDelivery },
            contents: contents,
            eTag: hasDelivery ? nil : list.eTag
        )
    }
    
    private func processingInApps(messages: [Message], newList: NewList? = nil) {
        self.checkAsyncRulesSegment()
        var messageInstanceIds: [Int] = []
        self.showModels = []
        
        if let identity = stateIdentity {
            var expiries: [String: Date] = [:]
            for message in messages {
                guard let iid = message.iid, let expiresAt = message.expiresAt, expiries[iid] == nil else { continue }
                expiries[iid] = expiresAt
            }
            deliveryStore.recordExpiries(expiries, for: identity)
        }
        
        let filteredMessage = self.shedulerChecks(messages)
                
        for item in filteredMessage {
            if item.isServerDelivery {
                if let reason = deliveryUnavailableReason(for: item) {
                    Logger.log("inApp delivery \(item.iid ?? "") skipped: \(reason.rawValue)", eventType: .verbose)
                    continue
                }
                
                showModels.append(
                    .init(message: item, frequency: .oncePerApp, frequencyParams: nil, conditions: conditions(of: item))
                )
                continue
            }
            
            let frequencyInfo = frequencyChecks(item)
            if frequencyInfo.isActive {
                
                messageInstanceIds.append(item.messageInstanceId)
                
                showModels.append(
                    .init(
                        message: item,
                        frequency: frequencyInfo.frequency,
                        frequencyParams: frequencyInfo.params,
                        conditions: conditions(of: item)
                    )
                )
            }
        }
        
        showModels.sort { $0.outranks($1) }
        
        let loadedInstanceIds = Set(contents.map(\.messageInstanceId))
        if newList != nil || !loadedInstanceIds.isSuperset(of: messageInstanceIds) {
            self.downloadInAppContents(messageInstanceIds: messageInstanceIds, newList: newList)
        } else {
            self.inAppContents?(self.contents, self.showModels)
        }
    }
    
    private func conditions(of message: Message) -> [Condition] {
        guard message.displayRules.targeting.enabled else { return [] }
        
        return message.displayRules.targeting.schema?.include.groups.flatMap { $0?.conditions ?? [] } ?? []
    }
    
    private func frequencyChecks(_ message: Message) -> (isActive: Bool, frequency: PredicateName, params: FrequencyBaseParams?) {
        guard message.displayRules.frequency.enabled else {
            return (false, .unknown, nil)
        }
        
        for predicate in message.displayRules.frequency.predicates.filter({ $0.isActive }) {
            switch predicate.name {
            case .noLimit:
                if hasEventCondition(in: message) {
                    return (true, predicate.name, predicate.params)
                } else {
                    let displayedInApps = storage.getNoLimitDisplayedInAppIds()
                    return (!displayedInApps.contains(message.messageId), predicate.name, predicate.params)
                }
                
            case .oncePerApp:
                let displayedInApps = storage.getOnlyOnceDisplayedInAppIds()
                return (!displayedInApps.contains(message.messageId), predicate.name, predicate.params)
                
            case .oncePerSession:
                let displayedInApps = storage.getOncePerSessionDisplayedInAppIds()
                return (!displayedInApps.contains(message.messageId), predicate.name, predicate.params)
            
            case .minInterval:
                let minIntervals = storage.getMinIntervalInApps()
                if let lastPresentDate = minIntervals[message.messageId], let params = predicate.params as? FrequencyParams {
                    let dateComponents = Date.dateComponets(units: [.hour, .day, .weekOfYear], date: lastPresentDate)
                    switch params.unit {
                    case .seconds, .minute, .hour:
                        return (true, predicate.name, predicate.params)

                    case .day:
                        if let day = dateComponents.day, day > params.amount {
                            return (true, predicate.name, predicate.params)
                        } else {
                            return (false, predicate.name, predicate.params)
                        }
                        
                    case .week:
                        if let week = dateComponents.weekOfYear, week > params.amount {
                            return (true, predicate.name, predicate.params)
                        } else {
                            return (false, predicate.name, predicate.params)
                        }
                    }
                } else {
                    return (true, predicate.name, predicate.params)
                }
            
            case .timesPerTimeUnit:
                let timesPerTimeUnits = storage.getTimePerTimeUnitInApps()
                if let dates = timesPerTimeUnits[message.messageId], dates.isNotEmpty,
                   let params = predicate.params as? FrequencyPerUnitParams, let lastPresentedDate = dates.last, params.count < dates.count {
                    
                    let dateComponents = Date.dateComponets(units: [.day, .weekOfYear], date: lastPresentedDate)
                    switch params.unit {
                    case .seconds, .minute, .hour:
                        return (true, predicate.name, predicate.params)

                    case .day:
                        if let day = dateComponents.day, day >= 1 {
                            return (true, predicate.name, predicate.params)
                        } else {
                            return (false, predicate.name, predicate.params)
                        }
                        
                    case .week:
                        if let week = dateComponents.weekOfYear, week >= 1 {
                            return (true, predicate.name, predicate.params)
                        } else {
                            return (false, predicate.name, predicate.params)
                        }
                    }
                } else {
                    return (true, predicate.name, predicate.params)
                }
            default:
                return (false, predicate.name, predicate.params)
            }
        }
        
        return (false, .unknown, nil)
    }

    private func hasEventCondition(in message: Message) -> Bool {
        guard message.displayRules.targeting.enabled,
              let groups = message.displayRules.targeting.schema?.include.groups
        else {
            return false
        }
        return groups.contains { group in
            guard let conditions = group?.conditions else { return false }
            return conditions.contains { $0.operator == nil && $0.operand.name == .event }
        }
    }
    
    private func shedulerChecks(_ messages: [Message]) -> [Message] {
        var filteredMessage: [Message] = []
        let dateFormatter = DateFormatter.scheduleDateFormatter
        let dayFormatter = DateFormatter()
        dayFormatter.dateFormat = "EEEE"
        let timeFormatter = DateFormatter()
        timeFormatter.dateFormat = "HH:mm"
        
        for message in messages {
            if message.displayRules.schedule.enabled {
                let schedulePredicates = message.displayRules.schedule.predicates
                var isValidPredicate: Bool = false
                for predicate in schedulePredicates {
                    dateFormatter.timeZone = TimeZone(identifier: predicate.params?.timeZone ?? "")
                    switch predicate.name {
                    case .showAfter, .hideAfter:
                        if let params = predicate.params as? Schedule.SchedulePredicate.DateParams,
                            let date = dateFormatter.date(from: params.date) {
                            if predicate.name == .showAfter {
                                isValidPredicate = Date() > date
                            } else {
                                isValidPredicate = date > Date()
                            }
                        } else {
                            isValidPredicate = false
                            break
                        }
                    case .specificDaysAndTime:
                        let dayInWeek = dayFormatter.string(from: Date()).lowercased()
                        let time = Calendar.current.dateComponents([.hour, .minute], from: Date())
                        if let params = predicate.params as? Schedule.SchedulePredicate.SpecificDate,
                           params.days.contains(dayInWeek) {
                            let timeFrom = "\(params.time.from.hours):\(params.time.from.minutes)"
                            let timeTo = "\(params.time.to.hours):\(params.time.to.minutes)" == "00:00" 
                                ? "23:59"
                                : "\(params.time.to.hours):\(params.time.to.minutes)"
                            let currentTime = "\(time.hour ?? 0):\(time.minute ?? 0) "

                            if timeFrom == "00:00", timeTo == "23:59" {
                                isValidPredicate = true
                            } else if let time = timeFormatter.date(from: currentTime),
                                      let timeFrom = timeFormatter.date(from: timeFrom),
                                      let timeTo = timeFormatter.date(from: timeTo) {
                                if time >= timeFrom, time <= timeTo {
                                    isValidPredicate = true
                                } else if timeTo < timeFrom,
                                          let toDate = Calendar.current.date(byAdding: .day, value: 1, to: timeTo) {
                                    if (time >= timeFrom && time <= toDate) || time <= timeTo {
                                        isValidPredicate = true
                                    } else {
                                        isValidPredicate = false
                                        break
                                    }
                                } else {
                                    isValidPredicate = false
                                    break
                                }
                            } else {
                                isValidPredicate = false
                                break
                            }
                        } else {
                            isValidPredicate = false
                            break
                        }
                    default:
                        isValidPredicate = false
                        break
                    }
                    if !isValidPredicate {
                        break
                    }
                }
                if isValidPredicate {
                    filteredMessage.append(message)
                }
            } else {
                filteredMessage.append(message)
            }
        }
        return filteredMessage
    }
    
    private func downloadInAppContents(messageInstanceIds: [Int], newList: NewList?) {
        guard messageInstanceIds.isNotEmpty else {
            newList.map(cache)
            self.inAppContents?(self.contents, self.showModels)
            return
        }
        
        let identity = stateIdentity
        requestService.getInAppMessageContent(messageInstanceIds: messageInstanceIds) { [weak self] result in
            guard let self = self else { return }
            
            guard self.stateIdentity == identity, self.identityProvider() == identity else {
                self.onFetchEnded?()
                return
            }
            
            switch result {
            case .success(let result):
                self.contents = result.contents
                if let newList {
                    self.cache(newList)
                } else {
                    self.storage.saveInAppMessageContents(contents: result.contents)
                }
                self.inAppContents?(result.contents, self.showModels)
                
            case .failure(let failure):
                Logger.log(failure.localizedDescription, eventType: .error)
                self.inAppContents?(self.contents, self.showModels)
            }
        }
    }
    
    private func migrateCacheIfNeeded() {
        let storedVersion: Int = storage.getValue(forKey: StorageKeys.inAppCacheVersion.rawValue) ?? 0
        guard storedVersion < Self.cacheVersion else { return }
        
        /// Messages, contents and the eTag are dropped together: keeping the eTag would get `304 Not Modified`
        /// back and the SDK would restore messages without any contents, so no in-app could be shown until the
        /// eTag expires.
        clearInApps()
        storage.set(value: Self.cacheVersion, forKey: StorageKeys.inAppCacheVersion.rawValue)
    }
    
    private func checkForActiveCache() {
        guard let lastUpdatedDate: Double = storage.getValue(forKey: StorageKeys.inAppCacheLastUpdate.rawValue), lastUpdatedDate > 0 else {
            return
        }
        
        let lastDate = Date(timeIntervalSince1970: lastUpdatedDate)
        if DebugModeHelper.isDebugModeOn() {
            if Date().minutes(from: lastDate) >= 10 {
                self.storage.removeValue(forKey: StorageKeys.eTag.rawValue)
            }
        } else {
            let totalWeeks = Calendar.current.dateComponents([.weekOfMonth], from: lastDate, to: Date()).weekOfMonth
            
            if (totalWeeks ?? 0) >= 1 {
                self.storage.removeValue(forKey: StorageKeys.eTag.rawValue)
            }
        }
    }
    
    func checkAsyncRulesSegment(id: Int? = nil, completion: @escaping ([InAppAsyncCheck]) -> Void = { _ in }) {
        if let id = id, self.inAppSegments.isNotEmpty {
            if isNeedRetryAsyncRules(id: id) {
                requestService.checkAsyncSegmentRules(ids: [id]) { [weak self] result in
                    guard let self = self else { return }

                    switch result {
                    case .success(let success):
                        self.inAppSegments.removeAll(where: { $0.segmentId == id })
                        self.inAppSegments.append(contentsOf: success.checks)
                        self.lastTimeSegmentsUpdate[id] = Date()
                        
                        completion(success.checks)
                        
                    default:
                        completion([])
                    }
                }
            } else {
                completion(self.inAppSegments)
            }
        } else {
            let segments = messages.compactMap { $0.displayRules.async.segment.enabled ? $0.displayRules.async.segment.segmentId : nil }

            guard segments.isNotEmpty else {
                completion([])
                return
            }
            
            requestService.checkAsyncSegmentRules(ids: segments) { [weak self] result in
                guard let self = self else { return }

                switch result {
                case .success(let success):
                    self.inAppSegments = success.checks
                    _ = success.checks.map { self.lastTimeSegmentsUpdate[$0.segmentId] = Date() }
                    completion(success.checks)
                    
                default:
                    completion([])
                }
            }
        }
    }
    
    private func isNeedRetryAsyncRules(id: Int) -> Bool {
        guard let segment = self.inAppSegments.first(where: { $0.segmentId == id }) else {
            return true
        }
        
        if let error = segment.error {
            switch error.status {
            case 500, 422:
                return false
                
            case 429:
                let timeInterval = getRetryAfterTimeInterval(retry: error.retryAfter)
                if let date = lastTimeSegmentsUpdate[id], date.addingTimeInterval(timeInterval) >= Date() {
                    return true
                } else {
                    return false
                }
                
            default:
                return false
            }
        } else {
            if let date = lastTimeSegmentsUpdate[id], Date().minutes(from: date) >= 5 {
                return true
            } else {
                return false
            }
        }
    }
    
    private func getRetryAfterTimeInterval(retry: InAppAsyncCheck.AsyncRetry.RetryAfter?) -> TimeInterval {
        guard let retry = retry else {
            return 0
        }
        
        switch retry.unit {
        case .seconds:
            return TimeInterval(retry.amount)
            
        case .minute:
            return TimeInterval(retry.amount * 60)

        case .hour:
            return TimeInterval(retry.amount * 60 * 60)
        
        default:
            return TimeInterval(300)
        }
    }
}
