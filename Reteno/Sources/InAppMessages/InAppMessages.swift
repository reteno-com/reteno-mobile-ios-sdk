//
//  InAppMessages.swift
//
//
//  Created by Anna Sahaidak on 18.01.2023.
//

import UIKit

final class InAppMessages {
    
    /// Message whose display rules matched, waiting to be picked.
    private struct Candidate {
        let showModel: InAppShowModel
        let canDelete: Bool
        /// Order the candidate matched in, for deliveries of the same message.
        let order: Int
        /// Rules a delivery was picked by; it isn't shown if they change.
        let rulesFingerprint: String

        var message: Message { showModel.message }
        var isDelivery: Bool { showModel.message.isServerDelivery }
    }

    /// Candidate being prepared: checked, loaded and rendered.
    private final class SelectionAttempt {
        let candidate: Candidate
        /// Identity a delivery belongs to; its events are queued under it.
        let identity: InAppIdentity?

        init(candidate: Candidate, identity: InAppIdentity?) {
            self.candidate = candidate
            self.identity = identity
        }
    }

    /// One render of a message.
    private final class RenderSession {
        let message: InApp
        /// IID the render's events are reported with; `nil` for a push in-app.
        let interactionId: String?
        /// Identity the message was shown to; its clicks are queued under it.
        let identity: InAppIdentity?
        /// Candidate the message was picked as; `nil` for a push in-app.
        let candidate: Candidate?
        let deliveryAttempt: SelectionAttempt?
        var viewController: InAppMessageWebViewController?
        /// Renderer's ready message received while the app wasn't active; handled when it is again.
        var postponedReadyMessage: InAppScriptMessage?
        var isVisible = false
        var hasMarkedDeliveryUsed = false
        
        init(
            message: InApp,
            interactionId: String?,
            identity: InAppIdentity?,
            candidate: Candidate?,
            deliveryAttempt: SelectionAttempt?
        ) {
            self.message = message
            self.interactionId = interactionId
            self.identity = identity
            self.candidate = candidate
            self.deliveryAttempt = deliveryAttempt
        }
    }
    
    private var isPausedInApps: Bool = false
    private var inAppMessagesPauseBehaviour: PauseBehaviour = .postponeInApps
    
    private var application: UIApplication?
    private var window: UIWindow?
    private var slideUpVC: SlideUpMessageViewController?
    
    private var currentInAppMessage: InApp?
    
    private let mobileRequestService: MobileRequestService
    private let inAppRequestService: InAppRequestService
    private let storage: KeyValueStorage
    private let scheduler: EventsSenderScheduler
    private let sessionService: SessionService
    private let inAppService: InAppService
    
    private var inAppPresenters: [InAppMessagePresenter] = []
    private var contents: [InAppContent] = []
    
    private var pendingCandidates: [Candidate] = []
    /// Candidates that matched while in-app messages were paused.
    private var postponedCandidates: [Candidate] = []
    /// Deliveries cancelled by pausing or backgrounding before they were shown; offered again on resume.
    private var cancelledDeliveries: [Candidate] = []
    private var isCandidateSelectionScheduled = false
    private var candidatesCount = 0
    private var activeAttempt: SelectionAttempt?
    private var currentRender: RenderSession?
    /// Last closed message, kept until the next one is revealed: its click or link can arrive after the close.
    private var closedRender: RenderSession?
    private var registrationRequestedIdentities: Set<InAppIdentity> = []
    private var areServiceCallbacksConfigured = false
    
    private var pendingEventTriggers: [PendingEventTrigger] = []
    private let pendingEventTriggersQueue = DispatchQueue(label: "com.reteno.in-app-messages.pending-event-triggers")
    
    private var isAlreadySendRequest: Bool = false
    private var isAlreadyFetchBaseFile: Bool = false
    private var slideUpTransitioningDelegate: SlideUpTransitioningDelegate?
    
    private var sdkStateHelper: SDKStateHelper {
        Reteno.sdkStateHelper
    }
    
    private var isMessageOnScreen: Bool {
        currentRender.isSome || window.isSome || slideUpVC.isSome
    }
    
    private static let baseHTMLFetchThreshold: TimeInterval = 4 * 60 * 60
    private static let pendingEventTriggerLifetime: TimeInterval = 60
    private static let pendingEventTriggersLimit: Int = 50
    
    private struct PendingEventTrigger {
        let eventTypeKey: String
        let parameters: [Event.Parameter]
        let date: Date
    }
    
    init(
        mobileRequestService: MobileRequestService,
        inAppRequestService: InAppRequestService,
        storage: KeyValueStorage,
        scheduler: EventsSenderScheduler = Reteno.senderScheduler,
        sessionService: SessionService,
        inAppService: InAppService? = nil
    ) {
        self.mobileRequestService = mobileRequestService
        self.inAppRequestService = inAppRequestService
        self.storage = storage
        self.scheduler = scheduler
        self.sessionService = sessionService
        self.inAppService = inAppService ?? .init(requestService: mobileRequestService, storage: storage)
    }
    
    @available(iOSApplicationExtension, unavailable)
    func presentInApp(by id: String, isPushInApp: Bool = false) {
        mobileRequestService.getInAppMessage(by: id) { [weak self] result in
            switch result {
            case .success(let message):
                self?.handleInAppMessage(message, isPushInApp: isPushInApp)
                
            case .failure(let error):
                Logger.log(error.localizedDescription, eventType: .error)
            }
        }
    }
    
