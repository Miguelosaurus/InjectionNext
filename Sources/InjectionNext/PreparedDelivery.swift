#if DEBUG || !SWIFT_PACKAGE
import Foundation
import CryptoKit

/// Count loaded Swift replacement definitions. A compiler emits a `TX`
/// replacement variable and may also emit a `TI` implementation variable. The
/// linker can dead-strip the unused TI while retaining the active replacement.
enum PreparedPatchEvidence {
    #if os(iOS) && !targetEnvironment(simulator)
    static let clientCapabilities = deviceClientCapabilities
    #else
    static let clientCapabilities = commonClientCapabilities
    #endif
    static let deviceClientCapabilities = commonClientCapabilities + ["foreground-install-v1"]
    private static let commonClientCapabilities = [
        "delivery-preparing-v1", "developer-input-v1", "prepared-delivery-v1", "reconnect-v1",
        "receipt-v1", "replacement-proof-v2", "replacement-proof-v3", "developer-context-v1",
        "developer-inspection-v1", "developer-frame-timing-v1", "developer-environment-v1",
        "state-preserving-refresh-v1", "stateful-components-v1", "added-state-slots-v1",
        "prepared-receipt-query-v1", "prepared-receipt-fence-v1",
    ]

    static func validClientCapabilities(_ value: Any?) -> Bool {
        guard let capabilities = value as? [String], capabilities.count <= 64 else { return false }
        return capabilities.allSatisfy { !$0.isEmpty && $0.utf8.count <= 128 }
    }

    static func dynamicReplacementCount(in image: ImageSymbols) -> Int {
        // Original dynamically replaceable declarations have a Tx key as well
        // as a TX dispatch slot. They are not replacements loaded by this patch.
        let originals = Set(image.swiftSymbols(withSuffixes: ["Tx"])
            .map { String($0.symbol.dropLast(2)) })
        return Set(image.swiftSymbols(withSuffixes: ["TI", "TX"])
            .map { String($0.symbol.dropLast(2)) }).subtracting(originals).count
    }
}

/// Local Debug presentation only. This channel never changes admission,
/// application, the root revision, or receipt ownership. In particular, a
/// loaded library or a presentation timer cannot publish a successful update.
final class PreparedDeliveryFeedback {
    static let shared = PreparedDeliveryFeedback()
    static let notification = Notification.Name("SWIFT_SIM_LIVE_DELIVERY_FEEDBACK")
    static let applyFramePresented = Notification.Name("SWIFT_SIM_LIVE_APPLY_FRAME_PRESENTED")
    private struct Active {
        let requestID: String
        let digest: String
        let baseline: Int
        var rank: Int
    }
    private let lock = NSLock()
    private var active: Active?
    private var sequence = 0
    private let publish: ([String: Any]) -> Void

    var captureSequence: Int {
        lock.lock(); defer { lock.unlock() }
        return sequence
    }

    init(publish: @escaping ([String: Any]) -> Void = {
        NotificationCenter.default.post(name: PreparedDeliveryFeedback.notification,
                                        object: nil, userInfo: $0)
    }) { self.publish = publish }

    func begin(_ request: [String: Any]) {
        guard let id = request["request_id"] as? String, UUID(uuidString: id) != nil,
              let digest = request["patch_digest"] as? String, digest.count == 64,
              digest.allSatisfy({ $0.isHexDigit && !$0.isUppercase }),
              let baseline = PreparedReplacementProof.integer(request["baseline_revision"]), baseline >= 0 else { return }
        lock.lock()
        active = Active(requestID: id, digest: digest, baseline: baseline, rank: 0)
        let event = eventLocked(phase: "receiving", rank: 0, request: request)
        lock.unlock()
        deliver(event)
    }

    /// The Mac started compiling this request. Presentation only: the glow can
    /// begin before the patch exists; admission later supplies its digest.
    func preparing(requestID: String, estimateMs: Int, baseline: Int) {
        guard UUID(uuidString: requestID) != nil, (0...600_000).contains(estimateMs), baseline >= 0 else { return }
        lock.lock()
        if let current = active, current.rank < 3 || current.requestID == requestID {
            lock.unlock(); return
        }
        active = Active(requestID: requestID, digest: String(repeating: "0", count: 64), baseline: baseline, rank: 0)
        var event = eventLocked(phase: "preparing", rank: 0, request: ["request_id": requestID, "patch_digest": String(repeating: "0", count: 64)])
        event?["estimate_ms"] = estimateMs
        lock.unlock()
        deliver(event)
    }

