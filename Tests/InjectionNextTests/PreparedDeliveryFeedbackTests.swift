import XCTest
@testable import InjectionBundle

final class PreparedDeliveryFeedbackTests: XCTestCase {
    private let bytes = Data("qualified patch bytes".utf8)
    private func identity() -> [String: Any] {
        ["bundle_id": "example.feedback", "build_number": "1", "executable_uuid": "executable",
         "debug_dylib_uuid": "debug", "process_nonce": "process", "root_revision": 4,
         "root_ready": true, "is_active": true]
    }
    private func request(_ identity: [String: Any]) -> [String: Any] {
        ["request_id": UUID().uuidString, "patch_digest": PreparedDeliveryLedger.digest(bytes),
         "expires_at_ms": 2_000.0, "baseline_revision": 4, "attempt_id": "attempt",
         "expected_identity": identity]
    }

    func testAdmittedLifecycleIsCorrelatedAndReceiptsAloneCanConfirmRefresh() {
        var events: [[String: Any]] = []
        let feedback = PreparedDeliveryFeedback { XCTAssertTrue(Thread.isMainThread); events.append($0) }
        let ledger = PreparedDeliveryLedger(feedback: feedback)
        let identity = identity(); let request = request(identity)
        var receipts = 0
        XCTAssertTrue(ledger.begin(request: request, data: bytes, identity: identity, now: 1_000) { _ in receipts += 1 })
        feedback.advance(request, phase: "applying")
        feedback.advance(request, phase: "waiting-for-refresh")
        XCTAssertFalse(events.contains { $0["phase"] as? String == "refreshed" })
        ledger.finish(request: request, identity: identity, report: ["applied": true,
            "dynamic_replacements": 1, "refresh_acknowledged": true, "revision": 5])
        XCTAssertEqual(events.compactMap { $0["phase"] as? String }, ["receiving", "applying", "waiting-for-refresh", "refreshed"])
        XCTAssertTrue(events.allSatisfy { $0["request_id"] as? String == request["request_id"] as? String && $0["patch_digest"] as? String == request["patch_digest"] as? String })
        XCTAssertEqual(events.last?["revision"] as? Int, 5)
        XCTAssertEqual(receipts, 1)
        XCTAssertFalse(ledger.begin(request: request, data: bytes, identity: identity, now: 1_000) { _ in receipts += 1 })
        XCTAssertEqual(events.count, 4, "A receipt retry must not replay presentation")
        XCTAssertEqual(receipts, 2)
    }

    func testPreparingStartsPresentationThatAdmissionContinues() {
        var events: [[String: Any]] = []
        let feedback = PreparedDeliveryFeedback { events.append($0) }
        let ledger = PreparedDeliveryLedger(feedback: feedback)
        let identity = identity(); let request = request(identity)
        let id = request["request_id"] as! String
        feedback.preparing(requestID: id, estimateMs: 2_400, baseline: 4)
        feedback.preparing(requestID: id, estimateMs: 2_400, baseline: 4)
        XCTAssertEqual(events.count, 1, "A repeated signal does not restart presentation")
        XCTAssertEqual(events[0]["phase"] as? String, "preparing")
        XCTAssertEqual(events[0]["estimate_ms"] as? Int, 2_400)
        XCTAssertEqual(events[0]["patch_digest"] as? String, String(repeating: "0", count: 64))
        XCTAssertTrue(ledger.begin(request: request, data: bytes, identity: identity, now: 1_000) { _ in })
        XCTAssertEqual(events.compactMap { $0["phase"] as? String }, ["preparing", "receiving"])
        XCTAssertEqual(events.last?["patch_digest"] as? String, request["patch_digest"] as? String)
        XCTAssertNil(DeliveryPreparing.parse("not-a-uuid:1:0"))
        XCTAssertNil(DeliveryPreparing.parse("\(id):9999999:0"))
        XCTAssertEqual(DeliveryPreparing.parse("\(id):1500:4")?.estimateMs, 1_500)
    }

    func testLatePreparingCannotDisplaceAdmittedDelivery() {
        var emitted: [String] = []
        let feedback = PreparedDeliveryFeedback { emitted.append($0["phase"] as! String) }
        let input = request(identity())
        feedback.begin(input)
        feedback.preparing(requestID: UUID().uuidString, estimateMs: 2_000, baseline: 4)
        feedback.advance(input, phase: "applying")
        XCTAssertEqual(emitted, ["receiving", "applying"])
    }

    func testCompleteObjectiveCReceiptPropagatesV3Evidence() {
        var last: [String: Any] = [:]
        let feedback = PreparedDeliveryFeedback { last = $0 }
        let input = request(identity())
        feedback.begin(input)
        feedback.finish(input, report: ["applied": true, "dynamic_replacements": 0,
            "replacement_proof_version": 3, "complete_replacement_coverage": true,
            "represented_replacements": 1, "refresh_acknowledged": true, "revision": 5])
        XCTAssertEqual(last["phase"] as? String, "refreshed")
        XCTAssertEqual(last["replacement_proof_version"] as? Int, 3)
        XCTAssertEqual(last["complete_replacement_coverage"] as? Bool, true)
        XCTAssertEqual(last["represented_replacements"] as? Int, 1)
    }

