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
    private let vault: Vault

    /// After a check that couldn't reach the store, how long until the next, by how many have failed in a row.
    var retryDelays: [Duration] = [.seconds(5), .seconds(15), .seconds(60), .seconds(300), .seconds(1800)]
    /// How long a key that only went too long without a check waits for one at launch before Outbound asks for it.
    var launchPatience: Duration = .seconds(30)
    private var failedChecks = 0
    private var retry: Task<Void, Never>?
    private var checking = false
    private var checkTimer: Timer?
    private var network: NWPathMonitor?

    init(polar: Polar = Polar(), vault: Vault = .keychain) {
        self.polar = polar
        self.vault = vault
        let saved = vault.load()
        record = saved
        status = LicenseStatus(saved)
    }

    /// Kept, never refused by the store, and locked only because it went too long without a check.
    var awaitsCheck: Bool {
        !unlocks && record != nil && record?.revokedAt == nil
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
        do {
            try await activateKey(key)
        } catch {
            fail(error)
        }
    }

    private func activateKey(_ key: String) async throws {
        let previous = record
        // The same key pasted again, say after a long time offline: confirm this Mac's activation rather than
        // taking another of the key's activations.
        if let previous, previous.key == key, let confirmed = try? await polar.validate(previous) {
            store(confirmed)
            return
        }
        // A different key replaces the old one, so give its activation back first.
        if let previous, previous.key != key { try? await polar.deactivate(previous) }
        store(try await polar.activate(key: key, label: macName))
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
                let checkout = try await Shop().startCheckout()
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
            answer = try await Shop().license(for: checkout)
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

    /// Checks the key at launch, every hour while running, whenever the network comes back, and soon again after a
    /// check that couldn't reach the store. Opened at login, Outbound's first check comes before the network is up;
    /// with the next one six hours away, a Mac shut down every evening never confirmed its key, and after thirty days
    /// asked for it again while saying it couldn't connect.
    func startCheckingIn() {
        Task { await refresh() }
        checkTimer = Timer.scheduledTimer(withTimeInterval: 3600, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.refresh() }
        }
        let network = NWPathMonitor()
        network.pathUpdateHandler = { [weak self] path in
            guard path.status == .satisfied else { return }
            Task { @MainActor in await self?.refresh() }
        }
        network.start(queue: .main)
        self.network = network
    }

    /// Gives a key that only went too long without a check the time to get one, as at login while the network comes
    /// up, before Outbound asks for it again.
    func checkBeforeAsking() async {
        let clock = ContinuousClock()
        let deadline = clock.now + launchPatience
        while awaitsCheck, clock.now < deadline {
            try? await Task.sleep(for: .milliseconds(250))
        }
    }

    /// Confirms the key with the store once a day. Offline is forgiven until the grace period runs out.
    func refresh() async {
        // Time passes while the app runs, so the status ages too.
        update(LicenseStatus(record))
        guard let record, !busy, !checking,
              status != .valid || Date.now.timeIntervalSince(record.validatedAt) > 24 * 3600
        else { return }
        checking = true
        defer { checking = false }
        do {
            let confirmed = try await polar.validate(record)
            failedChecks = 0
            retry?.cancel()
            // Something else, an activation or a deactivation, may have changed the license while this was out.
            guard self.record == record else { return }
            store(confirmed)
        } catch Polar.Failure.noLongerActive, Polar.Failure.unknownKey {
            failedChecks = 0
            retry?.cancel()
            guard self.record == record else { return }
            // Kept rather than deleted, so a mistaken answer is undone by the next good check.
            var revoked = record
            revoked.revokedAt = .now
            store(revoked, keepMessage: true)
            message = String(localized: "Your license is no longer active.")
        } catch {
            if status == .lapsed { message = String(localized: "Connect to the internet so Outbound can check your license.") }
            retryLater()
        }
    }

    private func retryLater() {
        guard !retryDelays.isEmpty else { return }
        let delay = retryDelays[min(failedChecks, retryDelays.count - 1)]
        failedChecks += 1
        retry?.cancel()
        retry = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            await self?.refresh()
        }
    }

    func deactivate() async {
        guard let record else { return }
        busy = true
        defer { busy = false }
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