    func advance(_ request: [String: Any], phase: String) {
        deliver(progressEvent(request, phase: phase))
    }

    private func progressEvent(_ request: [String: Any], phase: String) -> [String: Any]? {
        let rank: Int
        switch phase {
        case "applying": rank = 1
        case "waiting-for-refresh": rank = 2
        default: return nil
        }
        lock.lock()
        defer { lock.unlock() }
        return eventLocked(phase: phase, rank: rank, request: request)
    }

    /// Give the phone a display turn before the main-thread dylib load.
    /// A renderer can shorten this wait, but never authorize or prevent a load.
    func presentBeforeLoad(_ request: [String: Any], timeout: DispatchTimeInterval = .milliseconds(250)) {
        guard let event = progressEvent(request, phase: "applying") else { return }
        guard !Thread.isMainThread, let id = event["request_id"] as? String,
              let digest = event["patch_digest"] as? String, let sequence = event["sequence"] as? Int else {
            deliver(event)
            return
        }
        let ready = DispatchSemaphore(value: 0)
        let center = NotificationCenter.default
        let token = center.addObserver(forName: Self.applyFramePresented, object: nil, queue: nil) { notification in
            guard notification.userInfo?["request_id"] as? String == id,
                  notification.userInfo?["patch_digest"] as? String == digest,
                  notification.userInfo?["sequence"] as? Int == sequence else { return }
            ready.signal()
        }
        defer { center.removeObserver(token) }
        deliver(event)
        _ = ready.wait(timeout: .now() + timeout)
    }

    func finish(_ request: [String: Any], report: [String: Any]) {
        lock.lock()
        guard let current = active,
              current.requestID == request["request_id"] as? String,
              current.digest == request["patch_digest"] as? String else { lock.unlock(); return }
        let revision = report["root_revision"] as? Int ?? report["revision"] as? Int ?? 0
        let represented = report["replacement_proof_version"] as? Int == 3
            ? (report["complete_replacement_coverage"] as? Bool == true && (report["represented_replacements"] as? Int ?? 0) > 0)
            : (report["dynamic_replacements"] as? Int ?? 0) > 0
        let refreshed = report["applied"] as? Bool == true
            && represented
            && report["refresh_acknowledged"] as? Bool == true
            && revision > current.baseline
        var event = eventLocked(phase: refreshed ? "refreshed" : "failed", rank: 3, request: request)
        event?["applied"] = report["applied"] as? Bool == true
        event?["dynamic_replacements"] = report["dynamic_replacements"] as? Int ?? 0
        if report["replacement_proof_version"] as? Int == 3 {
            event?["replacement_proof_version"] = 3
            event?["complete_replacement_coverage"] = report["complete_replacement_coverage"] as? Bool == true
            event?["represented_replacements"] = report["represented_replacements"] as? Int ?? 0
        }
        event?["refresh_acknowledged"] = report["refresh_acknowledged"] as? Bool == true
        event?["revision"] = revision
        lock.unlock()
        deliver(event)
    }

    private func eventLocked(phase: String, rank: Int, request: [String: Any]) -> [String: Any]? {
        guard var current = active,
              current.requestID == request["request_id"] as? String,
              current.digest == request["patch_digest"] as? String,
              current.rank <= rank, current.rank < 3 else { return nil }
        current.rank = rank
        active = current
        sequence += 1
        return ["schema_version": 1, "request_id": current.requestID,
                "patch_digest": current.digest, "baseline_revision": current.baseline,
                "phase": phase, "sequence": sequence]
    }

    private func deliver(_ event: [String: Any]?) {
        guard let event else { return }
        let publish = self.publish
        if Thread.isMainThread { publish(event) }
        else { DispatchQueue.main.async { publish(event) } }
    }
}

