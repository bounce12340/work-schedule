import Combine
import Foundation

@MainActor
final class CloudStore: ObservableObject {
    @Published private(set) var state: JSONObject = CloudStore.emptySnapshot()
    @Published private(set) var user: CloudUser?
    @Published private(set) var isWorkspaceReady = false
    @Published private(set) var status: CloudStatus = .signedOut
    @Published private(set) var message: String?
    @Published private(set) var conflict: CloudConflict?

    private let api: CloudAPI
    private let disk: CloudDisk
    private let vault: SessionVault
    private let readLegacy: @MainActor () async -> LegacyScheduleProbe
    private let waitForSync: @MainActor (Duration) async throws -> Void
    private var token: String?
    private(set) var sessionGeneration = UUID()
    private var base: JSONObject?
    private var updatedAt: Int64?
    private var dirty = false
    var hasPendingChanges: Bool { dirty }
    private var scheduledSync: Task<Void, Never>?
    private var automaticSync: Task<Void, Never>?
    private var retryStep = 0
    private var isForeground = true
    private var managingSession = false
    private var syncing = false
    private var entitlementRevision = 0
    private var appleSyncWaiters: [String: [CheckedContinuation<Void, Never>]] = [:]

    private static let retryDelays: [Duration] = [.seconds(2), .seconds(4), .seconds(8), .seconds(16), .seconds(30), .seconds(60)]

