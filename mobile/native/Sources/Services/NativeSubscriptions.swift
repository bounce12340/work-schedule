import Combine
import Foundation
import StoreKit

@MainActor
enum NativeSubscriptions {
    static let monthlyID = "com.bounceto.workschedule.pro.monthly"
    static let yearlyID = "com.bounceto.workschedule.pro.yearly"
    static let productIDs = [monthlyID, yearlyID]

    enum Outcome: Equatable {
        case noPurchase, synchronized, applePending, validationPending, cancelled
    }

    @MainActor
    final class Recovery: ObservableObject {
        @Published fileprivate var pendingApproval: [UUID: PendingApproval] = [:]
        @Published fileprivate var pendingValidation: [UUID: Set<UInt64>] = [:]

        func pending(for accountToken: UUID?) -> Outcome? {
            guard let accountToken else { return nil }
            if pendingValidation[accountToken]?.isEmpty == false { return .validationPending }
            if pendingApproval[accountToken] != nil { return .applePending }
            return nil
        }
    }

    fileprivate struct PendingApproval {
        let productID: String
        let startedAt: Date
    }

    private final class DeliveryOptions {
        var finish: Bool
        var active: Bool

        init(finish: Bool, active: Bool) {
            self.finish = finish
            self.active = active
        }
    }

    private struct Delivery {
        let receipt: String
        let generation: UUID
        let options: DeliveryOptions
        let task: Task<Void, Error>
    }

    typealias Submit = @MainActor ([String]) async throws -> Void

    static let recovery = Recovery()
    private static var deliveries: [UInt64: Delivery] = [:]
    private static var purchasing = Set<UUID>()

    enum SubscriptionError: LocalizedError {
        case missingAccount, unexpectedProduct, unverified, wrongAccount, purchaseInProgress, unknownResult, noWindow

        var errorDescription: String? {
            switch self {
            case .missingAccount: "請先同步帳號，再訂閱或恢復購買。"
            case .unexpectedProduct: "找不到這個訂閱商品。"
            case .unverified: "Apple 購買憑證驗證失敗。"
            case .wrongAccount: "請登入原先購買時使用的工作排程帳號。"
            case .purchaseInProgress: "訂閱操作正在進行中，請稍後再試。"
            case .unknownResult: "暫時無法確認購買結果。"
            case .noWindow: "目前無法開啟 Apple 訂閱設定。"
            }
        }
    }

    static func appTransactionJWS() async throws -> String {
        let result = try await AppTransaction.shared
        guard case .verified = result else { throw SubscriptionError.unverified }
        return result.jwsRepresentation
    }

    static func products() async throws -> [Product] {
        let products = try await Product.products(for: productIDs)
        return productIDs.compactMap { id in products.first { $0.id == id } }
    }

    static func purchase(
        _ product: Product,
        accountToken: UUID?,
        generation: UUID,
        hasPro: Bool,
        isCurrentAccount: @MainActor () -> Bool,
        submit: @escaping Submit
    ) async throws -> Outcome {
        guard let accountToken else { throw SubscriptionError.missingAccount }
        guard productIDs.contains(product.id) else { throw SubscriptionError.unexpectedProduct }
        guard purchasing.insert(accountToken).inserted else { throw SubscriptionError.purchaseInProgress }
        defer { purchasing.remove(accountToken) }

        // A verified purchase may still be waiting for delivery. Recover it before starting a new purchase.
        let existing = try await reconcile(accountToken: accountToken, generation: generation,
                                           includeEntitlements: !hasPro, submit: submit)
        if existing != .noPurchase { return existing }

        try Task.checkCancellation()
        guard isCurrentAccount() else { throw SubscriptionError.wrongAccount }
        let startedAt = Date()
        switch try await product.purchase(options: [.appAccountToken(accountToken)]) {
        case .success(let result):
            guard case .verified(let transaction) = result else { throw SubscriptionError.unverified }
            guard productIDs.contains(transaction.productID) else { throw SubscriptionError.unexpectedProduct }
            guard transaction.appAccountToken == accountToken else { throw SubscriptionError.wrongAccount }
            do {
                try await deliver(transaction, receipt: result.jwsRepresentation, accountToken: accountToken,
                                  generation: generation, finish: true, active: true, submit: submit)
                return .synchronized
            } catch {
                return .validationPending
            }
        case .pending:
            recovery.pendingApproval[accountToken] = PendingApproval(productID: product.id, startedAt: startedAt)
            return .applePending
        case .userCancelled:
            return .cancelled
        @unknown default:
            throw SubscriptionError.unknownResult
        }
    }

    /// Called by the explicit Restore Purchases action because App Store may ask for authentication.
    static func restore(accountToken: UUID?, generation: UUID, submit: @escaping Submit) async throws -> Outcome {
        guard let accountToken else { throw SubscriptionError.missingAccount }
        try await AppStore.sync()
        return try await reconcile(accountToken: accountToken, generation: generation, submit: submit)
    }

