// Copies from the App Store are paid for there, so they have no license key to check.
#if !APPSTORE
import AppKit
import Combine
import Network
import OutboundCore

/// Whether this copy may fly. Release builds need a license key bought from the store; builds made for
/// development run without one and say so in the caption.
///
/// Buying from the app takes no typing: it starts a checkout of its own through the site, opens it in the
/// browser, and watches for the purchase, unlocking itself once the key exists. Buying on the site ends on a
/// thank-you page whose button hands the checkout to the app the same way.
@MainActor
final class LicenseController: ObservableObject {
    @Published private(set) var record: LicenseRecord?
    @Published private(set) var status: LicenseStatus
    @Published private(set) var busy = false
    @Published private(set) var message: String? {
        // A new message, or none, is not about the failure before it.
        didSet { failure = nil }
    }
    /// The store's refusal the message tells of, when it is one.
    @Published private(set) var failure: Polar.Failure?

    /// The key is on as many Macs as it allows, which only freeing one in the customer portal, or in Settings on the
    /// other Mac, can fix: worth a button that goes there.
    var offersPortal: Bool { Self.offersPortal(for: failure) }

    nonisolated static func offersPortal(for failure: Error?) -> Bool {
        if case .tooManyMacs = failure as? Polar.Failure { return true }
        return false
    }

    private func fail(_ error: Error) {
        message = error.localizedDescription
        failure = error as? Polar.Failure
    }
    /// A purchase started from the app is being watched for.
    @Published private(set) var waitingForPurchase = false
    var onChange: (Bool) -> Void = { _ in }

    static var isGated: Bool {
        #if DEBUG
        // OUTBOUND_GATED=1 tries the paid flow from a development build.
        ProcessInfo.processInfo.environment["OUTBOUND_GATED"] != nil
        #else
        true
        #endif
    }

    private var watch: Task<Void, Never>?
    private var pending: (checkout: UUID, started: Date, url: URL?)?
    private static let pendingKey = "pendingCheckout"

    /// Where the license is kept between launches.
    struct Vault: Sendable {
        var load: @Sendable () -> LicenseRecord?
        var save: @Sendable (LicenseRecord) -> Bool
        var delete: @Sendable () -> Void

        static let keychain = Vault(load: LicenseKeychain.load, save: LicenseKeychain.save, delete: LicenseKeychain.delete)
    }

    private let polar: Polar
    private let shop: Shop
    private let vault: Vault
    /// This Mac's code for a key (MacCode).
    private let macCode: @Sendable (String) -> String

    /// A try that couldn't reach the store waits this long before the next, unless the network comes back first.
    var retryAfter: TimeInterval = 3600
    /// How long a key locked only for want of a check waits for one at launch before Outbound asks for it.
    var launchPatience: Duration = .seconds(30)
    private var checking = false
    private var lastTry: Date?
    /// The last try found this Mac offline, so the network coming back is worth a try at once.
    private var triedOffline = false
    private var checkTimer: Timer?
    private var network: NWPathMonitor?

    init(polar: Polar = Polar(), shop: Shop = Shop(), vault: Vault = .keychain,
         macCode: @escaping @Sendable (String) -> String = MacCode.code) {
        self.polar = polar
        self.shop = shop
        self.vault = vault
        self.macCode = macCode
        let saved = vault.load()
        record = saved
        status = LicenseStatus(saved)
    }

    /// Locked, with a check of the key due that may unlock it: a key pasted offline that went past its grace period
    /// without being activated, or one the store refused more than a day ago. The window waits for that check, so it
    /// never opens only to close again, or to grow the store's answer a moment later.
    var awaitsCheck: Bool {
        guard !unlocks, let record else { return false }
        return isDue(record)
    }

    var unlocks: Bool {
        !Self.isGated || status.unlocksWallpaper
    }

    var macName: String {
        Host.current().localizedName ?? "Mac"
    }