    @available(iOSApplicationExtension, unavailable)
    private func handleInAppMessage(_ message: InAppMessage, isPushInApp: Bool) {
        if application?.isActive == true {
            DispatchQueue.main.async {
                Reteno.inAppStatusHander?(.inAppShouldBeDisplayed)
                self.setupWebView(with: message, isPushInApp: isPushInApp)
            }
        } else {
            currentInAppMessage = message
        }
    }
    
    func logEventTrigger(eventTypeKey: String, parameters: [Event.Parameter]) {
        guard !isInAppWebViewController(parameters: parameters) else { return }
        
        guard isReadyToEvaluateEventTriggers else {
            bufferEventTrigger(eventTypeKey: eventTypeKey, parameters: parameters)
            return
        }
        
        evaluateEventTrigger(eventTypeKey: eventTypeKey, parameters: parameters)
    }
    
    private var isReadyToEvaluateEventTriggers: Bool {
        isAlreadyFetchBaseFile && inAppPresenters.isNotEmpty
    }
    
    private func evaluateEventTrigger(eventTypeKey: String, parameters: [Event.Parameter]) {
        for inAppPresenter in inAppPresenters where inAppPresenter.isHasEventConditions() {
            inAppPresenter.checkEvent(eventTypeName: eventTypeKey, parameters: parameters)
        }
    }
    
    private func bufferEventTrigger(eventTypeKey: String, parameters: [Event.Parameter]) {
        pendingEventTriggersQueue.sync {
            pendingEventTriggers.append(
                .init(eventTypeKey: eventTypeKey, parameters: parameters, date: Date())
            )
            let overflow = pendingEventTriggers.count - Self.pendingEventTriggersLimit
            if overflow > 0 {
                pendingEventTriggers.removeFirst(overflow)
            }
        }
        Logger.log("inApp event trigger: \(eventTypeKey) postponed until in-apps are ready", eventType: .verbose)
    }
    
    private func drainPendingEventTriggers() {
        guard isReadyToEvaluateEventTriggers else { return }
        
        let earliestValidDate = Date().addingTimeInterval(-Self.pendingEventTriggerLifetime)
        let triggers: [PendingEventTrigger] = pendingEventTriggersQueue.sync {
            let actualTriggers = pendingEventTriggers.filter { $0.date > earliestValidDate }
            pendingEventTriggers.removeAll()
            return actualTriggers
        }
        
        for trigger in triggers {
            Logger.log("inApp event trigger: \(trigger.eventTypeKey) replayed", eventType: .verbose)
            evaluateEventTrigger(eventTypeKey: trigger.eventTypeKey, parameters: trigger.parameters)
        }
    }
    
    @available(iOSApplicationExtension, unavailable)
    func setInAppMessagesPause(isPaused: Bool) {
        isPausedInApps = isPaused
        
        Self.onMain { [weak self] in
            guard let self else { return }
        
            if isPaused {
                self.cancelWaitingDeliveries(offeringAgainLater: true)
                return
            }
        
            let postponed = self.postponedCandidates
            self.postponedCandidates.removeAll()
            if self.inAppMessagesPauseBehaviour == .postponeInApps {
                self.pendingCandidates.append(contentsOf: postponed.filter(\.isDelivery))
                if let regular = Self.sortedByPriority(postponed.filter { !$0.isDelivery }).first {
                    self.pendingCandidates.append(regular)
                }
            }
            self.offerCancelledDeliveries()
            self.scheduleCandidateSelection()
        }
    }
    
    func endSession() {
        sessionService.sendEndSessionEventIfNeeded()
        sessionService.invalidateTimer()
        storage.clearOncePerSessionEvents()
        storage.clearNoLimitEvents()
        storage.clearEventsCache()
        storage.set(value: 0, forKey: StorageKeys.sessionDuration.rawValue)
    }
    
    func clearInApps() {
        inAppService.clearInApps()
        resetPresentationState()
    }
    
    private func resetPresentationState() {
        inAppPresenters = []
        contents = []
        pendingEventTriggersQueue.sync { pendingEventTriggers.removeAll() }
        Self.onMain { [weak self] in
            guard let self else { return }

            self.pendingCandidates.removeAll()
            self.postponedCandidates.removeAll()
            self.cancelledDeliveries.removeAll()
            if let render = self.currentRender, !render.isVisible {
                self.discardRender(render)
            }
            self.activeAttempt = nil
        }
    }
    
    func startSession() {
        sessionService.sendStartSessionEventIfNeeded()
        sessionService.sessionDurationTimer()
    }

    private func handleNewSessionStarted() {
        inAppService.reprocessInAppMessages()
    }

    func updateSessionConfiguration(
        previous: RetenoSessionConfiguration?,
        new configuration: RetenoSessionConfiguration
    ) {
        sessionService.reconfigure(previous: previous, new: configuration)
    }
    
    func setInAppMessagesPauseBehaviour(pauseBehaviour: PauseBehaviour) {
        inAppMessagesPauseBehaviour = pauseBehaviour
    }
    
    func checkSegments() {
        self.inAppService.checkAsyncRulesSegment()
    }
    
    private func inAppPresentersSelections() {
        sessionService.timeSpendInApp = { [weak self] time in
            guard let self = self else { return }

            for inAppPresenter in inAppPresenters {
                if inAppPresenter.isHasTimeCondition() {
                    inAppPresenter.updateTimeSpendInApp(time: time)
                }
            }
        }
    }
    
    private func isInAppWebViewController(parameters: [Event.Parameter]) -> Bool {
        parameters.first(where: { $0.name == ScreenClass })?.value == "InAppMessageWebViewController"
    }
    
