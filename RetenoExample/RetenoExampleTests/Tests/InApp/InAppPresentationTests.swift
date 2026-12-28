//
//  InAppPresentationTests.swift
//  RetenoExampleTests
//

import XCTest
import OHHTTPStubs
@testable import Reteno

/// Drives the presentation flow with a real page, then sends it the messages a tapped button would.
final class InAppPresentationTests: XCTestCase {
    
    private let suiteName = "unit_tests_in_app_presentation"
    private let identity = InAppIdentity(apiKey: "key", deviceId: "device-a", externalUserId: "user-a")
    private var userDefaults: UserDefaults!
    private var storage: KeyValueStorage!
    private var store: InAppDeliveryStore!
    private var sut: InAppMessages!
    private var wasInitialized = false
    private var savedBaseHTML: Data?
    private var isBaseHTMLAvailable = true
    /// Stand-in for the base HTML: ready when the model has a list of views, failed otherwise.
    private let baseHTML = """
    <body><script>
    window.documentModel = ${documentModel};
    window.personalisation = ${personalisation};
    const ready = Array.isArray(window.documentModel.views);
    window.webkit.messageHandlers.retenoHandler.postMessage(JSON.stringify(
      ready ? {type: "WIDGET_INIT_SUCCESS", payload: {}} : {type: "WIDGET_INIT_FAILED", payload: {reason: "no views"}}
    ));
    </script></body>
    """
    /// OPENED and FAILED posted for regular messages and deliveries.
    private var posted: [[String: Any]] = []
    private var closedCount = 0
    private var links: [String?] = []
    
    override func setUpWithError() throws {
        userDefaults = UserDefaults(suiteName: suiteName)
        userDefaults.removePersistentDomain(forName: suiteName)
        storage = KeyValueStorage(storage: userDefaults)
        storage.setInAppIdentity(identity, forKey: .inAppConfirmedIdentity)
        store = InAppDeliveryStore(storage: storage)
        savedBaseHTML = try? Data(contentsOf: baseHTMLURL)
        removeBaseHTML()
        wasInitialized = Reteno.sdkStateHelper.isInitialized
        Reteno.sdkStateHelper.set(isInitialized: true)
        Reteno.inAppStatusHander = { [unowned self] in
            if case .inAppIsClosed = $0 { self.closedCount += 1 }
        }
        Reteno.linkHandler = { [unowned self] in self.links.append($0.url?.absoluteString) }
        
        stub(condition: { _ in true }) { _ in HTTPStubsResponse(data: Data(), statusCode: 503, headers: nil) }
        stub(condition: isHost("test.host") && pathEndsWith("v1/interaction")) { [unowned self] request in
            let body = request.ohhttpStubs_httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            DispatchQueue.main.async { self.posted.append(body ?? [:]) }
            return HTTPStubsResponse(data: Data(), statusCode: 200, headers: nil)
        }
        
        stub(condition: pathEndsWith("in-app/base.latest.html")) { [unowned self] _ in
            HTTPStubsResponse(data: Data(self.baseHTML.utf8), statusCode: self.isBaseHTMLAvailable ? 200 : 403, headers: nil)
        }
        
        let requestService = MobileRequestService(requestManager: .stub)
        let identity = self.identity
        let service = InAppService(
            requestService: requestService,
            storage: storage,
            identityProvider: { identity },
            deliveryStore: store,
            eventSender: InAppDeliveryEventSender(
                store: store,
                requestServiceProvider: { _ in MobileRequestService(requestManager: .stub) },
                clickServiceProvider: { _ in SendingServices(requestManager: .stub) }
            )
        )
        sut = InAppMessages(
            mobileRequestService: requestService,
            inAppRequestService: InAppRequestService(requestManager: .stub),
            storage: storage,
            scheduler: EventsSenderScheduler(
                mobileRequestService: requestService,
                storage: storage,
                sendingService: SendingServices(requestManager: .stub)
            ),
            sessionService: SessionService(),
            inAppService: service
        )
        sut.subscribeOnNotifications()
    }
    
    override func tearDown() {
        sut.clearInApps()
        sut = nil
        shownPage?.view.window?.isHidden = true
        Reteno.inAppStatusHander = nil
        Reteno.linkHandler = nil
        Reteno.sdkStateHelper.set(isInitialized: wasInitialized)
        HTTPStubs.removeAllStubs()
        userDefaults.removePersistentDomain(forName: suiteName)
        removeBaseHTML()
        try? savedBaseHTML?.write(to: baseHTMLURL)
    }
    
