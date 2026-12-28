//
//  InAppDeliveryTests.swift
//  RetenoExampleTests
//

import XCTest
import OHHTTPStubs
@testable import Reteno

// MARK: - Helpers

enum DeliveryJSON {

    static func displayRules(
        targeting: [String: Any] = ["type": "TARGETING", "enabled": false],
        schedule: [String: Any] = ["type": "SCHEDULE", "enabled": false, "predicates": []],
        segment: [String: Any] = ["enabled": false],
        extra: [String: Any] = [:]
    ) -> [String: Any] {
        var rules: [String: Any] = [
            "FREQUENCY": ["type": "FREQUENCY", "enabled": true, "predicates": [["name": "ONCE_PER_APP", "isActive": true]]],
            "TARGETING": targeting,
            "SCHEDULE": schedule,
            "ASYNC": ["IS_IN_SEGMENT": segment]
        ]
        extra.forEach { rules[$0.key] = $0.value }

        return rules
    }

    static func regular(messageId: Int, instanceId: Int, rules: [String: Any] = displayRules()) -> [String: Any] {
        ["messageId": messageId, "messageInstanceId": instanceId, "displayRules": rules]
    }

    static func delivery(
        iid: String,
        messageId: Int,
        instanceId: Int,
        expiresAt: Date? = Date().addingTimeInterval(3600),
        priority: Int? = 20,
        rules: [String: Any] = displayRules()
    ) -> [String: Any] {
        var json = regular(messageId: messageId, instanceId: instanceId, rules: rules)
        json["iid"] = iid
        json["expiresAt"] = expiresAt.map { DateFormatter.inAppUTCDateFormatter.string(from: $0) }
        json["priority"] = priority

        return json
    }

    static func content(instanceId: Int, iid: String? = nil, personalisation: [String: Any]? = nil) -> [String: Any] {
        var json: [String: Any] = [
            "messageInstanceId": instanceId,
            "layoutType": "FULL",
            "model": ["version": "1", "views": [["text": "Hi ${firstName}"]]]
        ]
        json["iid"] = iid
        json["personalisation"] = personalisation

        return json
    }

    static func data(_ object: Any) -> Data {
        try! JSONSerialization.data(withJSONObject: object)
    }

    static func messages(_ json: [[String: Any]]) throws -> [Message] {
        try JSONDecoder().decode(InAppMessageLists.self, from: data(["messages": json])).messages
    }

}

private func bodyJSON(_ request: URLRequest) -> [String: Any]? {
    let data: Data? = request.httpBody ?? request.ohhttpStubs_httpBody
    return data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
}

// MARK: - Discovery model

final class InAppDeliveryModelTests: XCTestCase {

    func test_discovery_dropsUndecodableEntryOnly() throws {
        let messages = try DeliveryJSON.messages([
            DeliveryJSON.regular(messageId: 1, instanceId: 11),
            ["messageId": "broken"],
            DeliveryJSON.delivery(iid: "iid-1", messageId: 2, instanceId: 22)
        ])

        XCTAssertEqual(messages.map(\.messageId), [1, 2])
    }

    func test_discovery_tellsDeliveriesByIid() throws {
        let expiry = Date(timeIntervalSince1970: 1_900_000_000)
        let messages = try DeliveryJSON.messages([
            DeliveryJSON.regular(messageId: 1, instanceId: 11),
            DeliveryJSON.delivery(iid: "iid-1", messageId: 1, instanceId: 22, expiresAt: expiry, priority: nil)
        ])

        XCTAssertFalse(messages[0].isServerDelivery)
        XCTAssertEqual(messages[0].effectivePriority, 10)
        XCTAssertTrue(messages[1].isServerDelivery)
        XCTAssertEqual(messages[1].iid, "iid-1")
        XCTAssertEqual(messages[1].expiresAt, expiry)
        XCTAssertEqual(messages[1].effectivePriority, 10, "the priority comes from the backend, 10 when it is absent")
XCTAssertNotEqual(messages[0].presentationKey, messages[1].presentationKey, "a delivery may share messageId with a regular message")
    }

    func test_discovery_parsesFractionalSecondsExpiry() throws {
        var json = DeliveryJSON.delivery(iid: "iid-1", messageId: 1, instanceId: 1)
        json["expiresAt"] = "2030-01-02T03:04:05.678Z"

        let message = try XCTUnwrap(DeliveryJSON.messages([json]).first)

        XCTAssertEqual(message.expiresAt.map { DateFormatter.inAppUTCDateFormatter.string(from: $0) }, "2030-01-02T03:04:05Z")
    }