    private static func onMain(_ work: @escaping () -> Void) {
        if Thread.isMainThread {
            work()
        } else {
            DispatchQueue.main.async(execute: work)
        }
    }
    
    // MARK: Subscribe on notifications
    
    @available(iOSApplicationExtension, unavailable)
    func subscribeOnNotifications() {
        InAppWebViewPool.shared.warmUp()
        configureServiceCallbacksIfNeeded()
        self.sessionService.subscribeOnNotifications()
        self.sessionService.onSessionStarted = { [weak self] in
            self?.handleNewSessionStarted()
        }
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleApplicationDidBecomeActiveNotification),
            name: Reteno.retenoDidBecomeActive,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleApplicationDidBecomeActiveNotification),
            name: UIApplication.didBecomeActiveNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleApplicationWillTerminateNotification(_:)),
            name: UIApplication.willTerminateNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleApplicationDidEnterBackgroundNotification(_:)),
            name: UIApplication.didEnterBackgroundNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleInAppIdentityConfirmedNotification(_:)),
            name: Reteno.inAppIdentityConfirmed,
            object: nil
        )
        inAppService.eventSender.flush()
    }
    
    @available(iOSApplicationExtension, unavailable)
    private func configureServiceCallbacksIfNeeded() {
        guard !areServiceCallbacksConfigured else { return }

        areServiceCallbacksConfigured = true
        inAppService.inAppContents = { [weak self] contents, showModels in
            Self.onMain {
                guard let self = self else { return }

                self.isAlreadySendRequest = false
                self.presentingInApp(contents: contents, showModels: showModels)
            }
        }
        inAppService.onFetchEnded = { [weak self] in
            Self.onMain { self?.isAlreadySendRequest = false }
        }
        inAppService.onStateCleared = { [weak self] in
            self?.resetPresentationState()
        }
    }
    
    private func fetchBaseHTML(completion: @escaping () -> Void = {}) {
        let currentPath = inAppRequestService.baseHTMLPath
        let lastFetchedPath: String? = storage.getValue(forKey: StorageKeys.lastBaseHTMLPath.rawValue)
        let isPathChanged = lastFetchedPath != currentPath
        
        if !isPathChanged,
           inAppRequestService.baseHTMLExists(),
           let lastFetchTimestamp: Double = storage.getValue(forKey: StorageKeys.lastBaseHTMLFetchDate.rawValue),
           lastFetchTimestamp > 0 {
            let elapsed = Date().timeIntervalSince1970 - lastFetchTimestamp
            if elapsed < Self.baseHTMLFetchThreshold {
                completion()
                return
            }
        }
        
        inAppRequestService.fetchBaseHTML { [weak self] result in
            switch result {
            case .success(let version):
                guard let self else {
                    completion()
                    return
                }
                
                let isVersionChanged = version != nil
                    && self.storage.getValue(forKey: StorageKeys.inAppMessageBaseHTMLVersion.rawValue) != version
                
                guard isPathChanged || isVersionChanged || !self.inAppRequestService.baseHTMLExists() else {
                    self.storage.set(value: Date().timeIntervalSince1970, forKey: StorageKeys.lastBaseHTMLFetchDate.rawValue)
                    self.storage.set(value: currentPath, forKey: StorageKeys.lastBaseHTMLPath.rawValue)
                    completion()
                    return
                }
                
                self.inAppRequestService.downloadBaseHTML { result in
                    switch result {
                    case .success:
                        if let version {
                            self.storage.set(value: version, forKey: StorageKeys.inAppMessageBaseHTMLVersion.rawValue)
                        } else {
                            self.storage.removeValue(forKey: StorageKeys.inAppMessageBaseHTMLVersion.rawValue)
                        }
                        self.storage.set(value: Date().timeIntervalSince1970, forKey: StorageKeys.lastBaseHTMLFetchDate.rawValue)
                        self.storage.set(value: currentPath, forKey: StorageKeys.lastBaseHTMLPath.rawValue)
                        
                    case .failure(let error):
                        ErrorLogger.shared.capture(error: error)
                    }
                    completion()
                }
                
            case .failure(let error):
                ErrorLogger.shared.capture(error: error)
                completion()
            }
        }
    }
    
    @available(iOSApplicationExtension, unavailable)
    func getInAppMessages() {
        Self.onMain { [weak self] in
            guard let self, !self.isAlreadySendRequest else { return }

            self.configureServiceCallbacksIfNeeded()
            self.cancelWaitingDeliveries(offeringAgainLater: false)

            switch self.inAppService.getInAppMessages() {
            case .started:
                self.isAlreadySendRequest = true

            case .registrationRequired(let identity):
                self.requestRegistrationIfNeeded(for: identity)
            }
        }
    }
        
    @available(iOSApplicationExtension, unavailable)
    private func requestRegistrationIfNeeded(for identity: InAppIdentity) {
        guard identity.isComplete,
              sdkStateHelper.isInitialized,
              registrationRequestedIdentities.insert(identity).inserted
        else { return }
        
        DeviceIdHelper.upsertCurrentDevice()
    }
    
    @available(iOSApplicationExtension, unavailable)
    private func presentingInApp(contents: [InAppContent], showModels: [InAppShowModel]) {
        self.contents = contents

        let listedKeys = Set(showModels.map { $0.message.presentationKey })
        inAppPresenters.removeAll {
            $0.model.message.isServerDelivery && !listedKeys.contains($0.model.message.presentationKey)
        }

        for showModel in showModels {
            let presenter: InAppMessagePresenter = .init(model: showModel, storage: storage) { [weak self] _, canDelete in
                self?.handleTriggered(showModel: showModel, canDelete: canDelete)
            }
            
            self.updateAllPresenters(newPresenter: presenter)
        }
        self.inAppPresentersSelections()
        self.drainPendingEventTriggers()
    }
    
    private func updateAllPresenters(newPresenter: InAppMessagePresenter) {
        let key = newPresenter.model.message.presentationKey
        self.inAppPresenters.removeAll(where: {
            let isExist = $0.model.message.presentationKey == key
            if isExist {
                Logger.log("inApp \(key) deleted", eventType: .verbose)
            }
            return isExist
        })
        self.inAppPresenters.append(newPresenter)
        Logger.log("inApp \(key) added", eventType: .verbose)
    }
    
    // MARK: Picking a message
    
    @available(iOSApplicationExtension, unavailable)
    private func handleTriggered(showModel: InAppShowModel, canDelete: Bool) {
        Self.onMain { [weak self] in
            guard let self else { return }

            self.candidatesCount += 1
            let candidate = Candidate(
                showModel: showModel,
                canDelete: canDelete,
                order: self.candidatesCount,
                rulesFingerprint: showModel.message.isServerDelivery ? showModel.message.rulesFingerprint : ""
            )

            guard !self.isPausedInApps else {
                self.postpone(candidate)
                return
            }
            
            Self.add(candidate, to: &self.pendingCandidates)
            self.scheduleCandidateSelection()
        }
    }
        
    private func postpone(_ candidate: Candidate) {
        guard candidate.isDelivery || content(for: candidate).isSome else { return }
        
        Self.add(candidate, to: &postponedCandidates)
    }
    
    private static func add(_ candidate: Candidate, to candidates: inout [Candidate]) {
        guard !candidates.contains(where: { $0.message.presentationKey == candidate.message.presentationKey }) else { return }
        
        candidates.append(candidate)
    }

    private func content(for candidate: Candidate) -> InAppContent? {
        contents.first { $0.messageInstanceId == candidate.message.messageInstanceId && $0.iid == nil }
    }
            
    private static func sortedByPriority(_ candidates: [Candidate]) -> [Candidate] {
        candidates.sorted { lhs, rhs in
            if lhs.showModel.outranks(rhs.showModel) { return true }
            if rhs.showModel.outranks(lhs.showModel) { return false }
            
            return lhs.order < rhs.order
        }
    }

    @available(iOSApplicationExtension, unavailable)
    private func scheduleCandidateSelection() {
        guard !isCandidateSelectionScheduled else { return }

        isCandidateSelectionScheduled = true
        DispatchQueue.main.async { [weak self] in
            self?.isCandidateSelectionScheduled = false
            self?.selectNextCandidate()
        }
    }
    
    @available(iOSApplicationExtension, unavailable)
    private func selectNextCandidate() {
        guard isAlreadyFetchBaseFile else { return }
        guard activeAttempt.isNone else { return }
                    
        guard !isPausedInApps else {
            pendingCandidates.forEach(postpone)
            pendingCandidates.removeAll()
            return
        }
        
        guard !isMessageOnScreen else {
            pendingCandidates.removeAll()
            return
        }
        
        let sorted = Self.sortedByPriority(pendingCandidates)
        guard let candidate = sorted.first else { return }

        pendingCandidates = Array(sorted.dropFirst())
        if candidate.isDelivery {
            startDeliveryAttempt(candidate)
        } else {
            startRegularAttempt(candidate)
        }
    }
        
    @available(iOSApplicationExtension, unavailable)
    private func startRegularAttempt(_ candidate: Candidate) {
        guard let content = content(for: candidate) else {
            selectNextCandidate()
            return
        }

        let segment = candidate.message.displayRules.async.segment
        guard segment.enabled, let segmentId = segment.segmentId else {
            presentRegular(candidate, content: content)
            return
        }

        let attempt = SelectionAttempt(candidate: candidate, identity: nil)
        activeAttempt = attempt
        inAppService.checkAsyncRulesSegment(id: segmentId) { [weak self] checks in
            Self.onMain {
                guard let self, self.activeAttempt === attempt else { return }

                self.activeAttempt = nil
                if checks.contains(where: { $0.segmentId == segmentId && $0.checkResult }) {
                    self.presentRegular(candidate, content: content)
                } else {
                    self.selectNextCandidate()
                }
            }
        }
    }
    
    @available(iOSApplicationExtension, unavailable)
    private func presentRegular(_ candidate: Candidate, content: InAppContent) {
        pendingCandidates.removeAll()
        guard !isMessageOnScreen else { return }

        Reteno.inAppStatusHander?(.inAppShouldBeDisplayed)
        setupWebView(with: content, candidate: candidate)
    }
        
    @available(iOSApplicationExtension, unavailable)
    private func startDeliveryAttempt(_ candidate: Candidate) {
        guard let identity = inAppService.stateIdentity else {
            selectNextCandidate()
            return
        }

        let attempt = SelectionAttempt(candidate: candidate, identity: identity)
        activeAttempt = attempt

        guard isDeliveryAvailable(attempt, stage: "before loading") else {
            finishAttempt(attempt, selectingNext: true)
            return
        }

        let segment = candidate.message.displayRules.async.segment
        guard segment.enabled, let segmentId = segment.segmentId else {
            loadDeliveryContent(attempt)
            return
        }

        inAppService.checkAsyncRulesSegment(id: segmentId) { [weak self] checks in
            Self.onMain {
                guard let self, self.activeAttempt === attempt else { return }

                if checks.contains(where: { $0.segmentId == segmentId && $0.checkResult }) {
                    self.loadDeliveryContent(attempt)
                } else {
                    self.finishAttempt(attempt, selectingNext: true)
                }
            }
        }
    }
    
    @available(iOSApplicationExtension, unavailable)
    private func loadDeliveryContent(_ attempt: SelectionAttempt) {
        let candidate = attempt.candidate
        inAppService.fetchDeliveryContent(for: candidate.message) { [weak self] result in
            Self.onMain {
                guard let self, self.activeAttempt === attempt else { return }

                switch result {
                case .content(let content):
                    guard self.isDeliveryAvailable(attempt, stage: "content loaded"), !self.isMessageOnScreen else {
                        self.finishAttempt(attempt, selectingNext: true)
                        return
                    }

                    Reteno.inAppStatusHander?(.inAppShouldBeDisplayed)
                    if !self.setupWebView(with: content, candidate: candidate, deliveryAttempt: attempt) {
                        self.finishAttempt(attempt, selectingNext: false)
                    }

                case .unavailable:
                    Logger.log("inApp delivery \(candidate.message.iid ?? "") is no longer available", eventType: .verbose)
                    self.removePresenter(for: candidate)
                    self.finishAttempt(attempt, selectingNext: true)

                case .failed(let error):
                    Logger.log("inApp delivery content failed: \(error.localizedDescription)", eventType: .error)
                    self.finishAttempt(attempt, selectingNext: true)
                }
            }
        }
    }

    private func isDeliveryAvailable(_ attempt: SelectionAttempt, stage: String, ignoresUsedMarker: Bool = false) -> Bool {
        let message = attempt.candidate.message
        let reason = attempt.identity == inAppService.stateIdentity
            ? inAppService.deliveryUnavailableReason(
                for: message,
                rulesFingerprint: attempt.candidate.rulesFingerprint,
                ignoresUsedMarker: ignoresUsedMarker
            )
            : .identityChanged

        guard let reason else { return true }

        Logger.log("inApp delivery \(message.iid ?? "") not shown (\(stage)): \(reason.rawValue)", eventType: .verbose)
        switch reason {
        case .used, .expired, .missingExpiry, .unsupportedRules:
            removePresenter(for: attempt.candidate)

        case .identityChanged, .outOfSchedule, .rulesChanged:
            break
        }

        return false
    }

    @available(iOSApplicationExtension, unavailable)
    private func finishAttempt(_ attempt: SelectionAttempt, selectingNext: Bool) {
        guard activeAttempt === attempt else { return }

        activeAttempt = nil
        if selectingNext {
            selectNextCandidate()
        } else {
            pendingCandidates.removeAll()
        }
    }

    /// A failed message with a time rule would otherwise be rendered again on every tick.
    private func stopRepeating(_ candidate: Candidate?) {
        guard let candidate, !candidate.isDelivery, !candidate.showModel.hasEventCondition else { return }
        
        removePresenter(for: candidate)
    }
    
    private func removePresenter(for candidate: Candidate) {
        let key = candidate.message.presentationKey
        inAppPresenters.removeAll { $0.model.message.presentationKey == key }
    }

    @available(iOSApplicationExtension, unavailable)
    private func cancelWaitingDeliveries(offeringAgainLater: Bool) {
        var cancelled = pendingCandidates.filter(\.isDelivery)
        pendingCandidates.removeAll { $0.isDelivery }
        if !offeringAgainLater {
            postponedCandidates.removeAll { $0.isDelivery }
            cancelledDeliveries.removeAll()
        }

        defer {
            if offeringAgainLater {
                let keys = Set(cancelledDeliveries.map(\.message.presentationKey))
                cancelledDeliveries += cancelled.filter { !keys.contains($0.message.presentationKey) }
            }
        }

        guard let attempt = activeAttempt, attempt.candidate.isDelivery else { return }

        Logger.log("inApp delivery \(attempt.candidate.message.iid ?? "") cancelled before it was shown", eventType: .verbose)
        cancelled.append(attempt.candidate)
        activeAttempt = nil
        if let render = currentRender, render.deliveryAttempt === attempt, !render.isVisible {
            discardRender(render)
        }
        scheduleCandidateSelection()
    }

    private func offerCancelledDeliveries() {
        guard cancelledDeliveries.isNotEmpty else { return }

        if isPausedInApps {
            postponedCandidates.append(contentsOf: cancelledDeliveries)
        } else {
            pendingCandidates.append(contentsOf: cancelledDeliveries)
        }
        cancelledDeliveries.removeAll()
    }

    // MARK: Rendering

    @available(iOSApplicationExtension, unavailable)
    @discardableResult
    private func setupWebView(
        with message: InApp,
        isPushInApp: Bool = false,
        candidate: Candidate? = nil,
        deliveryAttempt: SelectionAttempt? = nil
    ) -> Bool {
        if isPushInApp {
            interruptCurrentMessage()
        }
        guard slideUpVC.isNone && window.isNone && currentRender.isNone else { return false }

        let interactionId: String? = deliveryAttempt?.candidate.message.iid
            ?? (message is InAppContent ? UUID().uuidString : nil)
        let render = RenderSession(
            message: message,
            interactionId: interactionId,
            identity: deliveryAttempt?.identity ?? inAppService.stateIdentity,
            candidate: candidate,
            deliveryAttempt: deliveryAttempt
        )
currentRender = render

        if message.layoutType == .slideUp || message.layoutType == .bottomBar {
            let viewController = SlideUpMessageViewController(inApp: message, delegate: self)
            render.viewController = viewController
            slideUpVC = viewController
        } else {
            let viewController = InAppMessageWebViewController(with: message, delegate: self)
            render.viewController = viewController
            self.window = UIWindow()
        }

        return true
    }

    private func interruptCurrentMessage() {
        activeAttempt = nil
        if let render = currentRender {
            endRender(render)
            render.viewController?.tearDown()
        }
        if window.isSome {
            dismissInAppMessage(animated: false)
        } else if slideUpVC.isSome {
            dismissSlideUp(animated: false)
        }
    }

    private func endRender(_ render: RenderSession?) {
        guard let render else { return }

        if currentRender === render {
            currentRender = nil
        }
        if let attempt = render.deliveryAttempt, activeAttempt === attempt {
            activeAttempt = nil
        }
    }

    private func discardRender(_ render: RenderSession) {
        endRender(render)
        render.viewController?.tearDown()
        if let slideUpVC, render.viewController === slideUpVC {
            dismissSlideUp(animated: false)
        } else if window.isSome {
            dismissInAppMessage(animated: false)
        }
    }

    private func presentInAppMessage(
        animated: Bool = true,
        in viewController: UIViewController,
        render: RenderSession,
        onVisible: @escaping (Bool) -> Void
    ) {
        // window for new In-app message
        var window: UIWindow?
        
        func completion() {
            guard currentRender === render else {
                window?.isHidden = true
                return
            }
        
            // Check if some in-app is being already presented
            if self.window.isSome {
                dismissInAppMessage(animated: false)
            }
            self.window = window
            onVisible(window.isSome)
        }
        
        if #available(iOS 13.0, *) {
            application?.connectedScenes.forEach {
                guard $0.activationState == .foregroundActive, let windowScene = $0 as? UIWindowScene else { return }
                
                window = UIWindow(frame: windowScene.coordinateSpace.bounds)
                window?.windowScene = windowScene
            }
        } else {
            window = UIWindow(frame: CGRect(origin: .zero, size: UIScreen.main.bounds.size))
        }
        window?.alpha = 0.0
        window?.backgroundColor = .clear
        window?.windowLevel = .normal
        window?.rootViewController = viewController
        window?.isHidden = false
        if window.isNone {
            ErrorLogger.shared.captureWarningEvent(message: "Couldn't resolve window to present InApp")
        }
        
        if animated {
            UIView.animate(
                withDuration: 0.25,
                animations: { window?.alpha = 1.0 },
                completion: { _ in completion() }
            )
        } else {
            window?.alpha = 1.0
            completion()
        }
    }
    
    @available(iOSApplicationExtension, unavailable)
    private func presentSlideUpMessage(_ inApp: InApp,
                                       in viewController: UIViewController,
                                       height: CGFloat,
                                       animated: Bool = true,
                                       onVisible: @escaping (Bool) -> Void) {
        guard let rootVC = UIApplication.shared.keyWindow?.rootViewController,
              rootVC.presentedViewController.isNone,
              let slideUpVC = viewController as? SlideUpMessageViewController
        else {
            onVisible(false)
            return
        }

        switch inApp.layoutType {
        case .bottomBar:
            slideUpTransitioningDelegate = SlideUpTransitioningDelegate(slidePosition: .bottom)
            slideUpVC.setupBottomBar(height: height)
        case .slideUp:
            slideUpTransitioningDelegate = SlideUpTransitioningDelegate(slidePosition: inApp.layoutParams?.position ?? .top)
            slideUpVC.setWebViewLayout(position: inApp.layoutParams?.position ?? .top, height: height)
        default: break
        }
        slideUpVC.modalPresentationStyle = .custom
        slideUpVC.transitioningDelegate = slideUpTransitioningDelegate
        rootVC.present(slideUpVC, animated: true) {
            onVisible(true)
        }
    }
    
    private func dismissInAppMessage(action: InAppMessageAction? = nil, animated: Bool = true) {
        let closingWindow = window
        
        func hide() {
            closingWindow?.isHidden = true
            if window === closingWindow {
                window = nil
            }
            if let action = action {
                Reteno.inAppStatusHander?(.inAppIsClosed(action: action))
            }
        }
        
        if animated {
            UIView.animate(
                withDuration: 0.25,
                animations: { closingWindow?.alpha = 0.0 },
                completion: { _ in hide() }
            )
        } else {
            hide()
        }
    }
    
    private func dismissSlideUp(animated: Bool = true,
                                swipeDirection: UISwipeGestureRecognizer.Direction = .left,
                                action: InAppMessageAction? = nil) {
        if let vc = slideUpVC {
            slideUpTransitioningDelegate?.swipeDirection = swipeDirection
            vc.dismiss(animated: animated) {
                if let action {
                    Reteno.inAppStatusHander?(.inAppIsClosed(action: action))
                }
            }
            slideUpVC = nil
        }
    }
    
    private func closeMessage(
        _ render: RenderSession,
        action: InAppMessageAction,
        swipeDirection: UISwipeGestureRecognizer.Direction
    ) {
        endRender(render)
        releaseClosedRender()
        closedRender = render
        render.viewController?.suspendMedia()
        
        if render.message.layoutType == .slideUp || render.message.layoutType == .bottomBar {
            dismissSlideUp(swipeDirection: swipeDirection, action: action)
        } else {
            dismissInAppMessage(action: action)
        }
    }
    
    private func releaseClosedRender() {
        closedRender?.viewController?.tearDown()
        closedRender = nil
    }
    
    // MARK: Processing InApps
    
    private func processingInApp(showModel: InAppShowModel, canDelete: Bool) {
        let key = showModel.message.presentationKey
    
        // Frequency storage is keyed by `messageId`, which a delivery shares with the regular message.
        guard !showModel.message.isServerDelivery else {
            self.inAppPresenters.removeAll(where: { $0.model.message.presentationKey == key })
            return
        }

        if canDelete || showModel.frequency == .oncePerApp || showModel.frequency == .oncePerSession {
            self.inAppPresenters.removeAll(where: { $0.model.message.presentationKey == key })
        }
        if showModel.frequency == .oncePerApp {
            self.storage.addOnlyOnceDisplayedId(id: showModel.message.messageId)
        } else if showModel.frequency == .oncePerSession {
            self.storage.addOncePerSessionDisplayedId(id: showModel.message.messageId)
        } else if showModel.frequency == .minInterval {
            self.storage.addMinIntervalInApps(id: showModel.message.messageId)
        } else if showModel.frequency == .timesPerTimeUnit {
            self.storage.addTimePerTimeUnitInApps(id: showModel.message.messageId)
        } else if showModel.frequency == .noLimit, !showModel.hasEventCondition {
            self.storage.addNoLimitDisplayedId(id: showModel.message.messageId)
        }
    }
    
    // MARK: Handle interaction
    
    private func handleInteraction(messageId: String, action: NotificationStatus.Action) {
        let status = NotificationStatus(interactionId: messageId, status: .clicked, date: Date(), action: action)
        storage.addNotificationStatus(status)
        scheduler.forcePushEvents()
    }
    
    private func report(
        _ status: NewInteractionStatus,
        message: InApp,
        render: RenderSession?,
        description: String? = nil,
        action: NewInteraction.Action? = nil
    ) {
        if let render, let attempt = render.deliveryAttempt, let identity = attempt.identity, let iid = render.interactionId {
            inAppService.recordDeliveryEvent(
                iid: iid,
                messageInstanceId: attempt.candidate.message.messageInstanceId,
                identity: identity,
                status: status,
                description: description,
                action: action
            )
            if status != .clicked {
                render.hasMarkedDeliveryUsed = true
            }
        } else if status == .clicked, let content = message as? InAppContent,
                  let render, let identity = render.identity, let iid = render.interactionId {
            inAppService.recordEvent(
                iid: iid,
                messageInstanceId: content.messageInstanceId,
                isServerAssigned: false,
                identity: identity,
                status: status,
                action: action
            )
        } else if message is InAppContent {
            inAppService.sendInteraction(
                with: message,
                interactionId: render?.interactionId ?? UUID().uuidString,
                status: status,
                description: description,
                action: action
            )
        } else if status == .clicked, let action {
            handleInteraction(
                messageId: message.id,
                action: .init(type: action.type, targetComponentId: action.targetComponentId, url: action.url)
            )
        }
    }
    
    // MARK: Handle notifications
    
    @available(iOSApplicationExtension, unavailable)
    @objc
    private func handleApplicationDidBecomeActiveNotification(_ notification: Notification) {
        guard sdkStateHelper.isInitialized else { return }
        
        application = notification.object as? UIApplication
        inAppService.eventSender.flush()
        Self.onMain { [weak self] in
            guard let self else { return }
            
            self.presentPostponedRender()
            
            guard self.cancelledDeliveries.isNotEmpty else { return }
            
            self.offerCancelledDeliveries()
            self.scheduleCandidateSelection()
        }
        
        DispatchQueue.global().async { [weak self] in
            self?.fetchBaseHTML { [weak self] in
                DispatchQueue.main.async { [weak self] in
                    self?.handleBaseHTMLReady()
                }
            }
        }
    }
    
    @available(iOSApplicationExtension, unavailable)
    private func handleBaseHTMLReady() {
        isAlreadyFetchBaseFile = true
        if let currentInAppMessage {
            setupWebView(with: currentInAppMessage)
            self.currentInAppMessage = nil
        }
        drainPendingEventTriggers()
        scheduleCandidateSelection()
    }
    
    @available(iOSApplicationExtension, unavailable)
    private func presentPostponedRender() {
        guard let render = currentRender,
              let readyMessage = render.postponedReadyMessage,
              let viewController = render.viewController
        else { return }
        
        render.postponedReadyMessage = nil
        rendererDidLoad(render, viewController: viewController, scriptMessage: readyMessage)
    }
    
    @objc
    private func handleApplicationWillTerminateNotification(_ notification: Notification) {
        application = notification.object as? UIApplication
    }
    
    @available(iOSApplicationExtension, unavailable)
    @objc
    private func handleApplicationDidEnterBackgroundNotification(_ notification: Notification) {
        application = notification.object as? UIApplication
        Self.onMain { [weak self] in
            self?.cancelWaitingDeliveries(offeringAgainLater: true)
        }
    }

    @available(iOSApplicationExtension, unavailable)
    @objc
    private func handleInAppIdentityConfirmedNotification(_ notification: Notification) {
        getInAppMessages()
    }
}

