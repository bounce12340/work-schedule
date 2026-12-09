import Foundation

final class MockTransport: URLProtocol {
    struct Exchange {
        let check: (URLRequest) throws -> (Int, Data)
        let gate: MockReplyGate?
    }

    private static let lock = NSLock()
    private static var replies: [Exchange] = []
    private static var requests = 0

    static func enqueue(gate: MockReplyGate? = nil, _ exchange: @escaping (URLRequest) throws -> (Int, Data)) {
        lock.lock()
        defer { lock.unlock() }
        replies.append(Exchange(check: exchange, gate: gate))
    }

    static var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return replies.count
    }

    static var requestCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return requests
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lock.lock()
        Self.requests += 1
        guard !Self.replies.isEmpty else {
            Self.lock.unlock()
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        let next = Self.replies.removeFirst()
        Self.lock.unlock()
        if let gate = next.gate {
            gate.hold { [self] in finish(next) }
        } else {
            finish(next)
        }
    }

    private func finish(_ next: Exchange) {
        do {
            let (status, data) = try next.check(request)
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

final class MockReplyGate {
    private let lock = NSLock()
    private var wake: (() -> Void)?

    var isWaiting: Bool {
        lock.lock()
        defer { lock.unlock() }
        return wake != nil
    }

    func hold(_ reply: @escaping () -> Void) {
        lock.lock()
        defer { lock.unlock() }
        wake = reply
    }

    func release() {
        lock.lock()
        let reply = wake
        wake = nil
        lock.unlock()
        precondition(reply != nil)
        reply?()
    }
}

@MainActor
private final class SyncClock {
    private(set) var delays: [Duration] = []
    private var waiting: [(id: UUID, continuation: CheckedContinuation<Void, Error>)] = []
    var isWaiting: Bool { !waiting.isEmpty }

    func wait(_ delay: Duration) async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            try await withCheckedThrowingContinuation { continuation in
                waiting.append((id, continuation))
                delays.append(delay)
            }
        } onCancel: {
            Task { @MainActor in
                guard let index = self.waiting.firstIndex(where: { $0.id == id }) else { return }
                self.waiting.remove(at: index).continuation.resume(throwing: CancellationError())
            }
        }
    }

    func advance() {
        precondition(!waiting.isEmpty)
        waiting.removeLast().continuation.resume()
    }
}

@MainActor
private final class LegacyProbeGate {
    private var reply: CheckedContinuation<LegacyScheduleProbe, Never>?
    private var observer: CheckedContinuation<Void, Never>?

    func pause() async -> LegacyScheduleProbe {
        await withCheckedContinuation { continuation in
            reply = continuation
            observer?.resume()
            observer = nil
        }
    }

    func waitForProbe() async {
        if reply != nil { return }
        await withCheckedContinuation { observer = $0 }
    }

    func release(_ result: LegacyScheduleProbe) {
        reply?.resume(returning: result)
        reply = nil
    }
}