    /// How the license stands on this Mac, in a few words, for Settings. A key refunded, or not checked for too long,
    /// is kept but no longer unlocks it: the message says which.
    var statusLine: String {
        if !Self.isGated { return String(localized: "Development build") }
        if record == nil || !unlocks { return String(localized: "Not active on this Mac") }
        return String(localized: "Active on \(macName)")
    }

    func activate(_ typed: String) async {
        let key = LicenseStatus.clean(typed)
        guard !key.isEmpty, !busy else { return }
        busy = true
        message = nil
        defer { busy = false }
        await checkFinished()
        do {
            try await activateKey(key)
        } catch {
            fail(error)
        }
    }

    /// A check running in the background finishes before a key is pasted or claimed, so the two never activate the
    /// same key at once.
    private func checkFinished() async {
        while checking { try? await Task.sleep(for: .milliseconds(50)) }
    }

    private func activateKey(_ key: String) async throws {
        let previous = record
        // The same key pasted again: confirm this Mac's activation rather than taking another of the key's.
        if let previous, previous.key == key, previous.isActivated {
            do {
                store(try await polar.validate(previous))
                return
            } catch Polar.Failure.unknownKey {
                // Its activation is gone, freed in the customer portal or from another Mac: activate again below.
            } catch where Polar.Failure.outOfReach(error) && LicenseStatus(previous).unlocksWallpaper {
                // Confirmed before and still good, so it keeps working offline.
                message = nil
                return
            }
        }
        let replaced = previous.flatMap { $0.key != key && $0.isActivated ? $0 : nil }
        let activated: LicenseRecord
        do {
            activated = try await activation(for: key)
        } catch where Polar.Failure.outOfReach(error) && LicenseStatus.looksLikeKey(key) {
            // Offline, or the store is down: Outbound unlocks now and activates the key once the store can be reached,
            // when a key the store refuses locks it again. A key still working here stays until the new one can be
            // activated and the old one given back, and one the store has already refused stays locked.
            if let replaced, LicenseStatus(replaced).unlocksWallpaper { throw error }
            let same = previous?.key == key ? previous : nil
            if same?.revokedAt != nil { throw error }
            if let replaced { try? await polar.deactivate(replaced) }
            let earlier = same.flatMap { $0.isActivated ? nil : $0.validatedAt }
            store(LicenseRecord(key: key, activationID: "", validatedAt: firstPasted(key, earlier)))
            lastTry = .now
            triedOffline = Polar.Failure.offline(error)
            return
        }
        // Only once the new key is activated does the old one give its place back.
        if let replaced { try? await polar.deactivate(replaced) }
        store(activated)
        forgetPasted(key)
    }

    /// When a key was first pasted here while the store couldn't be reached, kept by this Mac's code for it (never the
    /// key itself) until the key is activated, so deactivating and pasting it again doesn't restart its month.
    private static let pastedKey = "keysPastedOffline"

    private func firstPasted(_ key: String, _ earlier: Date?) -> Date {
        var pasted = UserDefaults.standard.dictionary(forKey: Self.pastedKey) as? [String: Date] ?? [:]
        let code = macCode(key)
        let first = [pasted[code], earlier].compactMap { $0 }.filter { $0 <= .now }.min() ?? .now
        pasted[code] = first
        UserDefaults.standard.set(pasted, forKey: Self.pastedKey)
        return first
    }

    private func forgetPasted(_ key: String) {
        guard var pasted = UserDefaults.standard.dictionary(forKey: Self.pastedKey) as? [String: Date] else { return }
        pasted[macCode(key)] = nil
        UserDefaults.standard.set(pasted, forKey: Self.pastedKey)
    }