    init(api: CloudAPI = CloudAPI(), disk: CloudDisk = CloudDisk(),
         vault: SessionVault = .keychain, readLegacy: (@MainActor () async -> LegacyScheduleProbe)? = nil,
         waitForSync: @escaping @MainActor (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) {
        self.api = api
        self.disk = disk
        self.vault = vault
        self.readLegacy = readLegacy ?? { await LegacyScheduleReader().read() }
        self.waitForSync = waitForSync
    }

    static func supports(_ snapshot: JSONObject) -> Bool {
        guard let version = snapshot["version"]?.int else { return false }
        return (1...3).contains(version)
    }

    static func emptySnapshot() -> JSONObject {
        let year = Calendar(identifier: .gregorian).component(.year, from: Date())
        return [
            "version": .number(3),
            "majorProjects": .array([]),
            "items": .array([]),
            "ganttProjects": .array([]),
            "dailyLogs": .object([:]),
            "customHolidays": .array([]),
            "customWorkdays": .array([]),
            "absences": .object([:]),
            "selectedGanttProjectId": .null,
            "availableYears": .array(((year - 1)...(year + 2)).map { .number(Double($0)) }),
        ]
    }

    func start() async {
        guard user == nil, !managingSession else { return }
        let generation = sessionGeneration
        managingSession = true
        defer { if sessionGeneration == generation { managingSession = false } }
        status = .checking
        do {
            guard let savedToken = try vault.read() else {
                status = .signedOut
                return
            }
            token = savedToken
            do {
                if let cache = try disk.active(token: savedToken), Self.isVerified(cache) {
                    apply(cache)
                }
            } catch {
                message = error.localizedDescription
            }
            await runSync(generation: generation)
        } catch {
            if sessionGeneration == generation { report(error) }
        }
    }

    func retryConnection() async {
        resetRetry()
        if token == nil { await start() }
        else { await runSync(generation: sessionGeneration) }
    }

    func setForeground(_ foreground: Bool) async {
        guard !Task.isCancelled, isForeground != foreground else { return }
        isForeground = foreground
        if foreground {
            await retryConnection()
        } else {
            cancelScheduledSync()
            automaticSync?.cancel()
        }
    }

    func login(email: String, password: String) async throws {
        try await authenticate("/api/auth/app/login", body: ["email": .string(email), "password": .string(password)])
    }

    func sendRegistrationCode(email: String) async throws {
        let reply = try await api.send("POST", "/api/auth/app/code", body: ["email": .string(email)])
        try reply.validate()
    }

    func register(email: String, code: String, password: String, appTransactionJWS: String) async throws {
        try await authenticate("/api/auth/app/register", body: [
            "email": .string(email), "code": .string(code), "password": .string(password),
            "appTransactionJws": .string(appTransactionJWS),
        ])
    }

    func signInWithApple(idToken: String, authorizationCode: String?, nonce: String) async throws {
        try await authenticate("/api/auth/app/oauth", body: Self.appleBody(idToken, authorizationCode, nonce))
    }

    func signInWithGoogle(authorizationCode: String, codeVerifier: String, redirectURI: String) async throws {
        try await authenticate("/api/auth/app/oauth", body: Self.googleBody(authorizationCode, codeVerifier, redirectURI))
    }

    func logout(pushToken: String? = nil, generation: UUID? = nil) async throws {
        if let generation, sessionGeneration != generation { throw CloudError.noSession }
        let previousToken = token
        // Drop access locally before waiting for the best-effort revoke.
        // Any previous async operation now belongs to a retired session.
        try clearSession()
        if let previousToken {
            if let pushToken, let value = try? Self.pushToken(pushToken) {
                _ = try? await api.send("DELETE", "/api/push/register", body: ["token": .string(value)], token: previousToken)
            }
            _ = try? await api.send("POST", "/api/auth/logout", token: previousToken)
        }
    }

    func deleteAccount(password: String) async throws {
        try await removeAccount(body: ["password": .string(password)])
    }

    func deleteAccountWithApple(idToken: String, authorizationCode: String?, nonce: String, generation: UUID) async throws {
        try await removeAccount(body: Self.appleBody(idToken, authorizationCode, nonce), generation: generation)
    }

    func deleteAccountWithGoogle(authorizationCode: String, codeVerifier: String, redirectURI: String, generation: UUID) async throws {
        try await removeAccount(body: Self.googleBody(authorizationCode, codeVerifier, redirectURI), generation: generation)
    }

    func changePassword(oldPassword: String, newPassword: String) async throws {
        _ = try await authorized("POST", "/api/auth/password", body: [
            "oldPassword": .string(oldPassword), "newPassword": .string(newPassword),
        ])
    }

    private static let cappedScheduleCollections = ["majorProjects", "ganttProjects"]
    private static let freeProjectLimit = 3

    func canAddProject(in collection: String) -> Bool {
        isWorkspaceReady && (user?.isPro == true || (state[collection]?.array?.count ?? 0) < Self.freeProjectLimit)
    }

    func updateState(_ edit: (inout JSONObject) -> Void) {
        guard isWorkspaceReady, user != nil, token != nil else { return }
        var next = state
        edit(&next)
        guard next != state, Self.supports(next) else { return }
        if user?.isPro != true, Self.cappedScheduleCollections.contains(where: { key in
            let previousCount = state[key]?.array?.count ?? 0
            return (next[key]?.array?.count ?? 0) > max(previousCount, Self.freeProjectLimit)
        }) {
            message = "免費方案最多可新增 3 個工作分類及 3 個甘特專案。"
            return
        }
        state = next
        dirty = true
        if conflict == nil { status = .pending }
        message = nil
        do { try persist() }
        catch { report(error) }
        resetRetry()
        scheduleSync(after: .milliseconds(1_200))
    }

    func sync() async {
        resetRetry()
        await runSync(generation: sessionGeneration)
    }

    private func runSync(generation: UUID, verifyingUser: Bool = false) async {
        guard sessionGeneration == generation, let token, !syncing, conflict == nil else { return }
        syncing = true
        let previousStatus = status
        let previousMessage = message
        let wasDirty = dirty
        defer { if sessionGeneration == generation { syncing = false } }
        do {
            try await synchronize(token: token, generation: generation, verifyingUser: verifyingUser)
            guard sessionGeneration == generation else { return }
            if dirty, conflict == nil { scheduleRetry() }
            else { resetRetry() }
        }
        catch {
            guard sessionGeneration == generation else { return }
            if Self.isCancellation(error) {
                if status == .syncing {
                    if isWorkspaceReady, wasDirty, !dirty {
                        status = .synced
                    } else {
                        status = previousStatus == .checking ? .failed : previousStatus
                    }
                    message = previousMessage
                }
                // The next foreground may have arrived while a cancelled request was unwinding.
                scheduleRetry()
            } else {
                report(error)
                if Self.isRecoverable(error) { scheduleRetry() }
                else { cancelScheduledSync() }
            }
        }
    }

    func resolveConflict(_ choice: CloudConflictChoice) async {
        guard let conflict else { return }
        let generation = sessionGeneration
        let merged = SnapshotMerge.merge(base: base, local: state, remote: conflict.remote, choice: choice)
        adoptResolution(merged.state, against: conflict.remote, at: conflict.updatedAt)
        resetRetry()
        do {
            try persist()
            if dirty { await runSync(generation: generation) }
        } catch {
            if sessionGeneration == generation { report(error) }
        }
    }

    func listShares() async throws -> JSONObject {
        try await authorized("GET", "/api/shares")
    }

    func createShare(kind: String, resourceId: String, permission: String, email: String, generation: UUID? = nil) async throws {
        let generation = generation ?? sessionGeneration
        try await flushBeforeSharing(generation: generation)
        _ = try await authorized("POST", "/api/shares", body: [
            "kind": .string(kind), "resourceId": .string(resourceId), "permission": .string(permission), "email": .string(email),
        ], generation: generation)
    }

    func deleteShare(id: String) async throws {
        _ = try await authorized("DELETE", "/api/shares/\(CloudAPI.segment(id))")
    }

    func updateShared(id: String, resource: JSONObject) async throws {
        _ = try await authorized("PUT", "/api/shared/\(CloudAPI.segment(id))", body: ["resource": .object(resource)])
    }

    func projectShareStatus(projectId: String) async throws -> JSONObject? {
        try await authorized("GET", Self.projectSharePath(projectId))["active"]?.object
    }

    func createProjectShare(projectId: String, include: [String] = []) async throws -> URL {
        let generation = sessionGeneration
        try await flushBeforeSharing(generation: generation)
        let result = try await authorized("POST", Self.projectSharePath(projectId),
                                          body: ["include": .array(include.map(JSONValue.string))], generation: generation)
        guard let rawURL = result["url"]?.string, let url = URL(string: rawURL), url.scheme == "https" else {
            throw CloudError.malformedResponse
        }
        return url
    }

    func revokeProjectShare(projectId: String) async throws {
        _ = try await authorized("DELETE", Self.projectSharePath(projectId))
    }

    func syncAppleEntitlements(_ signedTransactions: [String], generation: UUID? = nil) async throws {
        guard !signedTransactions.isEmpty else { return }
        let generation = generation ?? sessionGeneration
        try Task.checkCancellation()
        guard sessionGeneration == generation, let account = user?.email.lowercased() else {
            throw CloudError.noSession
        }

        // Wait for the previous submission and its response before sending this account's next receipt.
        if appleSyncWaiters[account] == nil {
            appleSyncWaiters[account] = []
        } else {
            await withCheckedContinuation { appleSyncWaiters[account, default: []].append($0) }
        }
        defer {
            if appleSyncWaiters[account]?.isEmpty == false {
                appleSyncWaiters[account]?.removeFirst().resume()
            } else {
                appleSyncWaiters[account] = nil
            }
        }

        for start in stride(from: 0, to: signedTransactions.count, by: 20) {
            try Task.checkCancellation()
            let batch = signedTransactions[start ..< min(start + 20, signedTransactions.count)]
            let plan = try await authorized("POST", "/api/plan/apple",
                                            body: ["signedTransactions": .array(batch.map(JSONValue.string))], generation: generation)
            guard sessionGeneration == generation, var current = user else { throw CloudError.noSession }
            guard plan["ok"] == .bool(true), let confirmed = plan["plan"]?.string,
                  confirmed == "free" || confirmed == "pro" else { throw CloudError.malformedResponse }
            current.plan = confirmed
            current.source = plan["planSource"]?.string
            current.expiresAt = plan["planExpiresAt"]?.int.map(Int64.init)
            entitlementRevision += 1
            user = current
            try persist()
        }
    }

    func registerPush(token: String, environment: String, generation: UUID) async throws {
        let value = try Self.pushToken(token)
        _ = try await authorized("POST", "/api/push/register", body: ["token": .string(value), "environment": .string(environment)],
                                 generation: generation)
    }

    func unregisterPush(token: String) async throws {
        let value = try Self.pushToken(token)
        _ = try await authorized("DELETE", "/api/push/register", body: ["token": .string(value)])
    }

    private struct Authentication: Decodable {
        let token: String
        let user: CloudUser
    }

    private struct Remote: Decodable {
        let user: CloudUser
        let state: JSONObject?
        let updatedAt: Int64?

        private enum CodingKeys: String, CodingKey { case user, state, updatedAt }

        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            user = try values.decode(CloudUser.self, forKey: .user)
            state = try values.decode(Optional<JSONObject>.self, forKey: .state)
            updatedAt = try values.decode(Optional<Int64>.self, forKey: .updatedAt)
        }
    }