// MARK: InAppScriptMessageHandler

@available(iOSApplicationExtension, unavailable)
extension InAppMessages: InAppScriptMessageHandler {
    
    private func render(of viewController: InAppMessageWebViewController) -> RenderSession? {
        [currentRender, closedRender].compactMap { $0 }.first { $0.viewController === viewController }
    }

    func inAppMessageWebViewController(
        _ viewController: InAppMessageWebViewController,
        didReceive scriptMessage: InAppScriptMessage,
        in message: InApp
    ) {
        guard let render = render(of: viewController) else {
            viewController.tearDown()
            return
        }
        
        // Anything else from a closed message would report FAILED for it or touch the next one.
        let isClosed = render !== currentRender
        guard !isClosed || scriptMessage.type == .click || scriptMessage.type == .openURL else { return }
        
        switch scriptMessage.type {
        case .completedLoading:
            rendererDidLoad(render, viewController: viewController, scriptMessage: scriptMessage)
            
        case .failedLoading, .runtimeError:
            Reteno.inAppStatusHander?(.inAppReceivedError(error: "Failed loading in-app"))
            let reason = (scriptMessage.payload as? InAppScriptMessageErrorPayload)?.reason
            if let reason {
                Logger.log("Failed loading in-app script: \(reason)", eventType: .error)
                inAppRequestService.sendScriptEvent(
                    messageId: message.id,
                    data: ["type": scriptMessage.type.rawValue, "payload": ["reason": reason]]
                )
            }
            handleRendererFailure(
                message: message,
                render: render,
                description: "Failed loading in-app script: \(reason ?? scriptMessage.type.rawValue)"
            )
            
        case .close:
            let action: InAppMessageAction = .init(isCloseButtonClicked: true)
            Reteno.inAppStatusHander?(.inAppShouldBeClosed(action: action))
            closeMessage(
                render,
                action: action,
                swipeDirection: (scriptMessage.payload as? DismissSlideUpPayload)?.swipeDirection ?? .left
            )
            
        case .openURL:
            let payload = scriptMessage.payload as? InAppScriptMessageURLPayload
            report(
                .clicked,
                message: message,
                render: render,
                action: .init(
                    type: scriptMessage.type.rawValue,
                    targetComponentId: payload?.targetComponentId,
                    url: payload?.urlString
                )
            )
            openLink(payload)
            
        case .click:
            let payload = scriptMessage.payload as? InAppScriptMessageComponentPayload
            report(
                .clicked,
                message: message,
                render: render,
                action: .init(type: scriptMessage.type.rawValue, targetComponentId: payload?.targetComponentId)
            )

        case .unknown:
            Logger.log("Received unknown script message", eventType: .warning)
            report(.failed, message: message, render: render, description: "Received unknown script message")
        }
    }
    