    /// This Mac's activation of a key: one it already holds, found by this Mac's code, or else a new one. Any others
    /// found for this Mac, as when a reply was lost on its way back and the Mac activated again, are given back.
    private func activation(for key: String) async throws -> LicenseRecord {
        let mac = macCode(key)
        guard let mine = try? await shop.activations(key: key, mac: mac) else {
            // The site couldn't say which are this Mac's: a new one, and the next check looks for strays. A key on all
            // its Macs may be on this one already, so that waits until the site can say.
            do {
                var record = try await polar.activate(key: key, label: macName, mac: mac)
                record.checkStrays = true
                return record
            } catch Polar.Failure.tooManyMacs {
                throw Polar.Failure.offline
            }
        }
        var kept: LicenseRecord?
        for id in mine where kept == nil {
            do {
                kept = try await polar.validate(LicenseRecord(key: key, activationID: id, validatedAt: .now))
            } catch where Polar.Failure.outOfReach(error) {
                // Not gone, just not checkable now: a new activation could take a second place, or none at all on a
                // key with every place taken.
                throw error
            } catch {
                // Gone, or the key itself refused, which activating below finds out.
            }
        }
        guard var kept else { return try await polar.activate(key: key, label: macName, mac: mac) }
        if !(await giveBack(mine, besides: kept)) { kept.checkStrays = true }
        return kept
    }

    /// Deactivates the activations in `ids` other than the record's own: whether none is left behind.
    private func giveBack(_ ids: [String], besides record: LicenseRecord) async -> Bool {
        var done = true
        for id in ids where id != record.activationID {
            do {
                try await polar.deactivate(LicenseRecord(key: record.key, activationID: id, validatedAt: .now))
            } catch Polar.Failure.unknownKey, Polar.Failure.noLongerActive {
                // Already gone.
            } catch {
                done = false
            }
        }
        return done
    }

    /// Gives back this Mac's other activations of the record's key, if the site can say which they are.
    private func giveBackStrays(of record: LicenseRecord) async -> Bool {
        guard let mine = try? await shop.activations(key: record.key, mac: macCode(record.key)) else { return false }
        return await giveBack(mine, besides: record)
    }

    // MARK: - Buying

    /// Starts a checkout the app can watch, opens it in the browser, and unlocks once it is paid. If the site
    /// can't be reached, the plain checkout link still works: its thank-you page hands the purchase back.
    func buy() {
        if waitingForPurchase, let url = pending?.url {
            NSWorkspace.shared.open(url)
            return
        }
        message = nil
        busy = true
        Task {
            defer { busy = false }
            do {
                let checkout = try await shop.startCheckout()
                NSWorkspace.shared.open(checkout.url)
                startWatching(checkout.id, since: .now, url: checkout.url)
            } catch {
                NSWorkspace.shared.open(Store.checkoutURL)
            }
        }
    }

    func cancelPurchase() {
        stopWatching()
    }

    /// Picks up a purchase that was still being watched when Outbound last quit.
    func resumePurchase() {
        guard !unlocks,
              let saved = UserDefaults.standard.dictionary(forKey: Self.pendingKey),
              let id = (saved["checkout"] as? String).flatMap(UUID.init(uuidString:)),
              let started = saved["started"] as? Date,
              Date.now.timeIntervalSince(started) < PurchaseWatch.giveUpAfter else {
            UserDefaults.standard.removeObject(forKey: Self.pendingKey)
            return
        }
        startWatching(id, since: started, url: (saved["url"] as? String).flatMap(URL.init(string:)))
    }

    /// Asks straight away rather than at the next tick, as when the buyer comes back from the browser.
    func checkPurchaseNow() {
        guard let pending, waitingForPurchase else { return }
        startWatching(pending.checkout, since: pending.started, url: pending.url)
    }

    private func startWatching(_ checkout: UUID, since started: Date, url: URL?) {
        watch?.cancel()
        pending = (checkout, started, url)
        waitingForPurchase = true
        UserDefaults.standard.set(["checkout": checkout.uuidString, "started": started, "url": url?.absoluteString ?? ""],
                                  forKey: Self.pendingKey)
        watch = Task { [weak self] in
            while !Task.isCancelled, let delay = PurchaseWatch.delay(after: Date.now.timeIntervalSince(started)) {
                guard let self else { return }
                switch await self.claim(checkout) {
                case .activated, .alreadyActive, .failed, .declined:
                    self.stopWatching()
                    return
                case .waiting:
                    try? await Task.sleep(for: .seconds(delay))
                }
            }
            if !Task.isCancelled { self?.stopWatching() }
        }
    }