    private struct WriteResult: Decodable {
        let updatedAt: Int64
    }

    private struct VersionedState: Decodable {
        let state: JSONObject
        let updatedAt: Int64
    }

    private struct WriteConflict: Decodable {
        let remote: VersionedState
    }

    private func authenticate(_ path: String, body: JSONObject) async throws {
        guard !managingSession, user == nil else { return }
        retireSyncTasks()
        token = nil
        let generation = sessionGeneration
        managingSession = true
        defer { if sessionGeneration == generation { managingSession = false } }
        let reply = try await api.send("POST", path, body: body)
        guard sessionGeneration == generation else { throw CancellationError() }
        try reply.validate()
        let authorization = try reply.decode(Authentication.self)
        try vault.write(authorization.token)
        token = authorization.token
        status = .checking
        user = authorization.user
        if let cache = matchingCache(for: authorization.user), Self.isVerified(cache) {
            apply(cache)
        }
        await runSync(generation: generation, verifyingUser: true)
    }

    private func synchronize(token: String, generation: UUID, verifyingUser: Bool) async throws {
        try Task.checkCancellation()
        status = .syncing
        message = nil
        if !isWorkspaceReady || !dirty || verifyingUser {
            let planAtRequest = entitlementRevision
            let reply = try await api.send("GET", "/api/state", token: token)
            guard sessionGeneration == generation else { return }
            try Task.checkCancellation()
            try validateSession(reply)
            let remote = try reply.decode(Remote.self)
            guard (remote.state == nil) == (remote.updatedAt == nil) else { throw CloudError.malformedResponse }
            if let remoteState = remote.state, !Self.supports(remoteState) { throw CloudError.invalidState }
            let previous = user
            if let previous, !previous.matches(remote.user) {
                try clearSession()
                throw CloudError.noSession
            }
            if !isWorkspaceReady {
                if let cache = recoverableCache(for: remote.user, token: token) {
                    applyState(cache)
                } else {
                    try disk.preservePendingSchedule(email: remote.user.email)
                }
            }
            var confirmed = remote.user
            if entitlementRevision != planAtRequest, let previous {
                // The plan POST confirmed these fields while this state GET was in flight.
                confirmed.plan = previous.plan
                confirmed.source = previous.source
                confirmed.expiresAt = previous.expiresAt
            }
            user = confirmed
            if conflict == nil, let remoteState = remote.state, let remoteDate = remote.updatedAt {
                mergeRemote(remoteState, at: remoteDate)
            }
            isWorkspaceReady = true
            try persist()
        }
        try await pushPending(for: token, generation: generation)
        guard sessionGeneration == generation, !dirty, conflict == nil else { return }
        try Task.checkCancellation()
        if disk.allowsLegacyImport() {
            let probe = await readLegacy()
            guard sessionGeneration == generation else { return }
            try Task.checkCancellation()
            // A user can edit the native schedule while WebKit is opening its
            // old store. Settle those edits before comparing the legacy branch.
            try await pushPending(for: token, generation: generation)
            guard sessionGeneration == generation, !dirty, conflict == nil else { return }
            try reconcileLegacy(probe)
            try await pushPending(for: token, generation: generation)
        }
        if sessionGeneration == generation, !dirty, conflict == nil { status = .synced }
    }