/// A process-lifetime receipt ledger. It never evicts an accepted request and
/// therefore cannot turn an ambiguous transport retry into a second apply.
/// Capacity exhaustion fails closed until the next normal app process launch.
final class PreparedDeliveryLedger {
    static let shared = PreparedDeliveryLedger()
    struct Entry {
        let digest: String
        let coverageDigest: String
        let attemptID: String
        let baselineRevision: Int
        let expectedIdentity: [String: String]
        var refreshStrategy = "remount"
        var report: [String: Any]?
        var callbacks: [([String: Any]) -> Void]
        var fencedAttempts: Set<String> = []
    }
    private let lock = NSLock()
    private var entries: [String: Entry] = [:]
    private let capacity: Int
    private let feedback: PreparedDeliveryFeedback?
    init(capacity: Int = 1_024, feedback: PreparedDeliveryFeedback? = .shared) {
        self.capacity = capacity; self.feedback = feedback
    }

    var hasPending: Bool {
        lock.lock(); defer { lock.unlock() }
        return entries.values.contains { $0.report == nil }
    }

    static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// Returns true only for the single owner allowed to load this request.
    func begin(request: [String: Any], data: Data, identity: [String: Any],
               now: Double = Date().timeIntervalSince1970 * 1_000,
               deliver: @escaping ([String: Any]) -> Void) -> Bool {
        let requestID = request["request_id"] as? String ?? ""
        let digest = request["patch_digest"] as? String ?? ""
        func reject(_ code: String, noEffect: Bool = false) -> Bool {
            deliver(Self.failure(code, request: request, identity: identity, noEffect: noEffect))
            return false
        }
        guard UUID(uuidString: requestID) != nil,
              digest.count == 64, digest.allSatisfy({ $0.isHexDigit && !$0.isUppercase }),
              let expiry = request["expires_at_ms"] as? Double, expiry.isFinite,
              expiry > now, expiry <= now + 86_400_000,
              let baseline = PreparedReplacementProof.integer(request["baseline_revision"]), baseline >= 0,
              let attemptID = request["attempt_id"] as? String, !attemptID.isEmpty,
              attemptID.utf8.count <= 128 else {
            return reject("PREPARED_REQUEST_INVALID_OR_EXPIRED")
        }
        guard let expected = request["expected_identity"] as? [String: Any] else {
            return reject("PREPARED_IDENTITY_MISMATCH")
        }
        for key in ["bundle_id", "build_number", "executable_uuid", "debug_dylib_uuid", "process_nonce"] {
            guard let value = expected[key] as? String, !value.isEmpty,
                  value == identity[key] as? String else { return reject("PREPARED_IDENTITY_MISMATCH") }
        }
        guard Self.digest(data) == digest else { return reject("PREPARED_DIGEST_MISMATCH") }
        let proof: PreparedReplacementProof?
        do { proof = try PreparedReplacementProof.parse(request["replacement_proof"]) }
        catch { return reject("PREPARED_REPLACEMENT_PROOF_INVALID") }
        let refreshStrategy = request["refresh_strategy"] as? String ?? "remount"
        guard ["remount", "preserve-state-v1"].contains(refreshStrategy),
              refreshStrategy != "preserve-state-v1" || proof != nil else { return reject("PREPARED_REFRESH_STRATEGY_INVALID") }
        let coverageDigest = proof?.digest ?? ""
        lock.lock()
        var fencedAttempts: Set<String> = []
        if var entry = entries[requestID] {
            guard entry.digest == digest, entry.coverageDigest == coverageDigest, entry.refreshStrategy == refreshStrategy,
                  entry.expectedIdentity.allSatisfy({ expected[$0.key] as? String == $0.value }),
                  proof == nil || entry.baselineRevision == baseline else { lock.unlock(); return reject("PREPARED_REQUEST_CONFLICT") }
            if entry.fencedAttempts.contains(attemptID) {
                lock.unlock(); return reject("PREPARED_ATTEMPT_FENCED", noEffect: true)
            }
            if entry.fencedAttempts.contains(entry.attemptID) && entry.attemptID != attemptID {
                // A new attempt can own this request only after the old one is
                // permanently refused. Retain all retired IDs across retries.
                fencedAttempts = entry.fencedAttempts
            } else {
                guard proof == nil || entry.attemptID == attemptID else { lock.unlock(); return reject("PREPARED_REQUEST_CONFLICT") }
                if let report = entry.report { lock.unlock(); deliver(report); return false }
                guard entry.callbacks.count < 16 else { lock.unlock(); return reject("PREPARED_RECEIPT_BUSY") }
                entry.callbacks.append(deliver)
                entries[requestID] = entry
                lock.unlock()
                return false
            }
        }
        guard identity["is_active"] as? Bool == true,
              identity["root_ready"] as? Bool == true else { lock.unlock(); return reject("PREPARED_WAITING_FOR_FOREGROUND", noEffect: true) }
        guard PreparedReplacementProof.integer(identity["root_revision"]) == baseline else { lock.unlock(); return reject("PREPARED_BASELINE_MISMATCH", noEffect: true) }
        guard entries[requestID] != nil || entries.count < capacity else { lock.unlock(); return reject("PREPARED_RECEIPT_CAPACITY") }
        entries[requestID] = Entry(digest: digest, coverageDigest: coverageDigest, attemptID: attemptID, baselineRevision: baseline, expectedIdentity: expected.compactMapValues { $0 as? String }.filter { ["bundle_id", "build_number", "executable_uuid", "debug_dylib_uuid", "process_nonce"].contains($0.key) }, refreshStrategy: refreshStrategy, callbacks: [deliver], fencedAttempts: fencedAttempts)
        lock.unlock()
        feedback?.begin(request)
        return true
    }