    private func stopWatching() {
        watch?.cancel()
        watch = nil
        pending = nil
        waitingForPurchase = false
        UserDefaults.standard.removeObject(forKey: Self.pendingKey)
    }

    // MARK: - Claiming a purchase

    enum Claim: Equatable {
        case activated
        case alreadyActive
        case waiting
        /// The buyer chose to keep the license already on this Mac.
        case declined
        case failed
    }

    /// Fetches the key for a paid checkout and activates it. A different license already working on this Mac is
    /// only replaced if `replace` agrees, given the email the new one was bought with.
    func claim(_ checkout: UUID, replace: (String?) async -> Bool = { _ in true }) async -> Claim {
        let answer: Shop.Answer
        do {
            answer = try await shop.license(for: checkout)
        } catch {
            return .waiting
        }
        switch answer {
        case .waiting:
            return .waiting
        case .closed:
            message = String(localized: "That purchase didn't finish, or was refunded.")
            return .failed
        case .ready(let key, let email):
            if let record, record.key == key, unlocks {
                if pending?.checkout == checkout { stopWatching() }
                return .alreadyActive
            }
            if Self.isGated, status.unlocksWallpaper, record != nil, !(await replace(email)) { return .declined }
            guard !busy else { return .waiting }
            busy = true
            message = nil
            defer { busy = false }
            await checkFinished()
            do {
                try await activateKey(key)
            } catch Polar.Failure.offline, Polar.Failure.busy, Polar.Failure.server {
                // Paid and the key is ready; only the store was out of reach. Keep trying.
                return .waiting
            } catch {
                fail(error)
                return .failed
            }
            if pending?.checkout == checkout { stopWatching() }
            return .activated
        }
    }

    // MARK: - Checking in