    private func pushPending(for token: String, generation: UUID) async throws {
        var retriedConflict = false
        while sessionGeneration == generation, isWorkspaceReady, dirty, conflict == nil {
            try Task.checkCancellation()
            let sent = state
            let reply = try await api.send("PUT", "/api/state", body: [
                "state": .object(sent), "baseUpdatedAt": updatedAt.map { .number(Double($0)) } ?? .null,
            ], token: token)
            guard sessionGeneration == generation else { return }
            if reply.status == 409 {
                let remote = try reply.decode(WriteConflict.self).remote
                guard Self.supports(remote.state) else { throw CloudError.invalidState }
                mergeRemote(remote.state, at: remote.updatedAt)
                try persist()
                if !dirty || conflict != nil || retriedConflict { return }
                // Keep the latest safe merge, but only retry once in this pass.
                retriedConflict = true
                continue
            }
            try validateSession(reply)
            updatedAt = try reply.decode(WriteResult.self).updatedAt
            base = sent
            dirty = state != sent
            try persist()
        }
    }

    private func reconcileLegacy(_ probe: LegacyScheduleProbe) throws {
        switch probe {
        case .unavailable:
            return
        case .absent:
            try disk.preventLegacyImport()
        case .found(let legacy):
            guard let user, legacy.user.matches(user) else { return }
            let legacyState = ScheduleDocument(legacy.state).state
            let legacyBase = legacy.base.map { ScheduleDocument($0).state }
            if let updatedAt, legacyState != legacyBase {
                let remote = state
                let merge = SnapshotMerge.merge(base: legacyBase, local: legacyState, remote: remote)
                if merge.conflicts.isEmpty {
                    adoptResolution(merge.state, against: remote, at: updatedAt)
                } else {
                    state = legacyState
                    base = legacyBase
                    // A relaunch must rediscover the conflict before it can
                    // write again, even if the old version number was missing.
                    self.updatedAt = nil
                    dirty = true
                    conflict = CloudConflict(remote: remote, updatedAt: updatedAt, paths: merge.conflicts)
                    status = .conflict
                }
            } else if updatedAt == nil, state != legacyState {
                state = legacyState
                dirty = true
                status = .pending
            }
            // Mark completion only after any recovered draft is durable.
            try persist()
            try disk.preventLegacyImport()
        }
    }