    // MARK: Tests
    
    func test_clickAndLink_areRecordedAndLeaveMessageOnScreen() throws {
        let page = try showRegular()
        
        send(.click, component("button"), from: page)
        send(.openURL, link("https://example.com"), from: page)
        settle()
        
        XCTAssertNotNil(shownPage)
        XCTAssertEqual(closedCount, 0)
        XCTAssertEqual(links, ["https://example.com"])
        XCTAssertEqual(clicks.map { $0.action?.type }, ["CLICK", "OPEN_URL"], "every message is recorded")
        XCTAssertEqual(clicks.map { $0.action?.url }, [nil, "https://example.com"])
        XCTAssertEqual(Set(clicks.map(\.id)), [try XCTUnwrap(posted.first?["iid"] as? String)], "clicks and OPENED share the IID")
    }
    
    func test_linkAfterClose_isStillHandled_andFailureIsNot() throws {
        let page = try showRegular()
        
        send(.click, component("button"), from: page)
        send(.close, nil, from: page)
        send(.openURL, link("https://example.com"), from: page)
        send(.runtimeError, InAppScriptMessageErrorPayload(reason: "late"), from: page)
        send(.close, nil, from: page)
        settle()
        
        XCTAssertNil(shownPage)
        XCTAssertEqual(closedCount, 1)
        XCTAssertEqual(links, ["https://example.com"])
        XCTAssertEqual(clicks.map { $0.action?.type }, ["CLICK", "OPEN_URL"])
        XCTAssertEqual(posted.map { $0["status"] as? String }, ["OPENED"])
    }
    
    func test_closeOnly_recordsNoClick() throws {
        let page = try showRegular()
        
        send(.close, nil, from: page)
        settle()
        
        XCTAssertEqual(closedCount, 1)
        XCTAssertTrue(clicks.isEmpty)
    }
    
    func test_blankLink_isRecordedButNotOpened() throws {
        let page = try showRegular()
        
        send(.openURL, link(" "), from: page)
        
        XCTAssertEqual(clicks.count, 1)
        XCTAssertTrue(links.isEmpty)
    }
    
    func test_regularShow_isCountedOnPresentation() throws {
        _ = try showRegular()
        
        XCTAssertEqual(storage.getOnlyOnceDisplayedInAppIds(), [1])
        XCTAssertEqual(posted.map { $0["status"] as? String }, ["OPENED"])
        XCTAssertNil(posted.first?["serverAssignedIid"])
    }
    
    func test_failedRender_isReportedAndNotCountedAsShow() throws {
        start(messages: [DeliveryJSON.regular(messageId: 1, instanceId: 11)], contents: [content(instanceId: 11, model: ["views": 1])])
        
        waitUntil("FAILED") { !self.posted.isEmpty }
        
        XCTAssertEqual(posted.map { $0["status"] as? String }, ["FAILED"])
        XCTAssertTrue(storage.getOnlyOnceDisplayedInAppIds().isEmpty)
        XCTAssertNil(shownPage)
    }
    
    func test_delivery_isShownFirst_andOpenedWithServerIid() throws {
        start(
            messages: [
                DeliveryJSON.regular(messageId: 9, instanceId: 11),
                DeliveryJSON.delivery(iid: "iid-1", messageId: 1, instanceId: 22)
            ],
            contents: [try validContent(instanceId: 11), try validContent(instanceId: 22, iid: "iid-1")]
        )
        waitUntil("OPENED") { !self.posted.isEmpty }
        let page = try XCTUnwrap(shownPage)
        
        send(.click, component("button"), from: page)
        
        XCTAssertEqual(posted.first?["iid"] as? String, "iid-1")
        XCTAssertEqual(posted.first?["serverAssignedIid"] as? Bool, true)
        XCTAssertEqual(clicks.map(\.id), ["iid-1"])
        XCTAssertTrue(store.isUsed("iid-1", for: identity))
        XCTAssertTrue(storage.getOnlyOnceDisplayedInAppIds().isEmpty, "a delivery doesn't use up the frequency of its message")
    }
    