    /// Checks the key at launch, then when the hourly timer finds a check due, and whenever the network comes back.
    /// Opened at login, Outbound's first try comes before the network is up, so a try that found the Mac offline is
    /// made again as soon as it is back online.
    func startCheckingIn() {
        Task { await refresh() }
        checkTimer = Timer.scheduledTimer(withTimeInterval: 3600, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.refresh() }
        }
        let network = NWPathMonitor()
        network.pathUpdateHandler = { [weak self] path in
            guard path.status == .satisfied else { return }
            Task { @MainActor in await self?.refresh(networkBack: true) }
        }
        network.start(queue: .main)
        self.network = network
    }

    /// Gives a key locked only for want of a check the time to get one, as at login while the network comes up,
    /// before Outbound asks for it again.
    func checkBeforeAsking() async {
        let clock = ContinuousClock()
        let deadline = clock.now + launchPatience
        while awaitsCheck, clock.now < deadline {
            try? await Task.sleep(for: .milliseconds(50))
        }
    }

    /// Whether the store needs asking about the record now: a confirmed key once a day, one the store refused a day
    /// after it did, and a key pasted offline whenever the store can be reached to activate it.
    private func isDue(_ record: LicenseRecord) -> Bool {
        if let refused = record.revokedAt { return Date.now.timeIntervalSince(refused) >= LicenseStatus.recheckAfter }
        if let expiry = record.expiresAt, expiry < .now {
            return Date.now.timeIntervalSince(record.validatedAt) >= LicenseStatus.recheckAfter
        }
        return !record.isActivated || status != .valid
    }

    /// Asks the store about the key when that is due. A try that couldn't reach the store waits an hour before the
    /// next, or only until the network comes back if the Mac was offline.
    func refresh(networkBack: Bool = false) async {
        // Time passes while the app runs, so the status ages too.
        update(LicenseStatus(record))
        guard let record, !busy, !checking, isDue(record) else { return }
        if let lastTry, Date.now.timeIntervalSince(lastTry) < retryAfter, !(networkBack && triedOffline) { return }
        checking = true
        lastTry = .now
        defer { checking = false }
        if record.isActivated {
            await confirm(record)
        } else {
            await finishActivating(record)
        }
    }

    private func confirm(_ record: LicenseRecord) async {
        do {
            var confirmed = try await polar.validate(record)
            triedOffline = false
            if record.checkStrays == true, await giveBackStrays(of: confirmed) { confirmed.checkStrays = nil }
            // Something else, an activation or a deactivation, may have changed the license while this was out.
            guard self.record == record else { return }
            store(confirmed)
        } catch Polar.Failure.noLongerActive, Polar.Failure.unknownKey {
            triedOffline = false
            guard self.record == record else { return }
            // Kept rather than deleted, so a mistaken answer is undone by the next good check.
            var revoked = record
            revoked.revokedAt = .now
            store(revoked, keepMessage: true)
            message = String(localized: "Your license is no longer active.")
        } catch {
            // A confirmed key keeps working offline, so there is nothing to say.
            triedOffline = Polar.Failure.offline(error)
        }
    }

    /// Activates a key pasted while the store was out of reach. A key the store refuses locks Outbound again, saying
    /// why, and is tried again a day later, as after freeing a Mac in the customer portal.
    private func finishActivating(_ record: LicenseRecord) async {
        do {
            let activated = try await activation(for: record.key)
            triedOffline = false
            guard self.record == record else {
                // Another key was pasted meanwhile: this one's new place goes back. The same key pasted again finds and
                // keeps it.
                if self.record?.key != record.key { try? await polar.deactivate(activated) }
                return
            }
            store(activated)
            forgetPasted(record.key)
        } catch where Polar.Failure.outOfReach(error) {
            triedOffline = Polar.Failure.offline(error)
            if status == .lapsed, record.revokedAt == nil {
                message = String(localized: "Connect to the internet so Outbound can check your license.")
            }
        } catch {
            triedOffline = false
            guard self.record == record else { return }
            var refused = record
            refused.revokedAt = .now
            store(refused, keepMessage: true)
            fail(error)
        }
    }

    func deactivate() async {
        guard let record else { return }
        busy = true
        defer { busy = false }
        guard record.isActivated else {
            // Pasted offline and never activated: nothing to free, unless an activation went through on the way and
            // the site can find it.
            _ = await giveBackStrays(of: record)
            forget()
            return
        }
        if record.checkStrays == true { _ = await giveBackStrays(of: record) }
        do {
            try await polar.deactivate(record)
            forget()
        } catch Polar.Failure.noLongerActive, Polar.Failure.unknownKey {
            // The store says it holds nothing of this key to free any more. Were that answer mistaken, the store would
            // go on counting this Mac with nothing kept here to free it, so the key goes only once a check agrees.
            do {
                let confirmed = try await polar.validate(record)
                guard self.record == record else { return }
                store(confirmed)
                fail(Polar.Failure.server(404))
            } catch Polar.Failure.noLongerActive, Polar.Failure.unknownKey {
                guard self.record == record else { return }
                forget()
            } catch {
                fail(error)
            }
        } catch {
            fail(error)
        }
    }

    private func store(_ record: LicenseRecord, keepMessage: Bool = false) {
        self.record = record
        let saved = vault.save(record)
        if !keepMessage {
            message = saved ? nil
                : String(localized: "Couldn't save your license. You may be asked for it again.")
        }
        update(LicenseStatus(record))
    }

    private func forget() {
        record = nil
        vault.delete()
        update(.unlicensed)
    }

    private func update(_ newStatus: LicenseStatus) {
        let was = unlocks
        status = newStatus
        if unlocks != was { onChange(unlocks) }
    }
}
#endif