    private func mergeRemote(_ remote: JSONObject, at version: Int64) {
        let remote = ScheduleDocument(remote).state
        guard dirty else {
            adoptResolution(remote, against: remote, at: version)
            return
        }
        let merge = SnapshotMerge.merge(base: base, local: state, remote: remote)
        if merge.conflicts.isEmpty {
            adoptResolution(merge.state, against: remote, at: version)
        } else {
            conflict = CloudConflict(remote: remote, updatedAt: version, paths: merge.conflicts)
            status = .conflict
        }
    }

    private func adoptResolution(_ resolved: JSONObject, against remote: JSONObject, at version: Int64) {
        state = resolved
        base = remote
        updatedAt = version
        dirty = resolved != remote
        conflict = nil
        status = dirty ? .pending : .synced
    }

    private func removeAccount(body: JSONObject, generation: UUID? = nil) async throws {
        let generation = generation ?? sessionGeneration
        guard sessionGeneration == generation, let email = user?.email, !managingSession else { throw CloudError.noSession }
        managingSession = true
        defer { if sessionGeneration == generation { managingSession = false } }
        _ = try await authorized("DELETE", "/api/auth/account", body: body, generation: generation)
        guard sessionGeneration == generation else { throw CloudError.noSession }
        let clear = Result { try clearSession() }
        try disk.deleteSchedule(email: email)
        try clear.get()
    }

    func authorized(_ method: String, _ path: String, body: JSONObject? = nil, generation: UUID? = nil) async throws -> JSONObject {
        let generation = generation ?? sessionGeneration
        guard sessionGeneration == generation, let token, user != nil else { throw CloudError.noSession }
        let reply = try await api.send(method, path, body: body, token: token)
        guard sessionGeneration == generation else { throw CloudError.noSession }
        try validateSession(reply)
        return try reply.decode(JSONObject.self)
    }

    private func validateSession(_ reply: CloudAPI.Reply) throws {
        if reply.status == 401 {
            try clearSession()
            message = "登入憑證已過期，請重新登入。"
        }
        try reply.validate()
    }

    private func matchingCache(for user: CloudUser) -> ScheduleCache? {
        guard let accountID = user.appAccountToken ?? user.id,
              let cache = try? disk.load(email: user.email), Self.supports(cache.state),
              accountID == (cache.user.appAccountToken ?? cache.user.id) else { return nil }
        return cache
    }

    private func recoverableCache(for user: CloudUser, token: String) -> ScheduleCache? {
        if let cache = try? disk.active(token: token), Self.supports(cache.state), cache.user.matches(user) {
            return cache
        }
        return matchingCache(for: user)
    }

    private static func isVerified(_ cache: ScheduleCache) -> Bool {
        // The native state response supplies a stable account token, even when it has no saved schedule.
        Self.supports(cache.state) && (cache.user.appAccountToken != nil || cache.updatedAt != nil)
    }

    private func apply(_ cache: ScheduleCache) {
        applyState(cache)
        user = cache.user
        isWorkspaceReady = true
    }