    /// Lookup never grants a load owner. Explicit negotiated recovery may fence
    /// an absent attempt atomically; that attempt can never subsequently own a
    /// load. Admitted operations keep their receipt/completion callback path.
    @discardableResult
    func recoverReceipt(request: [String: Any], identity: [String: Any],
                        deliver: @escaping ([String: Any]) -> Void) -> Bool {
        guard let requestID = request["request_id"] as? String, UUID(uuidString: requestID) != nil,
              let digest = request["patch_digest"] as? String, digest.count == 64,
              digest.allSatisfy({ $0.isHexDigit && !$0.isUppercase }),
              let expected = request["expected_identity"] as? [String: Any],
              let attemptID = request["attempt_id"] as? String, !attemptID.isEmpty,
              attemptID.utf8.count <= 128,
              let baseline = PreparedReplacementProof.integer(request["baseline_revision"]), baseline >= 0,
              let connection = request["connection_nonce"] as? String, !connection.isEmpty,
              connection == identity["connection_nonce"] as? String else { return false }
        let proof: PreparedReplacementProof?
        do { proof = try PreparedReplacementProof.parse(request["replacement_proof"]) }
        catch { return false }
        guard proof != nil else { return false } // recovery requires exact v3 coverage
        let strategy = request["refresh_strategy"] as? String ?? "remount"
        guard ["remount", "preserve-state-v1"].contains(strategy),
              ["bundle_id", "build_number", "executable_uuid", "debug_dylib_uuid", "process_nonce"].allSatisfy({
                  guard let text = expected[$0] as? String, !text.isEmpty else { return false }
                  return identity[$0] as? String == text
              }) else { return false }
        lock.lock()
        let previous = entries[requestID]
        if let entry = previous {
            guard entry.digest == digest, entry.coverageDigest == proof?.digest,
                  entry.baselineRevision == baseline, entry.refreshStrategy == strategy,
                  entry.expectedIdentity.allSatisfy({ expected[$0.key] as? String == $0.value }) else { lock.unlock(); return false }
            if entry.fencedAttempts.contains(attemptID) {
                lock.unlock()
                deliver(Self.failure("PREPARED_ATTEMPT_FENCED", request: request, identity: identity, noEffect: true))
                return true
            }
        }
        let onlyFences = previous.map { $0.fencedAttempts.contains($0.attemptID) } ?? false
        if (previous == nil || onlyFences), PreparedReplacementProof.boolean(request["fence_unadmitted"]) == true {
            guard PreparedReplacementProof.boolean(identity["is_active"]) == true, PreparedReplacementProof.boolean(identity["root_ready"]) == true,
                  PreparedReplacementProof.integer(identity["root_revision"]) == baseline,
                  previous != nil || entries.count < capacity,
                  (previous?.fencedAttempts.count ?? 0) < 16 else { lock.unlock(); return false }
            var retired = previous?.fencedAttempts ?? []
            retired.insert(attemptID)
            let report = Self.failure("PREPARED_ATTEMPT_FENCED", request: request, identity: identity, noEffect: true)
            let entry = Entry(digest: digest, coverageDigest: proof!.digest, attemptID: attemptID,
                baselineRevision: baseline, expectedIdentity: expected.compactMapValues { $0 as? String }.filter {
                    ["bundle_id", "build_number", "executable_uuid", "debug_dylib_uuid", "process_nonce"].contains($0.key)
                }, refreshStrategy: strategy, report: report, callbacks: [], fencedAttempts: retired)
            entries[requestID] = entry
            lock.unlock()
            deliver(report)
            return true
        }
        guard var entry = previous, entry.attemptID == attemptID else { lock.unlock(); return false }
        if let report = entry.report { lock.unlock(); deliver(report); return true }
        guard entry.callbacks.count < 16 else { lock.unlock(); return false }
        entry.callbacks.append(deliver)
        entries[requestID] = entry
        lock.unlock()
        return true
    }