    func test_discovery_marksUnsupportedRules() throws {
        let newUser: [String: Any] = [
            "type": "TARGETING", "enabled": true,
            "schema": [
                "include": ["relation": "AND", "groups": [["relation": "AND", "conditions": [["operand": ["name": "USER"], "operator": "NEW_USER"]]]]],
                "exclude": ["relation": "AND", "groups": []]
            ]
        ]
        let unknownOperator: [String: Any] = [
            "type": "TARGETING", "enabled": true,
            "schema": [
                "include": ["relation": "AND", "groups": [["relation": "AND", "conditions": [["operand": ["name": "USER"], "operator": "SOMETHING_NEW"]]]]],
                "exclude": ["relation": "AND", "groups": []]
            ]
        ]
        let timeSpent: [String: Any] = [
            "type": "TARGETING", "enabled": true,
            "schema": [
                "include": ["relation": "AND", "groups": [["relation": "AND", "conditions": [
                    ["operand": ["name": "USER"], "operator": "TIME_SPENT_IN_APP", "values": [["unit": "SECOND", "amount": 5]]]
                ]]]],
                "exclude": ["relation": "AND", "groups": []]
            ]
        ]
        let unknownSchedule: [String: Any] = ["type": "SCHEDULE", "enabled": true, "predicates": [["name": "NEW_PREDICATE", "isActive": true]]]

        let messages = try DeliveryJSON.messages([
            DeliveryJSON.delivery(iid: "supported", messageId: 1, instanceId: 1),
            DeliveryJSON.delivery(iid: "time", messageId: 2, instanceId: 2, rules: DeliveryJSON.displayRules(targeting: timeSpent)),
            DeliveryJSON.delivery(iid: "newUser", messageId: 3, instanceId: 3, rules: DeliveryJSON.displayRules(targeting: newUser)),
            DeliveryJSON.delivery(iid: "operator", messageId: 4, instanceId: 4, rules: DeliveryJSON.displayRules(targeting: unknownOperator)),
            DeliveryJSON.delivery(iid: "schedule", messageId: 5, instanceId: 5, rules: DeliveryJSON.displayRules(schedule: unknownSchedule)),
            DeliveryJSON.delivery(iid: "rule", messageId: 6, instanceId: 6, rules: DeliveryJSON.displayRules(extra: ["GEO": ["enabled": true]])),
            DeliveryJSON.delivery(iid: "segment", messageId: 7, instanceId: 7, rules: DeliveryJSON.displayRules(segment: ["enabled": true]))
        ])

        XCTAssertEqual(
            Dictionary(uniqueKeysWithValues: messages.map { ($0.iid!, $0.hasUnsupportedRules) }),
            ["supported": false, "time": false, "newUser": true, "operator": true, "schedule": true, "rule": true, "segment": true]
        )
    }

    func test_storageRoundTrip_keepsDeliveryFields() throws {
        let messages = try DeliveryJSON.messages([
            DeliveryJSON.delivery(iid: "iid-1", messageId: 1, instanceId: 1, rules: DeliveryJSON.displayRules(extra: ["GEO": [:]]))
        ])

        let restored = try JSONDecoder().decode([Message].self, from: JSONEncoder().encode(messages))

        XCTAssertEqual(restored.first?.iid, "iid-1")
        XCTAssertEqual(restored.first?.priority, 20)
        XCTAssertEqual(restored.first?.expiresAt, messages.first?.expiresAt)
        XCTAssertEqual(restored.first?.hasUnsupportedRules, true)
        XCTAssertEqual(restored.first?.rulesFingerprint, messages.first?.rulesFingerprint)
    }