    private func applyState(_ cache: ScheduleCache) {
        state = ScheduleDocument(cache.state).state
        base = cache.base.map { ScheduleDocument($0).state }
        updatedAt = cache.updatedAt
        dirty = cache.dirty && state != base
        if dirty, let saved = cache.unresolvedConflict {
            conflict = CloudConflict(remote: saved.remote, updatedAt: saved.updatedAt, paths: saved.paths)
            status = .conflict
        }
    }

    private func persist() throws {
        guard isWorkspaceReady, let user, let token else { return }
        let unresolved = conflict.map { ScheduleCache.Conflict(remote: $0.remote, updatedAt: $0.updatedAt, paths: $0.paths) }
        let cache = ScheduleCache(user: user, state: state, base: base, updatedAt: updatedAt, dirty: dirty,
                                  unresolvedConflict: unresolved)
        try disk.save(cache, token: token)
    }

    private func retireSyncTasks() {
        sessionGeneration = UUID()
        resetRetry()
        automaticSync?.cancel()
        automaticSync = nil
        syncing = false
    }

    private func clearSession() throws {
        retireSyncTasks()
        managingSession = false
        token = nil
        isWorkspaceReady = false
        user = nil
        entitlementRevision = 0
        state = Self.emptySnapshot()
        base = nil
        updatedAt = nil
        dirty = false
        conflict = nil
        status = .signedOut
        message = nil
        let clearCredential = Result { try vault.clear() }
        let hideCache = Result { try disk.deactivate() }
        try clearCredential.get()
        try hideCache.get()
    }

    private func report(_ error: Error) {
        status = error is URLError && user != nil ? .offline : .failed
        message = error.localizedDescription
    }

    private static func isCancellation(_ error: Error) -> Bool {
        error is CancellationError || (error as? URLError)?.code == .cancelled
    }

    private static func isRecoverable(_ error: Error) -> Bool {
        if let error = error as? URLError {
            switch error.code {
            case .timedOut, .cannotFindHost, .cannotConnectToHost, .networkConnectionLost, .dnsLookupFailed,
                 .notConnectedToInternet, .resourceUnavailable, .internationalRoamingOff, .callIsActive, .dataNotAllowed:
                return true
            default:
                return false
            }
        }
        guard let response = (error as? CloudError)?.statusCode else { return false }
        return response == 408 || response == 429 || (500...599).contains(response)
    }

    private func cancelScheduledSync() {
        scheduledSync?.cancel()
        scheduledSync = nil
    }

    private func resetRetry() {
        retryStep = 0
        cancelScheduledSync()
    }

    private func scheduleRetry() {
        guard isForeground, token != nil, conflict == nil, scheduledSync == nil else { return }
        let delay = Self.retryDelays[retryStep]
        retryStep = min(retryStep + 1, Self.retryDelays.count - 1)
        scheduleSync(after: delay)
    }

    private func scheduleSync(after delay: Duration) {
        guard isForeground, token != nil, conflict == nil else { return }
        let generation = sessionGeneration
        let wait = waitForSync
        scheduledSync = Task { @MainActor [weak self] in
            do { try await wait(delay) }
            catch { return }
            guard let self, self.sessionGeneration == generation, self.isForeground, !Task.isCancelled else { return }
            let task = self.scheduledSync
            self.scheduledSync = nil
            guard !self.syncing else { return }
            self.automaticSync = task
            await self.runSync(generation: generation)
            if self.sessionGeneration == generation { self.automaticSync = nil }
        }
    }

    private func flushBeforeSharing(generation: UUID) async throws {
        if dirty { await runSync(generation: generation) }
        guard sessionGeneration == generation, user != nil else { throw CloudError.noSession }
        guard isWorkspaceReady, !dirty else { throw CloudError.pendingSchedule }
    }

    private static func pushToken(_ token: String) throws -> String {
        let token = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty else { throw CloudError.invalidPushToken }
        return token
    }

    private static func projectSharePath(_ projectId: String) -> String {
        "/api/projects/\(CloudAPI.segment(projectId))/share"
    }

    private static func appleBody(_ idToken: String, _ code: String?, _ nonce: String) -> JSONObject {
        var body: JSONObject = ["provider": .string("apple"), "idToken": .string(idToken), "nonce": .string(nonce)]
        if let code { body["authorizationCode"] = .string(code) }
        return body
    }

    private static func googleBody(_ code: String, _ verifier: String, _ uri: String) -> JSONObject {
        ["provider": .string("google"), "authorizationCode": .string(code), "codeVerifier": .string(verifier), "redirectUri": .string(uri)]
    }
}