    func finish(request: [String: Any], identity: [String: Any], report: [String: Any]) {
        guard let requestID = request["request_id"] as? String,
              let digest = request["patch_digest"] as? String else { return }
        let proof: PreparedReplacementProof?
        do { proof = try PreparedReplacementProof.parse(request["replacement_proof"]) } catch { return }
        lock.lock()
        guard var entry = entries[requestID], entry.digest == digest, entry.coverageDigest == (proof?.digest ?? ""),
              proof == nil || request["attempt_id"] as? String == entry.attemptID,
              proof == nil || PreparedReplacementProof.integer(request["baseline_revision"]) == entry.baselineRevision,
              entry.refreshStrategy == (request["refresh_strategy"] as? String ?? "remount"), entry.report == nil else {
            lock.unlock(); return
        }
        var result = report
        if !entry.expectedIdentity.allSatisfy({ identity[$0.key] as? String == $0.value }) {
            // An accepted load may already have mutated the process. A stale
            // completion must never turn this into a success or safe retry.
            result = ["succeeded": false, "applied": false, "refresh_acknowledged": false,
                      "admission": "uncertain-after-load", "state_uncertain": true,
                      "error_code": "PREPARED_IDENTITY_CHANGED_AFTER_ADMISSION"]
        }
        result["request_id"] = requestID
        result["patch_digest"] = digest
        result["attempt_id"] = entry.attemptID
        if let proof { result["replacement_proof_version"] = 3; result["coverage_digest"] = proof.digest }
        result["client_identity"] = identity
        result["root_revision"] = result["root_revision"] ?? result["revision"] ?? 0
        result["refreshed"] = result["refresh_acknowledged"] as? Bool == true
        if result["admission"] as? String == "rejected-no-effect" { entry.fencedAttempts.insert(entry.attemptID) }
        entry.report = result
        let callbacks = entry.callbacks
        entry.callbacks.removeAll()
        entries[requestID] = entry
        lock.unlock()
        feedback?.finish(request, report: result)
        callbacks.forEach { $0(result) }
    }

    private static func failure(_ code: String, request: [String: Any], identity: [String: Any], noEffect: Bool) -> [String: Any] {
        var result: [String: Any] = ["succeeded": false, "applied": false, "refreshed": false,
         "refresh_acknowledged": false, "root_revision": 0, "error_code": code,
         "admission": noEffect ? "rejected-no-effect" : "rejected",
         "request_id": request["request_id"] as? String ?? "",
         "patch_digest": request["patch_digest"] as? String ?? "",
         "client_identity": identity]
        if code == "PREPARED_ATTEMPT_FENCED" { result["attempt_fenced"] = true }
        result["attempt_id"] = request["attempt_id"] as? String ?? ""
        if let proof = try? PreparedReplacementProof.parse(request["replacement_proof"]) {
            result["replacement_proof_version"] = 3; result["coverage_digest"] = proof.digest
        }
        return result
    }
}
#endif