    func inAppMessageWebViewController(
        _ viewController: InAppMessageWebViewController,
        didFailWith description: String,
        in message: InApp
    ) {
        guard let render = render(of: viewController), render === currentRender else { return }
        
        Reteno.inAppStatusHander?(.inAppReceivedError(error: description))
        handleRendererFailure(message: message, render: render, description: description)
    }
    
    private func openLink(_ payload: InAppScriptMessageURLPayload?) {
        let urlString = payload?.urlString?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !urlString.isEmpty || payload?.customData?.isEmpty == false else { return }
        
        DeepLinksProcessor.processLinks(
            wrappedUrl: nil,
            rawURL: urlString.isEmpty ? nil : URL(string: urlString),
            customData: payload?.customData,
            isInAppMessageLink: true
        )
    }

    private func rendererDidLoad(
        _ render: RenderSession,
        viewController: InAppMessageWebViewController,
        scriptMessage: InAppScriptMessage
    ) {
        if let application, application.applicationState != .active {
            render.postponedReadyMessage = scriptMessage
            return
        }
        
        if let attempt = render.deliveryAttempt {
            guard activeAttempt === attempt,
                  isDeliveryAvailable(attempt, stage: "renderer ready", ignoresUsedMarker: render.hasMarkedDeliveryUsed)
            else {
                discardRender(render)
                selectNextCandidate()
                return
            }
        }

        let onVisible: (Bool) -> Void = { [weak self] isShown in
            self?.renderDidBecomeVisible(render, isShown: isShown)
        }
        let message = render.message
        if let slideUpVC = viewController as? SlideUpMessageViewController,
           let payload = scriptMessage.payload as? SlideAppContentHeightPayload,
           message.layoutType == .slideUp || message.layoutType == .bottomBar {
            presentSlideUpMessage(message, in: slideUpVC, height: payload.contentHeight, animated: true, onVisible: onVisible)
        } else {
            presentInAppMessage(in: viewController, render: render, onVisible: onVisible)
        }
        Reteno.inAppStatusHander?(.inAppIsDisplayed)
    }