    func test_content_preservesNullMembers() throws {
        let json: [String: Any] = [
            "iid": "iid-5",
            "messageInstanceId": 5,
            "layoutType": "FULL",
            "layoutParams": NSNull(),
            "model": ["version": "1", "title": NSNull(), "views": [NSNull()]],
            "personalisation": ["orderReference": NSNull()]
        ]

        let content = try JSONDecoder().decode(InAppContents.self, from: DeliveryJSON.data(["contents": [json]])).contents.first

        XCTAssertEqual(content?.model, #"{"title":null,"version":"1","views":[null]}"#)
        XCTAssertEqual(content?.personalisation, #"{"orderReference":null}"#)
        XCTAssertNil(content?.layoutParams)
    }

    func test_content_decodesIidAndPersonalisation() throws {
        let json = DeliveryJSON.content(instanceId: 5, iid: "iid-5", personalisation: ["firstName": "Ann"])

        let contents = try JSONDecoder().decode(InAppContents.self, from: DeliveryJSON.data(["contents": [json, ["broken": true]]]))

        XCTAssertEqual(contents.contents.count, 1)
        XCTAssertEqual(contents.contents.first?.serverAssignedIid, "iid-5")
        XCTAssertEqual(contents.contents.first?.personalisation, #"{"firstName":"Ann"}"#)
    }

    func test_content_ofRegularMessageHasNoPersonalisation() throws {
        let json = DeliveryJSON.content(instanceId: 5, personalisation: ["firstName": "Ann"])

        let content = try JSONDecoder().decode(InAppContent.self, from: DeliveryJSON.data(json))

        XCTAssertNil(content.personalisation)
    }

}

// MARK: - Requests and events

final class InAppDeliveryRequestTests: XCTestCase {

    func test_contentRequest_messagesForm() throws {
        let request = try XCTUnwrap(InAppMessageContentRequest(deliveries: [.init(iid: "iid-1", messageInstanceId: 7)]))

        let messages = try XCTUnwrap(request.parameters?["messages"] as? [[String: Any]])
        XCTAssertNil(request.parameters?["messageInstanceIds"], "the two forms are never combined")
        XCTAssertEqual(messages.count, 1)
        XCTAssertEqual(messages.first?["iid"] as? String, "iid-1")
        XCTAssertEqual(messages.first?["messageInstanceId"] as? Int, 7)
    }

    func test_contentRequest_limits() {
        let key = InAppDeliveryContentKey(iid: "iid", messageInstanceId: 1)

        XCTAssertNil(InAppMessageContentRequest(deliveries: []))
        XCTAssertNotNil(InAppMessageContentRequest(deliveries: Array(repeating: key, count: 100)))
        XCTAssertNil(InAppMessageContentRequest(deliveries: Array(repeating: key, count: 101)))
    }

    func test_deliveryFailed_postJson() {
        let interaction = NewInteraction(
            id: "iid-1",
            time: Date(timeIntervalSince1970: 1_700_000_000.789),
            messageInstanceId: 7,
            status: .failed,
            statusDescription: "Renderer failed",
            action: .init(type: "CLICK", targetComponentId: "button-1"),
            serverAssignedIid: true
        )

        let json = interaction.toJSON()

        XCTAssertEqual(json["iid"] as? String, "iid-1")
        XCTAssertEqual(json["status"] as? String, "FAILED")
        XCTAssertEqual(json["statusDescription"] as? String, "Renderer failed")
        XCTAssertEqual(json["time"] as? String, "2023-11-14T22:13:20Z", "UTC with whole seconds")
        XCTAssertEqual(json["serverAssignedIid"] as? Bool, true)
        XCTAssertNil(json["action"], "the POST never carries an action")
    }

    func test_regularOpened_json_hasNoServerFlag() {
        let json = NewInteraction(time: Date(), messageInstanceId: 7, status: .opened, statusDescription: nil).toJSON()

        XCTAssertNil(json["serverAssignedIid"])
        XCTAssertNil(json["action"])
    }

    func test_retryPolicy_retryableResponses() {
        [nil, -1, 0, 408, 429, 500, 503, 599].forEach {
            XCTAssertTrue(InAppEventRetryPolicy.isRetryable(statusCode: $0), "\(String(describing: $0))")
        }
        [400, 401, 404, 409, 422].forEach {
            XCTAssertFalse(InAppEventRetryPolicy.isRetryable(statusCode: $0), "\($0)")
        }
    }

    func test_retryPolicy_delays() {
        XCTAssertEqual(InAppEventRetryPolicy.delay(afterAttempts: 1, retryAfter: nil), 30)
        XCTAssertEqual(InAppEventRetryPolicy.delay(afterAttempts: 2, retryAfter: nil), 60)
        XCTAssertEqual(InAppEventRetryPolicy.delay(afterAttempts: 7, retryAfter: nil), 1920)
        XCTAssertEqual(InAppEventRetryPolicy.delay(afterAttempts: 8, retryAfter: nil), 3600)
        XCTAssertEqual(InAppEventRetryPolicy.delay(afterAttempts: 1, retryAfter: 120), 120)
        XCTAssertEqual(InAppEventRetryPolicy.delay(afterAttempts: 1, retryAfter: 5), 30)
        XCTAssertEqual(InAppEventRetryPolicy.delay(afterAttempts: 1, retryAfter: 7200), 3600)
    }

    func test_retryPolicy_parsesRetryAfter() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)

        XCTAssertEqual(InAppEventRetryPolicy.retryAfter(from: ["retry-after": "90"], now: now), 90)
        XCTAssertEqual(InAppEventRetryPolicy.retryAfter(from: ["Retry-After": "Tue, 14 Nov 2023 22:15:20 GMT"], now: now), 120)
        XCTAssertNil(InAppEventRetryPolicy.retryAfter(from: [:], now: now))
    }

    func test_listRequest_omitsMissingETag() {
        XCTAssertNil(InAppMessagesRequest(eTag: nil).headers?["If-None-Match"])
        XCTAssertNil(InAppMessagesRequest(eTag: "").headers?["If-None-Match"])
        XCTAssertEqual(InAppMessagesRequest(eTag: "abc").headers?["If-None-Match"], "abc")
    }

    func test_html_valuesCannotCloseTheScript() {
        let attack = "</script><img src=x onerror=alert(1)>"
        let delivery = InAppContent(
            messageInstanceId: 1,
            model: #"{"text":"\#(attack)"}"#,
            personalisation: #"{"name":"\#(attack)"}"#,
            iid: "iid-1"
        )
        let regular = InAppContent(messageInstanceId: 1, model: #"{"text":"\#(attack)"}"#)

        for message in [delivery, regular] {
            let html = InAppMessageWebViewController.html(from: "<script>${documentModel};${personalisation}</script>", for: message)

            XCTAssertEqual(html.components(separatedBy: "</script>").count, 2, "only the template's own tag is left")
            XCTAssertFalse(html.contains("<img"))
        }
        let html = InAppMessageWebViewController.html(from: "${personalisation}", for: delivery)
        let decoded = try? JSONSerialization.jsonObject(with: Data(html.utf8)) as? [String: String]
        XCTAssertEqual(decoded?["name"], attack, "the text itself is unchanged")
    }

    func test_html_deliveryModelIsNotSubstituted() {
        let template = #"<script>render(${documentModel}, ${personalisation})</script>"#
        let regular = InAppContent(messageInstanceId: 1, model: #"{"text":"${firstName} ${personalisation}"}"#)
        let delivery = InAppContent(
            messageInstanceId: 1,
            model: #"{"text":"${firstName}"}"#,
            personalisation: #"{"firstName":"Ann"}"#,
            iid: "iid-1"
        )

        let regularHTML = InAppMessageWebViewController.html(from: template, for: regular)
        let deliveryHTML = InAppMessageWebViewController.html(from: template, for: delivery)

        XCTAssertFalse(regularHTML.contains("${firstName}"), "regular content gets the SDK's substitution")
        XCTAssertTrue(regularHTML.contains("${personalisation}\"}, {}"), "placeholders inside the model are left alone")
        XCTAssertEqual(deliveryHTML, #"<script>render({"text":"${firstName}"}, {"firstName":"Ann"})</script>"#)
    }

}

// MARK: - Local state

final class InAppDeliveryStoreTests: XCTestCase {

    private let suiteName = "unit_tests_in_app_deliveries"
    private var userDefaults: UserDefaults!
    private var storage: KeyValueStorage!
    private var now = Date(timeIntervalSince1970: 1_800_000_000)
    private var sut: InAppDeliveryStore!

    private let identityA = InAppIdentity(apiKey: "key", deviceId: "device-a", externalUserId: "user-a")
    private let identityB = InAppIdentity(apiKey: "key", deviceId: "device-b", externalUserId: "user-b")

    override func setUp() {
        userDefaults = UserDefaults(suiteName: suiteName)
        userDefaults.removePersistentDomain(forName: suiteName)
        storage = KeyValueStorage(storage: userDefaults)
        sut = InAppDeliveryStore(storage: storage, now: { [unowned self] in self.now })
    }

    override func tearDown() {
        userDefaults.removePersistentDomain(forName: suiteName)
        sut = nil
    }

    private func interaction(_ iid: String, _ status: NewInteractionStatus = .opened) -> NewInteraction {
        NewInteraction(id: iid, time: now, messageInstanceId: 1, status: status, statusDescription: nil, serverAssignedIid: true)
    }

    func test_firstExpiryIsKept() {
        sut.recordExpiries(["iid-1": now.addingTimeInterval(60)], for: identityA)
        sut.recordExpiries(["iid-1": now.addingTimeInterval(6000)], for: identityA)

        XCTAssertEqual(sut.expiry(of: "iid-1", for: identityA), now.addingTimeInterval(60))

        let restarted = InAppDeliveryStore(storage: KeyValueStorage(storage: UserDefaults(suiteName: suiteName)))
        XCTAssertEqual(restarted.expiry(of: "iid-1", for: identityA), now.addingTimeInterval(60))
    }

    func test_markUsed_writesMarkerAndEventTogether() {
        sut.markUsed("iid-1", queueing: interaction("iid-1"), for: identityA)

        let record = storage.getInAppDeliveryRecords().first { $0.identity == identityA }
        XCTAssertNotNil(record?.used["iid-1"])
        XCTAssertEqual(record?.pendingEvents.map(\.interaction.id), ["iid-1"])
        XCTAssertTrue(sut.isUsed("iid-1", for: identityA))
    }

    func test_queuedClick_doesNotMarkUsed() {
        sut.queue(interaction("iid-1", .clicked), for: identityA)

        XCTAssertFalse(sut.isUsed("iid-1", for: identityA))
        XCTAssertEqual(sut.pendingEvents().map(\.event.interaction.status), [.clicked])
    }

    func test_stateIsIsolatedByIdentity() {
        sut.markUsed("iid-1", queueing: interaction("iid-1"), for: identityA)
        sut.recordExpiries(["iid-1": now.addingTimeInterval(60)], for: identityA)

        XCTAssertFalse(sut.isUsed("iid-1", for: identityB))
        XCTAssertNil(sut.expiry(of: "iid-1", for: identityB))
        XCTAssertEqual(sut.pendingEvents().map(\.identity), [identityA])
    }

    func test_failedAttempts_dropEventAfterLastButKeepUsedMarker() throws {
        sut.markUsed("iid-1", queueing: interaction("iid-1"), for: identityA)
        let eventId = try XCTUnwrap(sut.pendingEvents().first?.event.id)

        for attempt in 1..<InAppEventRetryPolicy.maxAttempts {
            XCTAssertTrue(sut.registerFailedAttempt(eventId: eventId, for: identityA, retryAfter: nil))
            XCTAssertEqual(sut.pendingEvents().first?.event.attempts, attempt)
        }
        XCTAssertEqual(sut.pendingEvents().first?.event.nextAttemptDate, now.addingTimeInterval(1920))

        XCTAssertFalse(sut.registerFailedAttempt(eventId: eventId, for: identityA, retryAfter: nil), "8th attempt is the last")
        XCTAssertTrue(sut.pendingEvents().isEmpty)
        XCTAssertTrue(sut.isUsed("iid-1", for: identityA))
    }

    func test_prune_dropsLongExpiredMarkersOnly() {
        sut.recordExpiries(["old": now.addingTimeInterval(-InAppDeliveryStore.expiredRetention - 1), "fresh": now.addingTimeInterval(-10)], for: identityA)
        sut.markUsed("old", queueing: interaction("old"), for: identityA)
        let eventId = sut.pendingEvents().first!.event.id
        sut.removeEvent(id: eventId, for: identityA)

        sut.prune()

        XCTAssertNil(sut.expiry(of: "old", for: identityA))
        XCTAssertFalse(sut.isUsed("old", for: identityA))
        XCTAssertNotNil(sut.expiry(of: "fresh", for: identityA))
    }

    func test_registry_confirmsCurrentDeviceOnly() {
        let registry = InAppIdentityRegistry(storage: storage)

        XCTAssertFalse(registry.confirmRegistration(deviceId: "device-b", externalUserId: "user-a", current: identityA))
        XCTAssertFalse(registry.isConfirmed(identityA))
        XCTAssertTrue(registry.confirmRegistration(deviceId: "device-a", externalUserId: "user-a", current: identityA))
        XCTAssertTrue(registry.isConfirmed(identityA))
        XCTAssertFalse(registry.confirmRegistration(deviceId: "device-a", externalUserId: "user-a", current: identityA), "already confirmed")
        XCTAssertFalse(registry.isConfirmed(identityB))
    }

}

// MARK: - Event sending

final class InAppDeliveryEventSenderTests: XCTestCase {

    private let suiteName = "unit_tests_in_app_delivery_events"
    private var userDefaults: UserDefaults!
    private var store: InAppDeliveryStore!
    private var now = Date()
    private let identity = InAppIdentity(apiKey: "api-key-a", deviceId: "device-a", externalUserId: "user-a")

    override func setUp() {
        userDefaults = UserDefaults(suiteName: suiteName)
        userDefaults.removePersistentDomain(forName: suiteName)
        store = InAppDeliveryStore(storage: KeyValueStorage(storage: userDefaults), now: { [unowned self] in self.now })
    }

    override func tearDown() {
        HTTPStubs.removeAllStubs()
        userDefaults.removePersistentDomain(forName: suiteName)
    }

    private func queueEvent() {
        store.markUsed(
            "iid-1",
            queueing: NewInteraction(id: "iid-1", time: now, messageInstanceId: 1, status: .opened, statusDescription: nil, serverAssignedIid: true),
            for: identity
        )
    }

    private func flush(_ sender: InAppDeliveryEventSender) {
        let flushed = expectation(description: "flush")
        sender.flush { flushed.fulfill() }
        wait(for: [flushed], timeout: 5)
    }

    func test_sendsWithQueuedIdentity_andRemovesOnSuccess() {
        var headers: [String: String] = [:]
        var body: [String: Any]?
        stub(condition: pathEndsWith("v1/interaction")) { request in
            headers = request.allHTTPHeaderFields ?? [:]
            body = bodyJSON(request)
            return HTTPStubsResponse(data: Data(), statusCode: 200, headers: nil)
        }
        queueEvent()

        flush(InAppDeliveryEventSender(store: store, now: { [unowned self] in self.now }))

        XCTAssertEqual(headers["X-Reteno-Access-Key"], "api-key-a")
        XCTAssertEqual(headers["X-Reteno-Device-ID"], "device-a")
        XCTAssertEqual(body?["serverAssignedIid"] as? Bool, true)
        XCTAssertEqual(body?["iid"] as? String, "iid-1")
        XCTAssertTrue(store.pendingEvents().isEmpty)
        XCTAssertTrue(store.isUsed("iid-1", for: identity))
    }

    func test_click_usesExistingStatusEndpointWithQueuedIdentity() throws {
        var request: URLRequest?
        var postCount = 0
        stub(condition: pathEndsWith("v1/interaction")) { _ in
            postCount += 1
            return HTTPStubsResponse(data: Data(), statusCode: 200, headers: nil)
        }
        stub(condition: isMethodPUT() && pathEndsWith("v1/interactions/iid-1/status")) {
            request = $0
            return HTTPStubsResponse(data: Data(), statusCode: 200, headers: nil)
        }
        let action = NewInteraction.Action(type: "OPEN_URL", targetComponentId: "order-button", url: "https://example.com/orders/1")
        store.queue(
            NewInteraction(id: "iid-1", time: Date(timeIntervalSince1970: 1_700_000_010), messageInstanceId: 1, status: .clicked, statusDescription: nil, action: action),
            for: identity
        )

        flush(InAppDeliveryEventSender(store: store, deviceToken: { "push-token" }, now: { [unowned self] in self.now }))

        let sent = try XCTUnwrap(request)
        XCTAssertEqual(sent.url?.host, "api.reteno.com")
        let token = try XCTUnwrap("username:api-key-a".data(using: .utf8)?.base64EncodedString())
        XCTAssertEqual(sent.allHTTPHeaderFields?["Authorization"], "Basic \(token)")
        let body = try XCTUnwrap(bodyJSON(sent))
        XCTAssertEqual(body["status"] as? String, "CLICKED")
        XCTAssertEqual(body["time"] as? String, "2023-11-14T22:13:30Z", "the original click time")
        XCTAssertNil(body["iid"])
        XCTAssertNil(body["serverAssignedIid"])
        let sentAction = try XCTUnwrap(body["action"] as? [String: Any])
        XCTAssertEqual(sentAction["type"] as? String, "OPEN_URL")
        XCTAssertEqual(sentAction["targetComponentId"] as? String, "order-button")
        XCTAssertEqual(sentAction["url"] as? String, "https://example.com/orders/1")
        XCTAssertEqual(postCount, 0)
        XCTAssertTrue(store.pendingEvents().isEmpty)
        XCTAssertFalse(store.isUsed("iid-1", for: identity))
    }

    func test_retriesServerErrorHonouringRetryAfter() {
        stub(condition: pathEndsWith("v1/interaction")) { _ in
            HTTPStubsResponse(data: Data(), statusCode: 503, headers: ["Retry-After": "300"])
        }
        queueEvent()

        flush(InAppDeliveryEventSender(store: store, now: { [unowned self] in self.now }))

        let event = store.pendingEvents().first?.event
        XCTAssertEqual(event?.attempts, 1)
        XCTAssertEqual(event?.nextAttemptDate, now.addingTimeInterval(300))
    }

    func test_dropsEventOnClientError_keepingUsedMarker() {
        stub(condition: pathEndsWith("v1/interaction")) { _ in
            HTTPStubsResponse(data: Data(), statusCode: 409, headers: nil)
        }
        queueEvent()

        flush(InAppDeliveryEventSender(store: store, now: { [unowned self] in self.now }))

        XCTAssertTrue(store.pendingEvents().isEmpty)
        XCTAssertTrue(store.isUsed("iid-1", for: identity))
    }

    func test_doesNotSendBeforeNextAttemptDate() {
        var requestsCount = 0
        stub(condition: pathEndsWith("v1/interaction")) { _ in
            requestsCount += 1
            return HTTPStubsResponse(data: Data(), statusCode: 500, headers: nil)
        }
        queueEvent()
        let sender = InAppDeliveryEventSender(store: store, now: { [unowned self] in self.now })

        flush(sender)
        flush(sender)

        XCTAssertEqual(requestsCount, 1, "the retry waits at least 30 seconds")
    }

}

// MARK: - Service

final class InAppServiceDeliveryTests: XCTestCase {

    private let suiteName = "unit_tests_in_app_service_deliveries"
    private var userDefaults: UserDefaults!
    private var storage: KeyValueStorage!
    private var identity = InAppIdentity(apiKey: "key", deviceId: "device-a", externalUserId: "user-a")
    private var sut: InAppService!

    override func setUp() {
        userDefaults = UserDefaults(suiteName: suiteName)
        userDefaults.removePersistentDomain(forName: suiteName)
        storage = KeyValueStorage(storage: userDefaults)
        storage.setInAppIdentity(identity, forKey: .inAppConfirmedIdentity)
        sut = makeService()
        stub(condition: isHost("test.host") && (pathEndsWith("v1/interaction") || pathEndsWith("/status"))) { _ in
            HTTPStubsResponse(data: Data(), statusCode: 503, headers: nil)
        }
    }

    override func tearDown() {
        HTTPStubs.removeAllStubs()
        sut = nil
        userDefaults.removePersistentDomain(forName: suiteName)
    }

    private func makeService() -> InAppService {
        let store = InAppDeliveryStore(storage: storage)
        return InAppService(
            requestService: MobileRequestService(requestManager: RequestManager.stub),
            storage: storage,
            identityProvider: { [unowned self] in self.identity },
            deliveryStore: store,
            eventSender: InAppDeliveryEventSender(
                store: store,
                requestServiceProvider: { _ in MobileRequestService(requestManager: RequestManager.stub) },
                clickServiceProvider: { _ in SendingServices(requestManager: RequestManager.stub) }
            )
        )
    }

    private func stubDiscovery(_ messages: [[String: Any]], eTag: String = "etag") {
        stub(condition: pathEndsWith("v1/inapp/messages")) { _ in
            HTTPStubsResponse(data: DeliveryJSON.data(["messages": messages]), statusCode: 200, headers: ["ETag": eTag])
        }
    }

    @discardableResult
    private func fetch() -> [InAppShowModel] {
        let received = expectation(description: "contents")
        var showModels: [InAppShowModel] = []
        sut.inAppContents = { _, models in
            showModels = models
            received.fulfill()
        }
        XCTAssertEqual(sut.getInAppMessages(), .started)
        wait(for: [received], timeout: 5)

        return showModels
    }

    func test_notFetchedUntilRegistrationConfirmed() {
        var requested = false
        stub(condition: pathEndsWith("v1/inapp/messages")) { _ in
            requested = true
            return HTTPStubsResponse(data: Data(), statusCode: 304, headers: nil)
        }
        identity = InAppIdentity(apiKey: "key", deviceId: "device-a", externalUserId: "user-b")

        XCTAssertEqual(sut.getInAppMessages(), .registrationRequired(identity))

        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        XCTAssertFalse(requested)
    }

    func test_identityChange_clearsInAppState() {
        storage.set(value: "old-etag", forKey: StorageKeys.eTag.rawValue)
        storage.setInAppIdentity(InAppIdentity(apiKey: "key", deviceId: "device-a", externalUserId: nil), forKey: .inAppStateIdentity)
        sut = makeService()
        var cleared = false
        sut.onStateCleared = { cleared = true }
        stubDiscovery([])

        fetch()

        XCTAssertTrue(cleared)
        XCTAssertEqual(storage.getInAppIdentity(forKey: .inAppStateIdentity), identity)
        XCTAssertEqual(storage.getValue(forKey: StorageKeys.eTag.rawValue), "etag")
    }

    func test_discovery_filtersDeliveries_andRequestsRegularContentOnly() {
        var contentRequest: [String: Any]?
        stub(condition: pathEndsWith("v1/inapp/contents/request")) { request in
            contentRequest = bodyJSON(request)
            return HTTPStubsResponse(data: DeliveryJSON.data(["contents": [DeliveryJSON.content(instanceId: 11)]]), statusCode: 200, headers: nil)
        }
        stubDiscovery([
            DeliveryJSON.regular(messageId: 1, instanceId: 11),
            DeliveryJSON.delivery(iid: "valid", messageId: 1, instanceId: 21),
            DeliveryJSON.delivery(iid: "expired", messageId: 2, instanceId: 22, expiresAt: Date().addingTimeInterval(-1)),
            DeliveryJSON.delivery(iid: "noExpiry", messageId: 3, instanceId: 23, expiresAt: nil),
            DeliveryJSON.delivery(iid: "used", messageId: 4, instanceId: 24),
            DeliveryJSON.delivery(iid: "unsupported", messageId: 5, instanceId: 25, rules: DeliveryJSON.displayRules(extra: ["GEO": [:]]))
        ])
        sut.deliveryStore.markUsed(
            "used",
            queueing: NewInteraction(id: "used", time: Date(), messageInstanceId: 24, status: .opened, statusDescription: nil, serverAssignedIid: true),
            for: identity
        )

        let showModels = fetch()

        XCTAssertEqual(showModels.map(\.message.presentationKey), ["iid:valid", "message:1"], "higher priority first")
        XCTAssertEqual(contentRequest?["messageInstanceIds"] as? [Int], [11])
        XCTAssertNil(contentRequest?["messages"])
    }

    func test_refreshDoesNotExtendExpiry() throws {
        let firstExpiry = Date().addingTimeInterval(60)
        stubDiscovery([DeliveryJSON.delivery(iid: "iid-1", messageId: 1, instanceId: 1, expiresAt: firstExpiry)], eTag: "1")
        fetch()
        HTTPStubs.removeAllStubs()
        stubDiscovery([DeliveryJSON.delivery(iid: "iid-1", messageId: 1, instanceId: 1, expiresAt: Date().addingTimeInterval(6000))], eTag: "2")
        fetch()

        let saved = try XCTUnwrap(sut.deliveryStore.expiry(of: "iid-1", for: identity))
        XCTAssertEqual(saved.timeIntervalSince1970, firstExpiry.timeIntervalSince1970.rounded(.down), accuracy: 0.001)
    }

    func test_availability_checksUsedMarkerAndRules() throws {
        stubDiscovery([DeliveryJSON.delivery(iid: "iid-1", messageId: 1, instanceId: 1)])
        let message = try XCTUnwrap(fetch().first?.message)

        XCTAssertNil(sut.deliveryUnavailableReason(for: message, rulesFingerprint: message.rulesFingerprint))
        XCTAssertEqual(sut.deliveryUnavailableReason(for: message, rulesFingerprint: "changed"), .rulesChanged)

        sut.recordDeliveryEvent(iid: "iid-1", messageInstanceId: 1, identity: identity, status: .opened)

        XCTAssertEqual(sut.deliveryUnavailableReason(for: message), .used)
        XCTAssertNil(sut.deliveryUnavailableReason(for: message, ignoresUsedMarker: true))

        identity = InAppIdentity(apiKey: "other", deviceId: "device-a", externalUserId: "user-a")
        XCTAssertEqual(sut.deliveryUnavailableReason(for: message, ignoresUsedMarker: true), .identityChanged)
    }

    func test_deliveryContent_requestedOnline_withPersonalisation() throws {
        stubDiscovery([DeliveryJSON.delivery(iid: "iid-1", messageId: 1, instanceId: 7)])
        let message = try XCTUnwrap(fetch().first?.message)
        var contentRequest: [String: Any]?
        stub(condition: pathEndsWith("v1/inapp/contents/request")) { request in
            contentRequest = bodyJSON(request)
            let content = DeliveryJSON.content(instanceId: 7, iid: "iid-1", personalisation: ["firstName": "Ann"])
            let otherDelivery = DeliveryJSON.content(instanceId: 7, iid: "iid-2", personalisation: ["firstName": "Bob"])
            return HTTPStubsResponse(data: DeliveryJSON.data(["contents": [otherDelivery, content]]), statusCode: 200, headers: nil)
        }

        let loaded = expectation(description: "content")
        var result: InAppContent?
        sut.fetchDeliveryContent(for: message) {
            if case .content(let content) = $0 { result = content }
            loaded.fulfill()
        }
        wait(for: [loaded], timeout: 5)

        let messages = try XCTUnwrap(contentRequest?["messages"] as? [[String: Any]])
        XCTAssertEqual(messages.first?["iid"] as? String, "iid-1")
        XCTAssertEqual(messages.first?["messageInstanceId"] as? Int, 7)
        XCTAssertNil(contentRequest?["messageInstanceIds"])
        XCTAssertEqual(result?.serverAssignedIid, "iid-1")
        XCTAssertEqual(result?.personalisation, #"{"firstName":"Ann"}"#)
        XCTAssertTrue(storage.getInAppMessageContents().isEmpty, "delivery content is never cached")
    }

    func test_deliveryContent_withoutMatchingIidIsUnavailable() throws {
        stubDiscovery([DeliveryJSON.delivery(iid: "iid-1", messageId: 1, instanceId: 7)])
        let message = try XCTUnwrap(fetch().first?.message)
        stub(condition: pathEndsWith("v1/inapp/contents/request")) { _ in
            HTTPStubsResponse(data: DeliveryJSON.data(["contents": [DeliveryJSON.content(instanceId: 7)]]), statusCode: 200, headers: nil)
        }

        let loaded = expectation(description: "content")
        var isUnavailable = false
        sut.fetchDeliveryContent(for: message) {
            if case .unavailable = $0 { isUnavailable = true }
            loaded.fulfill()
        }
        wait(for: [loaded], timeout: 5)

        XCTAssertTrue(isUnavailable, "content is matched by both IID and instance")
        XCTAssertNil(sut.deliveryUnavailableReason(for: message), "only a 404 retires the delivery")
}

    func test_click_doesNotConsumeDelivery() throws {
        stubDiscovery([DeliveryJSON.delivery(iid: "iid-1", messageId: 1, instanceId: 1)])
        let message = try XCTUnwrap(fetch().first?.message)

        sut.recordDeliveryEvent(iid: "iid-1", messageInstanceId: 1, identity: identity, status: .clicked, action: .init(type: "CLICK", targetComponentId: "b"))

        XCTAssertNil(sut.deliveryUnavailableReason(for: message), "an early click must not block the later OPENED")
        let queued = sut.deliveryStore.pendingEvents().map(\.event.interaction)
        XCTAssertEqual(queued.map(\.status), [.clicked])
        XCTAssertEqual(queued.first?.serverAssignedIid, false)
        XCTAssertEqual(queued.first?.action?.targetComponentId, "b")

        sut.recordDeliveryEvent(iid: "iid-1", messageInstanceId: 1, identity: identity, status: .failed, description: "Renderer failed")

        XCTAssertEqual(sut.deliveryUnavailableReason(for: message), .used, "FAILED consumes the delivery")
    }

    func test_regularClick_isQueuedForCurrentIdentity() throws {
        stubDiscovery([])
        fetch()

        sut.sendInteraction(
            with: InAppContent(messageInstanceId: 9, model: "{}"),
            interactionId: "render-iid",
            status: .clicked,
            action: .init(type: "CLICK", targetComponentId: "b")
        )

        let queued = sut.deliveryStore.pendingEvents()
        XCTAssertEqual(queued.map(\.identity), [identity])
        XCTAssertEqual(queued.first?.event.interaction.id, "render-iid")
        XCTAssertEqual(queued.first?.event.interaction.status, .clicked)
    }

    func test_deliveryContent_404MeansUnavailable() throws {
        stubDiscovery([DeliveryJSON.delivery(iid: "iid-1", messageId: 1, instanceId: 7)])
        let message = try XCTUnwrap(fetch().first?.message)
        stub(condition: pathEndsWith("v1/inapp/contents/request")) { _ in
            HTTPStubsResponse(data: DeliveryJSON.data(["title": "Not found"]), statusCode: 404, headers: nil)
        }

        let loaded = expectation(description: "content")
        var isUnavailable = false
        sut.fetchDeliveryContent(for: message) {
            if case .unavailable = $0 { isUnavailable = true }
            loaded.fulfill()
        }
        wait(for: [loaded], timeout: 5)

        XCTAssertTrue(isUnavailable)
        XCTAssertEqual(sut.deliveryUnavailableReason(for: message), .used, "a refused delivery is never offered again")
        XCTAssertTrue(sut.deliveryStore.pendingEvents().isEmpty, "there is nothing to report")
        XCTAssertTrue(fetch().isEmpty)
    }

    func test_offlineContentCheck_doesNotRetireDelivery() throws {
        stubDiscovery([DeliveryJSON.delivery(iid: "iid-1", messageId: 1, instanceId: 7)])
        let message = try XCTUnwrap(fetch().first?.message)
        stub(condition: pathEndsWith("v1/inapp/contents/request")) { _ in
            HTTPStubsResponse(error: URLError(.notConnectedToInternet))
        }

        let loaded = expectation(description: "content")
        sut.fetchDeliveryContent(for: message) {
            if case .failed = $0 { loaded.fulfill() }
        }
        wait(for: [loaded], timeout: 5)

        XCTAssertNil(sut.deliveryUnavailableReason(for: message))
    }

    func test_equalPriority_newerMessageWins() {
        stubDiscovery([
            DeliveryJSON.delivery(iid: "low", messageId: 9, instanceId: 9, priority: nil),
            DeliveryJSON.delivery(iid: "older", messageId: 1, instanceId: 1, priority: 11),
            DeliveryJSON.delivery(iid: "newer", messageId: 2, instanceId: 2, priority: 11)
        ])

        XCTAssertEqual(fetch().map(\.message.iid), ["newer", "older", "low"])
    }

    func test_listWithDelivery_isNotCachedAndDropsETag() {
        stubRegularContent(instanceIds: [11])
        stubDiscovery([DeliveryJSON.regular(messageId: 1, instanceId: 11)], eTag: "1")
        fetch()
        XCTAssertEqual(storage.getValue(forKey: StorageKeys.eTag.rawValue), "1")

        stubDiscovery([
            DeliveryJSON.regular(messageId: 1, instanceId: 11),
            DeliveryJSON.delivery(iid: "iid-1", messageId: 2, instanceId: 22)
        ], eTag: "2")
        XCTAssertEqual(fetch().count, 2)

        XCTAssertNil(storage.getValue(forKey: StorageKeys.eTag.rawValue) as String?)
        XCTAssertEqual(storage.getInAppMessages().map(\.messageId), [1])
        XCTAssertEqual(storage.getInAppMessageContents().map(\.messageInstanceId), [11])
    }

    func test_offlineAfterRestart_showsCachedRegularMessagesOnly() {
        stubRegularContent(instanceIds: [11])
        stubDiscovery([
            DeliveryJSON.regular(messageId: 1, instanceId: 11),
            DeliveryJSON.delivery(iid: "iid-1", messageId: 2, instanceId: 22)
        ])
        fetch()

        sut = makeService()
        stub(condition: pathEndsWith("v1/inapp/messages")) { _ in
            HTTPStubsResponse(error: URLError(.notConnectedToInternet))
        }

        XCTAssertEqual(fetch().map(\.message.presentationKey), ["message:1"])
    }

    func test_failedRefresh_keepsListedDeliveries() {
        stubDiscovery([DeliveryJSON.delivery(iid: "iid-1", messageId: 2, instanceId: 22)])
        fetch()
        stub(condition: pathEndsWith("v1/inapp/messages")) { _ in
            HTTPStubsResponse(error: URLError(.notConnectedToInternet))
        }

        XCTAssertEqual(fetch().map(\.message.iid), ["iid-1"])
    }

    func test_failedRegularContent_stillOffersDeliveryAndKeepsOldETag() {
        stub(condition: pathEndsWith("v1/inapp/contents/request")) { _ in
            HTTPStubsResponse(data: Data(), statusCode: 500, headers: nil)
        }
        stubDiscovery([
            DeliveryJSON.regular(messageId: 1, instanceId: 11),
            DeliveryJSON.delivery(iid: "iid-1", messageId: 2, instanceId: 22)
        ], eTag: "new")

        XCTAssertTrue(fetch().contains { $0.message.iid == "iid-1" })
        XCTAssertNil(storage.getValue(forKey: StorageKeys.eTag.rawValue) as String?, "the list isn't cached without its contents")
    }

    private func stubRegularContent(instanceIds: [Int]) {
        stub(condition: pathEndsWith("v1/inapp/contents/request")) { _ in
            let contents = instanceIds.map { DeliveryJSON.content(instanceId: $0) }
            return HTTPStubsResponse(data: DeliveryJSON.data(["contents": contents]), statusCode: 200, headers: nil)
        }
    }

}