    func testBackgroundLoadWaitsForMatchingPresentedFrame() {
        let returned = expectation(description: "ready to load after the matching frame")
        let published = expectation(description: "pre-load event on the main thread")
        let condition = NSLock()
        var allowedToReturn = false
        var sequence = 0
        let input = request(identity())
        let id = input["request_id"] as! String
        let digest = input["patch_digest"] as! String
        let feedback = PreparedDeliveryFeedback { event in
            guard event["phase"] as? String == "applying" else { return }
            XCTAssertTrue(Thread.isMainThread)
            sequence = event["sequence"] as! Int
            published.fulfill()
            NotificationCenter.default.post(name: PreparedDeliveryFeedback.applyFramePresented, object: nil,
                userInfo: ["request_id": UUID().uuidString, "patch_digest": digest, "sequence": sequence])
            NotificationCenter.default.post(name: PreparedDeliveryFeedback.applyFramePresented, object: nil,
                userInfo: ["request_id": id, "patch_digest": digest, "sequence": sequence - 1])
        }
        feedback.begin(input)
        DispatchQueue.global().async {
            feedback.presentBeforeLoad(input, timeout: .seconds(1))
            condition.lock()
            XCTAssertTrue(allowedToReturn)
            condition.unlock()
            returned.fulfill()
        }
        wait(for: [published], timeout: 1)
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(30)) {
            condition.lock()
            allowedToReturn = true
            condition.unlock()
            NotificationCenter.default.post(name: PreparedDeliveryFeedback.applyFramePresented, object: nil,
                userInfo: ["request_id": id, "patch_digest": digest, "sequence": sequence])
        }
        wait(for: [returned], timeout: 0.5)
    }

    func testForegroundRejectionProducesNoUpdateFailureOrSuccessBanner() {
        var events: [[String: Any]] = []
        let feedback = PreparedDeliveryFeedback { events.append($0) }
        let ledger = PreparedDeliveryLedger(feedback: feedback)
        var identity = identity(); identity["is_active"] = false
        let request = request(identity)
        var rejection: [String: Any]?
        XCTAssertFalse(ledger.begin(request: request, data: bytes, identity: identity, now: 1_000) { rejection = $0 })
        XCTAssertEqual(rejection?["error_code"] as? String, "PREPARED_WAITING_FOR_FOREGROUND")
        XCTAssertTrue(events.isEmpty, "Normal app absence is not an in-app delivery failure")
    }

    func testLoadedOrUnacknowledgedOrStaleRevisionCannotPublishUpdated() {
        for mutation in [["applied": false], ["dynamic_replacements": 0], ["refresh_acknowledged": false], ["revision": 4]] as [[String: Any]] {
            var events: [[String: Any]] = []
            let feedback = PreparedDeliveryFeedback { events.append($0) }
            let ledger = PreparedDeliveryLedger(feedback: feedback)
            let identity = identity(); let request = request(identity)
            XCTAssertTrue(ledger.begin(request: request, data: bytes, identity: identity, now: 1_000) { _ in })
            var report: [String: Any] = ["applied": true, "dynamic_replacements": 1, "refresh_acknowledged": true, "revision": 5]
            report.merge(mutation) { _, next in next }
            ledger.finish(request: request, identity: identity, report: report)
            XCTAssertEqual(events.last?["phase"] as? String, "failed")
            XCTAssertFalse(events.contains { $0["phase"] as? String == "refreshed" })
        }
    }

    func testStaleRequestDigestAndRegressivePhaseCannotOverrideCurrentRequest() {
        var events: [[String: Any]] = []
        let feedback = PreparedDeliveryFeedback { events.append($0) }
        let identity = identity(); let a = request(identity); let b = request(identity)
        feedback.begin(a); feedback.advance(a, phase: "applying")
        feedback.begin(b)
        feedback.finish(a, report: ["applied": true, "dynamic_replacements": 1, "refresh_acknowledged": true, "revision": 5])
        var wrong = b; wrong["patch_digest"] = String(repeating: "f", count: 64)
        feedback.advance(wrong, phase: "applying")
        XCTAssertEqual(events.count, 3)
        feedback.advance(b, phase: "waiting-for-refresh")
        feedback.advance(b, phase: "applying")
        XCTAssertEqual(events.last?["phase"] as? String, "waiting-for-refresh")
    }

    func testBackgroundProducerPublishesOnMainThread() {
        let published = expectation(description: "main-thread local feedback")
        let feedback = PreparedDeliveryFeedback { event in
            XCTAssertTrue(Thread.isMainThread)
            XCTAssertEqual(event["phase"] as? String, "receiving")
            published.fulfill()
        }
        let input = request(identity())
        DispatchQueue.global().async { feedback.begin(input) }
        wait(for: [published], timeout: 2)
    }
}