    /// Call after login and on foreground so previously unfinished purchases can be delivered again.
    @discardableResult
    static func refresh(accountToken: UUID?, generation: UUID, submit: @escaping Submit) async throws -> Outcome {
        guard let accountToken else { return .noPurchase }
        return try await reconcile(accountToken: accountToken, generation: generation, submit: submit)
    }

    private static func reconcile(
        accountToken: UUID,
        generation: UUID,
        includeEntitlements: Bool = true,
        submit: @escaping Submit
    ) async throws -> Outcome {
        var seen = Set<UInt64>()
        var synchronized = false
        var firstError: Error?
        var entitlements: [UInt64: VerificationResult<Transaction>] = [:]

        func submitMatching(_ result: VerificationResult<Transaction>, unfinished: Bool) async throws {
            try Task.checkCancellation()
            guard let transaction = matchingTransaction(result, accountToken), seen.insert(transaction.id).inserted else { return }
            let active = entitlements[transaction.id] != nil || isActive(transaction)
            do {
                try await deliver(transaction, receipt: result.jwsRepresentation, accountToken: accountToken,
                                  generation: generation, finish: unfinished, active: active, submit: submit)
                synchronized = synchronized || active
            } catch {
                try Task.checkCancellation()
                if firstError == nil { firstError = error }
            }
        }

        if includeEntitlements {
            for await result in Transaction.currentEntitlements {
                try Task.checkCancellation()
                guard let transaction = matchingTransaction(result, accountToken) else { continue }
                entitlements[transaction.id] = result
            }
        }
        for await result in Transaction.unfinished {
            try await submitMatching(result, unfinished: true)
        }
        for result in entitlements.values {
            try await submitMatching(result, unfinished: false)
        }
        try Task.checkCancellation()
        if let pending = recovery.pending(for: accountToken) { return pending }
        if synchronized { return .synchronized }
        if let firstError { throw firstError }
        return .noPurchase
    }

    /// Attach to a SwiftUI task keyed to the signed-in account so changing accounts cancels the old listener.
    static func listen(accountToken: UUID?, generation: UUID, submit: @escaping Submit) async {
        guard let accountToken else { return }
        for await result in Transaction.updates {
            guard !Task.isCancelled else { return }
            guard let transaction = matchingTransaction(result, accountToken) else { continue }
            do {
                try await deliver(transaction, receipt: result.jwsRepresentation, accountToken: accountToken,
                                  generation: generation, finish: true, active: isActive(transaction), submit: submit)
            } catch {
                // StoreKit retains the unfinished transaction and refresh will retry delivery.
                if Task.isCancelled { return }
            }
        }
    }

    static func manage() async throws {
        guard let scene = NativeIdentity.activeScene else { throw SubscriptionError.noWindow }
        try await AppStore.showManageSubscriptions(in: scene)
    }

    private static func deliver(
        _ transaction: Transaction,
        receipt: String,
        accountToken: UUID,
        generation: UUID,
        finish: Bool,
        active: Bool,
        submit: @escaping Submit
    ) async throws {
        try Task.checkCancellation()
        if active, let approval = recovery.pendingApproval[accountToken],
           approval.productID == transaction.productID, approval.startedAt <= transaction.purchaseDate {
            recovery.pendingApproval[accountToken] = nil
        }

        let id = transaction.id
        while let delivery = deliveries[id] {
            if delivery.receipt == receipt {
                delivery.options.finish = delivery.options.finish || finish
                delivery.options.active = delivery.options.active || active
                do {
                    return try await delivery.task.value
                } catch {
                    // A renewed session can retry after the earlier session's response was discarded.
                    if delivery.generation == generation { throw error }
                }
            } else {
                // A changed receipt, such as a revocation, must be delivered after the earlier version.
                _ = try? await delivery.task.value
            }
            try Task.checkCancellation()
        }

        let options = DeliveryOptions(finish: finish, active: active)
        let task = Task<Void, Error> {
            defer { deliveries[id] = nil }
            do {
                // Send one receipt at a time because a batch can succeed with individual receipts rejected.
                try await submit([receipt])
            } catch {
                if options.active {
                    recovery.pendingValidation[accountToken, default: []].insert(id)
                } else {
                    recovery.pendingValidation[accountToken]?.remove(id)
                }
                throw error
            }
            if options.finish { await transaction.finish() }
            recovery.pendingValidation[accountToken]?.remove(id)
        }
        deliveries[id] = Delivery(receipt: receipt, generation: generation, options: options, task: task)
        try await task.value
    }

    private static func isActive(_ transaction: Transaction) -> Bool {
        transaction.revocationDate == nil && !transaction.isUpgraded && (transaction.expirationDate ?? .distantPast) > Date()
    }

    private static func matchingTransaction(_ result: VerificationResult<Transaction>, _ accountToken: UUID) -> Transaction? {
        guard case .verified(let transaction) = result,
              productIDs.contains(transaction.productID), transaction.appAccountToken == accountToken else {
            return nil
        }
        return transaction
    }
}