    func test_failedDownload_deliveryIsShownWithBundledPage() throws {
        isBaseHTMLAvailable = false
        start(
            messages: [DeliveryJSON.delivery(iid: "iid-1", messageId: 1, instanceId: 22)],
            contents: [try validContent(instanceId: 22, iid: "iid-1")]
        )
        waitUntil("OPENED") { !self.posted.isEmpty }
        
        XCTAssertFalse(FileStorage.shared.baseHTMLExists())
        XCTAssertNotNil(shownPage)
        XCTAssertEqual(posted.first?["iid"] as? String, "iid-1")
        XCTAssertEqual(posted.first?["status"] as? String, "OPENED")
    }
    
    func test_missingBaseHTML_isDownloadedAgainWithinTheCheckInterval() throws {
        storage.set(value: Date().timeIntervalSince1970, forKey: StorageKeys.lastBaseHTMLFetchDate.rawValue)
        storage.set(value: InAppRequestService(requestManager: .stub).baseHTMLPath, forKey: StorageKeys.lastBaseHTMLPath.rawValue)
        
        _ = try showRegular()
        
        XCTAssertTrue(FileStorage.shared.baseHTMLExists())
    }
    
    // MARK: Helpers
    
    private var baseHTMLURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("index.html")
    }
    
    private func removeBaseHTML() {
        try? FileManager.default.removeItem(at: baseHTMLURL)
        FileStorage.shared.invalidateBaseHtmlCache()
    }
    
    private func activate() {
        NotificationCenter.default.post(name: Reteno.retenoDidBecomeActive, object: UIApplication.shared)
    }
    
    private func showRegular() throws -> InAppMessageWebViewController {
        start(messages: [DeliveryJSON.regular(messageId: 1, instanceId: 11)], contents: [try validContent(instanceId: 11)])
        waitUntil("OPENED") { !self.posted.isEmpty }
        
        return try XCTUnwrap(shownPage)
    }
    
    private func start(messages: [[String: Any]], contents: [[String: Any]]) {
        stub(condition: pathEndsWith("v1/inapp/messages")) { _ in
            HTTPStubsResponse(data: DeliveryJSON.data(["messages": messages]), statusCode: 200, headers: nil)
        }
        stub(condition: pathEndsWith("v1/inapp/contents/request")) { _ in
            HTTPStubsResponse(data: DeliveryJSON.data(["contents": contents]), statusCode: 200, headers: nil)
        }
        activate()
        sut.getInAppMessages()
    }
    
    private func validContent(instanceId: Int, iid: String? = nil) throws -> [String: Any] {
        let path = try XCTUnwrap(OHPathForFile("in_app_contents_valid.json", type(of: self)))
        let json = try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: path))) as? [String: Any]
        var model = try XCTUnwrap((json?["contents"] as? [[String: Any]])?.first?["model"] as? [String: Any])
        model["views"] = (model["views"] as? [[String: Any]])?.map { view in
            view.merging(["children": [Any]()]) { $1 }
        }
        
        return content(instanceId: instanceId, iid: iid, model: model)
    }
    
    private func content(instanceId: Int, iid: String? = nil, model: [String: Any]) -> [String: Any] {
        var content = DeliveryJSON.content(instanceId: instanceId, iid: iid)
        content["model"] = model
        
        return content
    }
    
    private var shownPage: InAppMessageWebViewController? {
        UIApplication.shared.connectedScenes
            .flatMap { ($0 as? UIWindowScene)?.windows ?? [] }
            .filter { !$0.isHidden }
            .compactMap { $0.rootViewController as? InAppMessageWebViewController }
            .first
    }
    
    private var clicks: [NewInteraction] {
        store.pendingEvents().map(\.event.interaction).filter { $0.status == .clicked }
    }
    
    private func component(_ id: String) -> InAppScriptMessageComponentPayload {
        .init(targetComponentId: id)
    }
    
    private func link(_ url: String) -> InAppScriptMessageURLPayload {
        .init(url: url)
    }
    
    private func send(
        _ type: InAppScriptMessage.MessageType,
        _ payload: InAppScriptMessagePayload?,
        from page: InAppMessageWebViewController
    ) {
        page.delegate?.inAppMessageWebViewController(
            page,
            didReceive: InAppScriptMessage(type: type, payload: payload),
            in: InAppContent(messageInstanceId: 11, model: "{}")
        )
    }
    
    private func settle() {
        RunLoop.main.run(until: Date().addingTimeInterval(0.6))
    }
    
    private func waitUntil(_ name: String, _ condition: @escaping () -> Bool) {
        let met = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in condition() }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [met], timeout: 15), .completed, name)
    }
    
}