@main
struct CloudCheck {
    @MainActor
    static func main() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let disk = CloudDisk(directory: root)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockTransport.self]
        let api = CloudAPI(baseURL: URL(string: "https://work-schedule-test.invalid")!, session: URLSession(configuration: configuration), version: "1.4.0")
        var savedToken: String?
        let vault = SessionVault(read: { savedToken }, write: { savedToken = $0 }, clear: { savedToken = nil })
        let a = "8C9E1C03-E2B8-4C47-BBCB-992F52F005A0"
        let b = "10BD1C48-5ED4-4856-806A-43F326DED5F1"
        let firstLoginDisk = CloudDisk(directory: root.appendingPathComponent("first-login"))
        let initialClock = SyncClock()
        let firstLogin = CloudStore(api: api, disk: firstLoginDisk, vault: vault, readLegacy: { .absent }, waitForSync: initialClock.wait)
        MockTransport.enqueue { _ in authReply(userID: a, token: "unverified-token") }
        MockTransport.enqueue { _ in throw URLError(.notConnectedToInternet) }
        try await firstLogin.login(email: "first@example.invalid", password: "fixture-only")
        firstLogin.updateState { $0["unverifiedWrite"] = .bool(true) }
        precondition(firstLogin.state["unverifiedWrite"] == nil,
                     "A failed initial GET must prevent changes to an unverified workspace")
        precondition(firstLogin.user?.id?.uuidString == a && !firstLogin.isWorkspaceReady && firstLogin.status == .offline)
        let unverifiedCache = try firstLoginDisk.active(token: "unverified-token")
        precondition(unverifiedCache == nil)
        await waitUntil("retry following failed initial fetch") { initialClock.isWaiting }
        MockTransport.enqueue { request in
            precondition(request.httpMethod == "GET")
            return (200, Data("{\"user\":{\"email\":\"first@example.invalid\",\"appAccountToken\":\"\(a)\"}}".utf8))
        }
        initialClock.advance()
        await waitUntil("invalid state response was handled") { firstLogin.status == .failed }
        precondition(!firstLogin.isWorkspaceReady)
        MockTransport.enqueue { request in
            precondition(request.httpMethod == "GET", "First recovery must fetch authoritative state before writing")
            return try stateReply(userID: a, email: "first@example.invalid", snapshot: nil, updatedAt: nil)
        }
        await firstLogin.sync()
        precondition(firstLogin.isWorkspaceReady && firstLogin.status == .synced && MockTransport.count == 0)
        print("PASS initial fetch failure blocks editing and persistence until an authoritative null snapshot")

        let store = CloudStore(api: api, disk: disk, vault: vault, readLegacy: { .absent })
        var initial = CloudStore.emptySnapshot()
        initial["extensionFromWeb"] = .object(["agent": .bool(true)])
        MockTransport.enqueue { request in
            precondition(request.httpMethod == "POST" && request.url?.path == "/api/auth/app/login")
            precondition(request.value(forHTTPHeaderField: "X-App-Client") == "ios/1.4.0")
            return (200, Data("""
            {"ok":true,"token":"first-account-token","user":{"id":"\(a)","email":"first@example.invalid","role":"user"}}
            """.utf8))
        }
        MockTransport.enqueue { request in
            precondition(request.value(forHTTPHeaderField: "Authorization") == "Bearer first-account-token")
            return try stateReply(userID: a, email: "first@example.invalid", snapshot: initial, updatedAt: 100)
        }
        try await store.login(email: "first@example.invalid", password: "fixture-only")
        precondition(store.status == .synced && store.user?.appAccountToken?.uuidString == a)
        precondition(store.state["extensionFromWeb"] == initial["extensionFromWeb"])
        print("PASS bearer/client headers, approved account, and unknown JSON fields")

        var concurrent = initial
        concurrent["remoteChange"] = .string("keep")
        store.updateState { $0["localChange"] = .bool(true) }
        MockTransport.enqueue { request in
            precondition(request.httpMethod == "PUT")
            let params = try body(request)
            precondition(params["baseUpdatedAt"] == .number(100) && params["state"]?["localChange"] == .bool(true))
            return try conflictReply(snapshot: concurrent, updatedAt: 101)
        }
        MockTransport.enqueue { request in
            let params = try body(request)
            precondition(params["baseUpdatedAt"] == .number(101))
            precondition(params["state"]?["localChange"] == .bool(true) && params["state"]?["remoteChange"] == .string("keep"))
            precondition(params["state"]?["extensionFromWeb"]?["agent"] == .bool(true))
            return (200, Data("{\"ok\":true,\"updatedAt\":102}".utf8))
        }
        await store.sync()
        precondition(store.status == .synced && store.conflict == nil)
        print("PASS compare-and-swap guarded automatic merge preserves both branches")

        var disputed = concurrent
        disputed["localChange"] = .bool(true)
        disputed["sharedField"] = .string("remote")
        disputed["extraField"] = .number(3)
        store.updateState { $0["sharedField"] = .string("local") }
        MockTransport.enqueue { _ in try conflictReply(snapshot: disputed, updatedAt: 103) }
        await store.sync()
        precondition(store.status == .conflict && store.conflict?.paths == ["sharedField"])
        precondition(store.state["sharedField"] == .string("local"))
        precondition(MockTransport.count == 0)
        await store.resolveConflict(.useCloud)
        precondition(store.status == .synced && store.state["extraField"] == .number(3))
        print("PASS overlapping edits pause writes until a conflict resolution")

        store.updateState { $0["offlineDraft"] = .bool(true) }
        MockTransport.enqueue { _ in throw URLError(.notConnectedToInternet) }
        await store.sync()
        precondition(store.status == .offline)
        MockTransport.enqueue { _ in throw URLError(.notConnectedToInternet) }
        let reboot = CloudStore(api: api, disk: disk, vault: vault, readLegacy: { .absent })
        await reboot.start()
        precondition(reboot.isWorkspaceReady && reboot.status == .offline && reboot.state["offlineDraft"] == .bool(true))
        await store.setForeground(false)
        print("PASS pending edits survive relaunch with no internet")

        MockTransport.enqueue { request in
            precondition(request.url?.path == "/api/auth/logout")
            return (200, Data("{\"ok\":true}".utf8))
        }
        try await reboot.logout()
        precondition(reboot.user == nil && reboot.state["offlineDraft"] == nil && savedToken == nil)
        MockTransport.enqueue { _ in
            (200, Data("""
            {"ok":true,"token":"second-account-token","user":{"id":"\(b)","email":"second@example.invalid","role":"user"}}
            """.utf8))
        }
        MockTransport.enqueue { _ in try stateReply(userID: b, email: "second@example.invalid", snapshot: nil, updatedAt: nil) }
        try await reboot.login(email: "second@example.invalid", password: "fixture-only")
        precondition(reboot.status == .synced && reboot.state["offlineDraft"] == nil)
        precondition(reboot.user?.appAccountToken?.uuidString == b && MockTransport.count == 0)
        print("PASS logout and switching accounts never expose the previous account's offline draft")

        let upgradeDisk = CloudDisk(directory: root.appendingPathComponent("legacy-upgrade"))
        savedToken = "legacy-keychain-token"
        var probeCount = 0
        let upgrading = CloudStore(api: api, disk: upgradeDisk, vault: vault, readLegacy: {
            probeCount += 1
            return .unavailable
        })
        MockTransport.enqueue { _ in throw URLError(.notConnectedToInternet) }
        await upgrading.start()
        precondition(upgrading.user == nil && probeCount == 0 && upgrading.status == .failed)
        precondition(upgrading.state["unuploadedLegacyEdit"] == nil && upgradeDisk.allowsLegacyImport())

        var oldBase = CloudStore.emptySnapshot()
        oldBase["existing"] = .string("base")
        var online = oldBase
        online["latestWebEdit"] = .bool(true)
        MockTransport.enqueue { request in
            precondition(request.value(forHTTPHeaderField: "Authorization") == "Bearer legacy-keychain-token")
            return try stateReply(userID: a, email: "first@example.invalid", snapshot: online, updatedAt: 250)
        }
        await upgrading.retryConnection()
        precondition(upgrading.user?.appAccountToken?.uuidString == a && probeCount == 1)
        precondition(upgrading.status == .synced && upgrading.state["latestWebEdit"] == .bool(true))
        precondition(upgradeDisk.allowsLegacyImport())
        print("PASS first native startup stays gated offline and retry verifies the saved session")

        var oldDraft = oldBase
        oldDraft["unuploadedLegacyEdit"] = .string("recover")
        let reopened = CloudStore(api: api, disk: upgradeDisk, vault: vault, readLegacy: {
            probeCount += 1
            return .found(ScheduleCache(user: CloudUser(email: "first@example.invalid"), state: oldDraft,
                                        base: oldBase, updatedAt: 200, dirty: true))
        })
        MockTransport.enqueue { _ in
            try stateReply(userID: a, email: "first@example.invalid", snapshot: online, updatedAt: 250)
        }
        MockTransport.enqueue { request in
            let params = try body(request)
            precondition(request.httpMethod == "PUT" && params["baseUpdatedAt"] == .number(250))
            precondition(params["state"]?["latestWebEdit"] == .bool(true))
            precondition(params["state"]?["unuploadedLegacyEdit"] == .string("recover"))
            return (200, Data("{\"ok\":true,\"updatedAt\":251}".utf8))
        }
        await reopened.start()
        precondition(reopened.status == .synced && probeCount == 2)
        precondition(!upgradeDisk.allowsLegacyImport() && reopened.state["unuploadedLegacyEdit"] == .string("recover"))
        print("PASS failed legacy probe retries after cold launch and merges its draft with newer cloud data")

        let wrongOwnerDisk = CloudDisk(directory: root.appendingPathComponent("legacy-isolation"))
        savedToken = "unrelated-keychain-token"
        let unrelated = CloudStore(api: api, disk: wrongOwnerDisk, vault: vault, readLegacy: {
            .found(ScheduleCache(user: CloudUser(email: "first@example.invalid"), state: oldDraft,
                                 base: oldBase, updatedAt: 200, dirty: true))
        })
        MockTransport.enqueue { _ in try stateReply(userID: b, email: "second@example.invalid", snapshot: nil, updatedAt: nil) }
        await unrelated.start()
        precondition(unrelated.user?.appAccountToken?.uuidString == b && unrelated.state["unuploadedLegacyEdit"] == nil)
        precondition(wrongOwnerDisk.allowsLegacyImport() && MockTransport.count == 0)
        print("PASS account mismatch never displays or uploads a legacy draft")

        let raceDisk = CloudDisk(directory: root.appendingPathComponent("logout-while-starting"))
        let probeGate = LegacyProbeGate()
        var firstProbe = true
        savedToken = "startup-account-token"
        let switching = CloudStore(api: api, disk: raceDisk, vault: vault, readLegacy: {
            guard firstProbe else { return .absent }
            firstProbe = false
            return await probeGate.pause()
        })
        MockTransport.enqueue { _ in
            try stateReply(userID: a, email: "first@example.invalid", snapshot: online, updatedAt: 250)
        }
        let firstStartup = Task { await switching.start() }
        await probeGate.waitForProbe()
        precondition(switching.user?.appAccountToken?.uuidString == a)

        MockTransport.enqueue { request in
            precondition(request.url?.path == "/api/auth/logout")
            precondition(request.value(forHTTPHeaderField: "Authorization") == "Bearer startup-account-token")
            return (200, Data("{\"ok\":true}".utf8))
        }
        try await switching.logout()
        precondition(switching.user == nil && savedToken == nil && switching.status == .signedOut,
                     "Logout must clear the active account while startup is waiting on a legacy probe")

        MockTransport.enqueue { _ in
            (200, Data("""
            {"ok":true,"token":"new-account-token","user":{"id":"\(b)","email":"second@example.invalid","role":"user"}}
            """.utf8))
        }
        MockTransport.enqueue { _ in
            try stateReply(userID: b, email: "second@example.invalid", snapshot: nil, updatedAt: nil)
        }
        try await switching.login(email: "second@example.invalid", password: "fixture-only")
        precondition(switching.user?.appAccountToken?.uuidString == b && savedToken == "new-account-token")

        probeGate.release(.found(ScheduleCache(user: CloudUser(email: "first@example.invalid"), state: oldDraft,
                                             base: oldBase, updatedAt: 200, dirty: true)))
        await firstStartup.value
        precondition(switching.user?.appAccountToken?.uuidString == b && switching.status == .synced)
        precondition(switching.state["unuploadedLegacyEdit"] == nil && savedToken == "new-account-token")
        precondition(MockTransport.count == 0)
        print("PASS logout invalidates an in-flight startup and permits another account before the old probe returns")

        let shareDisk = CloudDisk(directory: root.appendingPathComponent("share-then-switch"))
        let shareGate = LegacyProbeGate()
        var sharingProbes = 0
        savedToken = "sharing-account-token"
        let sharing = CloudStore(api: api, disk: shareDisk, vault: vault, readLegacy: {
            sharingProbes += 1
            if sharingProbes == 2 { return await shareGate.pause() }
            return sharingProbes == 1 ? .unavailable : .absent
        })
        MockTransport.enqueue { _ in try stateReply(userID: a, email: "first@example.invalid", snapshot: online, updatedAt: 350) }
        await sharing.start()
        sharing.updateState { $0["pendingShareEdit"] = .bool(true) }
        MockTransport.enqueue { request in
            precondition(request.httpMethod == "PUT")
            return (200, Data("{\"ok\":true,\"updatedAt\":351}".utf8))
        }
        let oldShare = Task {
            try await sharing.createShare(kind: "gantt", resourceId: "old-project", permission: "view", email: "target@example.invalid")
        }
        await shareGate.waitForProbe()

        MockTransport.enqueue { request in
            precondition(request.url?.path == "/api/auth/logout")
            return (200, Data("{\"ok\":true}".utf8))
        }
        try await sharing.logout()
        MockTransport.enqueue { _ in
            (200, Data("""
            {"ok":true,"token":"other-account-token","user":{"id":"\(b)","email":"second@example.invalid","role":"user"}}
            """.utf8))
        }
        MockTransport.enqueue { _ in try stateReply(userID: b, email: "second@example.invalid", snapshot: nil, updatedAt: nil) }
        try await sharing.login(email: "second@example.invalid", password: "fixture-only")
        let requestsBeforeRelease = MockTransport.requestCount
        shareGate.release(.absent)
        do {
            try await oldShare.value
            preconditionFailure("A share started before logout must not use the next account's token")
        } catch CloudError.noSession { }
        precondition(MockTransport.requestCount == requestsBeforeRelease && sharing.user?.appAccountToken?.uuidString == b)
        print("PASS account switch during pre-share sync prevents the pending share POST")

        try await checkScheduledSync(api: api, directory: root.appendingPathComponent("scheduled"), a: a, b: b)
        try await checkCachedDraftBeforeFirstFetch(api: api, directory: root.appendingPathComponent("unverified-draft"), a: a)
        try await checkEntitlementRace(api: api, directory: root.appendingPathComponent("entitlement"), a: a)
    }

    @MainActor
    static func checkScheduledSync(api: CloudAPI, directory: URL, a: String, b: String) async throws {
        let clock = SyncClock()
        var token: String? = "scheduled-account"
        let vault = SessionVault(read: { token }, write: { token = $0 }, clear: { token = nil })
        let disk = CloudDisk(directory: directory)
        let store = CloudStore(api: api, disk: disk, vault: vault, readLegacy: { .absent }, waitForSync: clock.wait)
        let initial = CloudStore.emptySnapshot()
        MockTransport.enqueue { _ in try stateReply(userID: a, email: "first@example.invalid", snapshot: initial, updatedAt: 500) }
        await store.start()
        store.updateState { $0["offlineEdit"] = .bool(true) }
        await waitUntil("edit debounce") { clock.isWaiting }
        let expected: [Duration] = [.milliseconds(1_200), .seconds(2), .seconds(4), .seconds(8), .seconds(16),
                                    .seconds(30), .seconds(60), .seconds(60)]
        for index in 1 ..< expected.count {
            MockTransport.enqueue { request in
                precondition(request.httpMethod == "PUT")
                let params = try body(request)
                precondition(params["baseUpdatedAt"] == .number(500) && params["state"]?["offlineEdit"] == .bool(true))
                throw URLError(.notConnectedToInternet)
            }
            clock.advance()
            await waitUntil("next network retry") { clock.delays.count == index + 1 }
            precondition(store.isWorkspaceReady && store.hasPendingChanges && store.status == .offline)
        }
        precondition(clock.delays == expected)

        var server = initial
        for revision in 1 ... 3 {
            server["serverEdit\(revision)"] = .number(Double(revision))
            let replySnapshot = server
            MockTransport.enqueue { request in
                let params = try body(request)
                precondition(request.httpMethod == "PUT" && params["baseUpdatedAt"] == .number(Double(499 + revision)))
                precondition(params["state"]?["offlineEdit"] == .bool(true))
                return try conflictReply(snapshot: replySnapshot, updatedAt: Double(500 + revision))
            }
        }
        MockTransport.enqueue { request in
            let params = try body(request)
            precondition(request.httpMethod == "PUT" && params["baseUpdatedAt"] == .number(503))
            precondition(params["state"]?["offlineEdit"] == .bool(true) && params["state"]?["serverEdit3"] == .number(3))
            return (200, Data("{\"ok\":true,\"updatedAt\":504}".utf8))
        }
        clock.advance()
        await waitUntil("another pass for successive safe 409s") { clock.delays.count == expected.count + 1 }
        precondition(store.status == .pending && store.hasPendingChanges && store.conflict == nil && MockTransport.count == 2)
        clock.advance()
        await waitUntil("automatic retry saves pending edits") { store.status == .synced && !store.hasPendingChanges }
        precondition(MockTransport.count == 0 && store.state["serverEdit1"] == .number(1))
        print("PASS capped foreground retries recover from offline and successive safe 409s without manual action")

        store.updateState { $0["serverEdit1"] = .string("local") }
        var overlap = server
        overlap["offlineEdit"] = .bool(true)
        overlap["serverEdit1"] = .string("remote")
        MockTransport.enqueue { request in
            precondition(request.httpMethod == "PUT")
            return try conflictReply(snapshot: overlap, updatedAt: 505)
        }
        await waitUntil("overlap edit debounce") { clock.isWaiting }
        clock.advance()
        await waitUntil("overlapping 409 is visible") { store.status == .conflict }
        let requestsAtConflict = MockTransport.requestCount
        store.updateState { $0["whileConflicted"] = .bool(true) }
        await store.retryConnection()
        await store.setForeground(false)
        await store.setForeground(true)
        precondition(store.conflict?.paths == ["serverEdit1"] && store.hasPendingChanges && !clock.isWaiting)
        precondition(MockTransport.requestCount == requestsAtConflict)
        let reopened = CloudStore(api: api, disk: disk, vault: vault, readLegacy: { .absent })
        await reopened.start()
        await reopened.retryConnection()
        precondition(reopened.isWorkspaceReady && reopened.conflict?.paths == ["serverEdit1"])
        precondition(MockTransport.requestCount == requestsAtConflict)
        MockTransport.enqueue { request in
            let params = try body(request)
            precondition(params["baseUpdatedAt"] == .number(505) && params["state"]?["serverEdit1"] == .string("remote"))
            precondition(params["state"]?["whileConflicted"] == .bool(true))
            return (200, Data("{\"ok\":true,\"updatedAt\":506}".utf8))
        }
        await store.resolveConflict(.useCloud)
        precondition(store.status == .synced && MockTransport.count == 0)
        print("PASS edits, manual sync, foreground reentry, and relaunch preserve an unresolved conflict")

        store.updateState { $0["cancelledOnSwitch"] = .bool(true) }
        await waitUntil("before backgrounding") { clock.isWaiting }
        let requestsBeforeBackground = MockTransport.requestCount
        await store.setForeground(false)
        await waitUntil("background cancels the pending sync") { !clock.isWaiting }
        precondition(store.hasPendingChanges && MockTransport.requestCount == requestsBeforeBackground)
        MockTransport.enqueue { request in
            precondition(request.httpMethod == "PUT")
            return (503, Data("{}".utf8))
        }
        await store.setForeground(true)
        await waitUntil("foreground schedules a fresh retry") { clock.isWaiting }
        precondition(clock.delays.last == .seconds(2) && store.hasPendingChanges)
        MockTransport.enqueue { request in
            precondition(request.httpMethod == "POST" && request.url?.path == "/api/auth/logout")
            return (200, Data("{}".utf8))
        }
        try await store.logout()
        await waitUntil("logout cancels the retired account retry") { !clock.isWaiting }
        precondition(!store.isWorkspaceReady && !store.hasPendingChanges && token == nil)
        MockTransport.enqueue { _ in authReply(userID: b, token: "new-scheduled-account", email: "second@example.invalid") }
        MockTransport.enqueue { request in
            precondition(request.httpMethod == "GET" && request.value(forHTTPHeaderField: "Authorization") == "Bearer new-scheduled-account")
            return try stateReply(userID: b, email: "second@example.invalid", snapshot: nil, updatedAt: nil)
        }
        try await store.login(email: "second@example.invalid", password: "fixture-only")
        precondition(store.isWorkspaceReady && store.state["cancelledOnSwitch"] == nil && MockTransport.count == 0)
        let oldDraft = try disk.load(email: "first@example.invalid")
        precondition(oldDraft?.dirty == true && oldDraft?.state["cancelledOnSwitch"] == .bool(true))
        print("PASS background and account switch cancel pending retries and isolate the previous account's saved draft")
    }

    @MainActor
    static func waitUntil(_ description: String, _ isReady: () -> Bool) async {
        let deadline = ContinuousClock.now + .seconds(3)
        while !isReady() {
            precondition(ContinuousClock.now < deadline, "Timed out waiting for \(description)")
            try? await Task.sleep(for: .milliseconds(3))
        }
    }

    @MainActor
    static func checkCachedDraftBeforeFirstFetch(api: CloudAPI, directory: URL, a: String) async throws {
        let disk = CloudDisk(directory: directory)
        var token: String? = "auth-only-cache-token"
        let vault = SessionVault(read: { token }, write: { token = $0 }, clear: { token = nil })
        let clock = SyncClock()
        var oldDraft = CloudStore.emptySnapshot()
        oldDraft["draftFromAuthOnlyCache"] = .bool(true)
        let authUser = CloudUser(email: "first@example.invalid")
        try disk.save(ScheduleCache(user: authUser, state: oldDraft, dirty: true), token: token!)
        let store = CloudStore(api: api, disk: disk, vault: vault, readLegacy: { .absent }, waitForSync: clock.wait)
        MockTransport.enqueue { request in
            precondition(request.httpMethod == "GET")
            throw URLError(.notConnectedToInternet)
        }
        await store.start()
        precondition(!store.isWorkspaceReady && store.state["draftFromAuthOnlyCache"] == nil)
        await waitUntil("old native cache verification retry") { clock.isWaiting }
        MockTransport.enqueue { request in
            precondition(request.httpMethod == "GET")
            return try stateReply(userID: a, email: "first@example.invalid", snapshot: nil, updatedAt: nil)
        }
        MockTransport.enqueue { request in
            precondition(request.httpMethod == "PUT")
            let params = try body(request)
            precondition(params["baseUpdatedAt"] == .null && params["state"]?["draftFromAuthOnlyCache"] == .bool(true))
            return (200, Data("{\"ok\":true,\"updatedAt\":600}".utf8))
        }
        clock.advance()
        await waitUntil("prior draft uploads after confirmed ownership") { store.status == .synced }
        precondition(store.isWorkspaceReady && store.state["draftFromAuthOnlyCache"] == .bool(true) && MockTransport.count == 0)
        print("PASS old email-only draft stays hidden until its saved token verifies the account")

        let newDirectory = directory.appendingPathComponent("new-registration")
        let newDisk = CloudDisk(directory: newDirectory)
        token = "older-token"
        try newDisk.save(ScheduleCache(user: authUser, state: oldDraft, dirty: true), token: "older-token")
        let registering = CloudStore(api: api, disk: newDisk, vault: vault, readLegacy: { .absent }, waitForSync: clock.wait)
        MockTransport.enqueue { _ in throw URLError(.notConnectedToInternet) }
        await registering.start()
        await waitUntil("older saved session retry") { clock.isWaiting }
        let gate = MockReplyGate()
        MockTransport.enqueue(gate: gate) { request in
            precondition(request.httpMethod == "POST" && request.url?.path == "/api/auth/app/register")
            return (200, Data("""
            {"ok":true,"token":"registration-token","user":{"email":"first@example.invalid","role":"user"}}
            """.utf8))
        }
        let newRegistration = Task {
            try await registering.register(email: "first@example.invalid", code: "123456",
                                           password: "fixture-only", appTransactionJWS: "fixture-jws")
        }
        await waitUntil("explicit account authentication cancels the older startup retry") { gate.isWaiting && !clock.isWaiting }
        MockTransport.enqueue { request in
            precondition(request.httpMethod == "GET" && request.value(forHTTPHeaderField: "Authorization") == "Bearer registration-token")
            return try stateReply(userID: a, email: "first@example.invalid", snapshot: nil, updatedAt: nil)
        }
        gate.release()
        try await newRegistration.value
        precondition(registering.isWorkspaceReady && registering.state["draftFromAuthOnlyCache"] == nil && MockTransport.count == 0)
        let archived = try FileManager.default.contentsOfDirectory(at: newDirectory, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.contains(".preserved-") }
        precondition(archived.count == 1)
        let preserved = try JSONDecoder().decode(ScheduleCache.self, from: Data(contentsOf: archived[0]))
        precondition(preserved.dirty && preserved.state["draftFromAuthOnlyCache"] == .bool(true))
        print("PASS explicit registration retires a saved-token retry and preserves an unowned same-email draft separately")

        let datedDirectory = directory.appendingPathComponent("dated-email-only")
        let datedDisk = CloudDisk(directory: datedDirectory)
        token = nil
        try datedDisk.save(ScheduleCache(user: authUser, state: oldDraft, base: CloudStore.emptySnapshot(),
                                         updatedAt: 650, dirty: true), token: "retired-token")
        let newAccount = CloudStore(api: api, disk: datedDisk, vault: vault, readLegacy: { .absent })
        MockTransport.enqueue { _ in
            (200, Data("""
            {"ok":true,"token":"fresh-token","user":{"email":"first@example.invalid","role":"user"}}
            """.utf8))
        }
        MockTransport.enqueue { _ in try stateReply(userID: a, email: "first@example.invalid", snapshot: nil, updatedAt: nil) }
        try await newAccount.register(email: "first@example.invalid", code: "123456",
                                      password: "fixture-only", appTransactionJWS: "fixture-jws")
        precondition(newAccount.isWorkspaceReady && newAccount.state["draftFromAuthOnlyCache"] == nil,
                     "A dated cache without a stable account ID must not be shared by a new token")
        print("PASS a new token cannot inherit a previously dated email-only cache")
    }

    @MainActor
    static func checkEntitlementRace(api: CloudAPI, directory: URL, a: String) async throws {
        let disk = CloudDisk(directory: directory)
        let vault = SessionVault(read: { "entitlement-account-token" }, write: { _ in }, clear: {})
        let store = CloudStore(api: api, disk: disk, vault: vault, readLegacy: { .absent })
        let initial = CloudStore.emptySnapshot()
        MockTransport.enqueue { _ in try stateReply(userID: a, email: "first@example.invalid", snapshot: initial, updatedAt: 700) }
        await store.start()
        MockTransport.enqueue { _ in (200, Data("{\"plan\":\"pro\"}".utf8)) }
        do {
            try await store.syncAppleEntitlements(["fixture-transaction"])
            preconditionFailure("A malformed plan response must not acknowledge the transaction")
        } catch CloudError.malformedResponse { }
        precondition(store.user?.plan == "free")

        let gate = MockReplyGate()
        var oldPlanWithNewSchedule = initial
        oldPlanWithNewSchedule["scheduleFromServer"] = .bool(true)
        MockTransport.enqueue(gate: gate) { request in
            precondition(request.httpMethod == "GET")
            return try stateReply(userID: a, email: "first@example.invalid", snapshot: oldPlanWithNewSchedule, updatedAt: 701)
        }
        let earlierState = Task { await store.sync() }
        await waitUntil("older state request is in flight") { gate.isWaiting }
        MockTransport.enqueue { request in
            precondition(request.httpMethod == "POST" && request.url?.path == "/api/plan/apple")
            return (200, Data("{\"ok\":true,\"plan\":\"pro\",\"planSource\":\"apple\",\"planExpiresAt\":1234}".utf8))
        }
        try await store.syncAppleEntitlements(["fixture-transaction"])
        gate.release()
        await earlierState.value
        precondition(store.user?.plan == "pro" && store.user?.source == "apple" && store.user?.expiresAt == 1234)
        precondition(store.state["scheduleFromServer"] == .bool(true))

        MockTransport.enqueue { _ in
            try stateReply(userID: a, email: "first@example.invalid", snapshot: oldPlanWithNewSchedule, updatedAt: 701)
        }
        await store.sync()
        precondition(store.user?.plan == "free" && MockTransport.count == 0)
        print("PASS plan acknowledgement is validated and an in-flight state read preserves the subsequently confirmed entitlement")

        let firstReceipt = MockReplyGate()
        MockTransport.enqueue(gate: firstReceipt) { request in
            let payload = try body(request)
            precondition(payload["signedTransactions"] == .array([.string("earlier-receipt")]))
            return (200, Data("{\"ok\":true,\"plan\":\"pro\",\"planExpiresAt\":1234}".utf8))
        }
        let firstUpdate = Task { try await store.syncAppleEntitlements(["earlier-receipt"]) }
        await waitUntil("earlier receipt is in flight") { firstReceipt.isWaiting }

        MockTransport.enqueue { request in
            let payload = try body(request)
            precondition(payload["signedTransactions"] == .array([.string("later-receipt")]))
            return (200, Data("{\"ok\":true,\"plan\":\"pro\",\"planExpiresAt\":5678}".utf8))
        }
        let sentRequests = MockTransport.requestCount
        var attempted = false
        let secondUpdate = Task {
            attempted = true
            try await store.syncAppleEntitlements(["later-receipt"])
        }
        await waitUntil("later receipt has reached entitlement sync") { attempted }
        try await Task.sleep(for: .milliseconds(150))
        precondition(MockTransport.requestCount == sentRequests,
                     "The second receipt must wait for the earlier response on the same account")

        firstReceipt.release()
        try await firstUpdate.value
        try await secondUpdate.value
        precondition(store.user?.expiresAt == 5678 && MockTransport.count == 0)
        print("PASS overlapping Apple receipt submissions are serialized and retain the latest confirmed plan")
    }

    static func body(_ request: URLRequest) throws -> JSONObject {
        if let data = request.httpBody { return try JSONDecoder().decode(JSONObject.self, from: data) }
        guard let stream = request.httpBodyStream else { throw URLError(.badURL) }
        stream.open()
        defer { stream.close() }
        var data = Data()
        let bytes = UnsafeMutablePointer<UInt8>.allocate(capacity: 1024)
        defer { bytes.deallocate() }
        while case let count = stream.read(bytes, maxLength: 1024), count > 0 {
            data.append(bytes, count: count)
        }
        return try JSONDecoder().decode(JSONObject.self, from: data)
    }

    static func stateReply(userID: String, email: String, snapshot: JSONObject?, updatedAt: Double?) throws -> (Int, Data) {
        let response: JSONObject = [
            "user": .object(["email": .string(email), "status": .string("approved"), "plan": .string("free"), "appAccountToken": .string(userID)]),
            "state": snapshot.map(JSONValue.object) ?? .null, "updatedAt": updatedAt.map(JSONValue.number) ?? .null,
        ]
        return (200, try JSONEncoder().encode(response))
    }

    static func authReply(userID: String, token: String, email: String = "first@example.invalid") -> (Int, Data) {
        (200, Data("""
        {"ok":true,"token":"\(token)","user":{"id":"\(userID)","email":"\(email)","role":"user"}}
        """.utf8))
    }

    static func conflictReply(snapshot: JSONObject, updatedAt: Double) throws -> (Int, Data) {
        (409, try JSONEncoder().encode(["remote": JSONValue.object(["state": .object(snapshot), "updatedAt": .number(updatedAt)])]))
    }
}