    private func renderDidBecomeVisible(_ render: RenderSession, isShown: Bool) {
        guard currentRender === render else { return }

        guard isShown else {
            discardRender(render)
            stopRepeating(render.candidate)
            if render.deliveryAttempt.isSome {
                selectNextCandidate()
            }
            return
        }

        render.isVisible = true
        releaseClosedRender()
        guard let attempt = render.deliveryAttempt else {
            if render.message is InAppContent {
                report(.opened, message: render.message, render: render)
            }
            if let candidate = render.candidate {
                processingInApp(showModel: candidate.showModel, canDelete: candidate.canDelete)
            }
            return
        }

        guard activeAttempt === attempt,
              isDeliveryAvailable(attempt, stage: "visible", ignoresUsedMarker: render.hasMarkedDeliveryUsed)
        else {
            discardRender(render)
            pendingCandidates.removeAll()
            return
        }

        if !render.hasMarkedDeliveryUsed {
            report(.opened, message: render.message, render: render)
        }
        processingInApp(showModel: attempt.candidate.showModel, canDelete: attempt.candidate.canDelete)
        activeAttempt = nil
        pendingCandidates.removeAll()
    }

    private func handleRendererFailure(message: InApp, render: RenderSession, description: String) {
        report(.failed, message: message, render: render, description: description)
        
        guard !render.isVisible || render.viewController?.isRendererTerminated == true else { return }
        
        discardRender(render)
        stopRepeating(render.candidate)
if render.deliveryAttempt.isSome {
            selectNextCandidate()
        }
    }
    
}
