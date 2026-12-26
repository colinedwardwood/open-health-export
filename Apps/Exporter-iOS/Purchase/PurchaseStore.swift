// SPDX-FileCopyrightText: 2026 Colin Edward Wood and contributors
// SPDX-License-Identifier: FSL-1.1-ALv2

import AppServices
import CoreDomain
import Foundation
import Observation
import StoreKit

/// #68: the one-time unlock (D-08a, D-08b), on StoreKit 2. This folder is the only
/// place StoreKit may appear (policycheck). Source builds never ask StoreKit
/// anything: without OHE_STORE_BUILD, everything is unlocked.
@MainActor
@Observable
final class PurchaseStore {
    static let shared = PurchaseStore()
    static let productID = IdentifierRoot.qualified("unlock")

    private(set) var state: UnlockState
    private(set) var product: Product?
    private(set) var purchasing = false
    private(set) var message: String?

    /// The App Store's localized price, once StoreKit has answered.
    var displayPrice: String? { product?.displayPrice }

    @ObservationIgnored private var updates: Task<Void, Never>?
    @ObservationIgnored private var refreshes = UnlockRefreshSequence()
    /// #210: called when the unlock turns on. After a reinstall nothing is saved, so the
    /// first refresh can land after launch already skipped the automatic work.
    @ObservationIgnored var onUnlockGained: (@MainActor () -> Void)?
    /// The one product request in flight. Buy and the screen's `.task` both await it,
    /// so a second request can't finish later and overwrite the first's answer.
    @ObservationIgnored private var productLoad: Task<Product?, Never>?

    private init() {
        state = Self.cachedState()
    }

    static var isStoreBuild: Bool {
        #if DEBUG
        if let forced = UITestFixtures.unlockState { return forced != .sourceBuild }
        #endif
        #if OHE_STORE_BUILD
        return true
        #else
        return false
        #endif
    }

    /// The last answer, readable from a background wake without waiting on StoreKit.
    nonisolated static func cachedState() -> UnlockState {
        #if DEBUG
        if let forced = UITestFixtures.unlockState { return forced }
        #endif
        #if OHE_STORE_BUILD
        return UnlockDecision.cached(UserDefaults.standard.string(forKey: SettingKey.unlockLastKnown.rawValue))
        #else
        return .sourceBuild
        #endif
    }

    /// Starts listening for purchases made elsewhere, Family Sharing changes and
    /// refunds, and refreshes once.
    func start() {
        guard Self.isStoreBuild, updates == nil else { return }
        #if DEBUG
        if UITestFixtures.unlockState != nil { return }
        #endif
        updates = Task { [weak self] in
            for await update in Transaction.updates {
                if case let .verified(transaction) = update {
                    await transaction.finish()
                }
                await self?.refresh()
            }
        }
        Task { await refresh() }
    }

    func refresh() async {
        guard Self.isStoreBuild else {
            state = .sourceBuild
            return
        }
        #if DEBUG
        if let forced = UITestFixtures.unlockState { state = forced; return }
        #endif
        let ticket = refreshes.begin()
        var currentRevoked: [Bool] = []
        for await result in Transaction.currentEntitlements {
            guard case let .verified(transaction) = result,
                  transaction.productID == Self.productID else { continue }
            currentRevoked.append(transaction.revocationDate != nil)
        }
        var latestRevoked: Bool?
        if currentRevoked.isEmpty, case let .verified(transaction)? = await Transaction.latest(for: Self.productID) {
            latestRevoked = transaction.revocationDate != nil
        }
        guard refreshes.isNewest(ticket) else { return }
        set(UnlockDecision.storeState(currentRevoked: currentRevoked, latestRevoked: latestRevoked))
    }

    func loadProduct() async {
        guard Self.isStoreBuild, product == nil else { return }
        let load: Task<Product?, Never>
        if let productLoad {
            load = productLoad
        } else {
            load = Task { try? await Product.products(for: [Self.productID]).first }
            productLoad = load
        }
        let loaded = await load.value
        // Only the first awaiter to finish clears the request; a nil answer is kept
        // out of `product` so a later call asks StoreKit again.
        if productLoad == load { productLoad = nil }
        if product == nil, let loaded { product = loaded }
    }

    func purchase() async {
        // One purchase at a time. Set before the first await, so a second tap (or a
        // second Buy button) sees it and Buy is disabled before StoreKit is asked.
        guard !purchasing else { return }
        purchasing = true
        defer { purchasing = false }
        // A screen can offer Buy before anything has asked StoreKit for the product.
        await loadProduct()
        guard let product else {
            message = "The App Store isn't reachable right now. Try again in a moment."
            return
        }
        do {
            switch try await product.purchase() {
            case let .success(.verified(transaction)):
                await transaction.finish()
                await refresh()
                message = nil
            case .success(.unverified):
                message = "The App Store couldn't verify the purchase. You haven't been charged twice; try Restore purchase."
            case .pending:
                message = "The purchase is waiting for approval, such as Ask to Buy."
            case .userCancelled:
                message = nil
            @unknown default:
                message = nil
            }
        } catch {
            message = "The purchase didn't go through. Nothing was charged."
        }
    }

    func restore() async {
        do {
            try await AppStore.sync()
            await refresh()
            message = state.isUnlocked ? nil : "No purchase was found for this Apple Account."
        } catch {
            message = "The App Store couldn't be reached to restore. Try again later."
        }
    }

    private func set(_ new: UnlockState) {
        let gained = new.isUnlocked && !state.isUnlocked
        state = new
        UserDefaults.standard.set(new.rawValue, forKey: SettingKey.unlockLastKnown.rawValue)
        if gained { onUnlockGained?() }
    }
}
