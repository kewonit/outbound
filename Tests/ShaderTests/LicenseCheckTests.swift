import Foundation
import OutboundCore
import Testing
@testable import Outbound

/// How long a key works and when it is checked: a confirmed key keeps working offline and is checked about once a day.
@Suite
struct LicenseStatusTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let day: TimeInterval = 24 * 3600

    private func confirmed(daysAgo: Double) -> LicenseRecord {
        LicenseRecord(key: "K", activationID: "A", validatedAt: now.addingTimeInterval(-daysAgo * day))
    }

    private func pasted(daysAgo: Double) -> LicenseRecord {
        LicenseRecord(key: "K", activationID: "", validatedAt: now.addingTimeInterval(-daysAgo * day))
    }

    @Test func aConfirmedKeyIsCheckedAfterADayAndNeverLapsesOffline() {
        #expect(LicenseStatus(confirmed(daysAgo: 0.5), now: now) == .valid)
        for days in [1.5, 31, 400] {
            let status = LicenseStatus(confirmed(daysAgo: days), now: now)
            #expect(status == .needsCheck)
            #expect(status.unlocksWallpaper)
        }
        // A clock set back can't lock out a key the store confirmed; it only brings the next check forward.
        #expect(LicenseStatus(confirmed(daysAgo: -5), now: now) == .needsCheck)
    }

    @Test func aKeyPastedOfflineWorksForAMonthUntilActivated() {
        #expect(LicenseStatus(pasted(daysAgo: 0), now: now) == .needsCheck)
        #expect(LicenseStatus(pasted(daysAgo: 29), now: now).unlocksWallpaper)
        #expect(LicenseStatus(pasted(daysAgo: 31), now: now) == .lapsed)
        #expect(LicenseStatus(pasted(daysAgo: -5), now: now) == .lapsed)
    }

    @Test func refusedOrExpiredKeysLapse() {
        var revoked = confirmed(daysAgo: 0)
        revoked.revokedAt = now
        #expect(LicenseStatus(revoked, now: now) == .lapsed)
        var refused = pasted(daysAgo: 0)
        refused.revokedAt = now
        #expect(LicenseStatus(refused, now: now) == .lapsed)
        var expired = confirmed(daysAgo: 0)
        expired.expiresAt = now.addingTimeInterval(-60)
        #expect(LicenseStatus(expired, now: now) == .lapsed)
        #expect(LicenseStatus(nil, now: now) == .unlicensed)
    }

    @Test func recordsSavedByEarlierVersionsStillRead() throws {
        let old = #"{"key":"K","activationID":"A","validatedAt":0}"#
        let decoded = try JSONDecoder().decode(LicenseRecord.self, from: Data(old.utf8))
        #expect(decoded.isActivated)
        #expect(decoded.revokedAt == nil && decoded.checkStrays == nil)
        var record = confirmed(daysAgo: 0)
        record.checkStrays = true
        let again = try JSONDecoder().decode(LicenseRecord.self, from: JSONEncoder().encode(record))
        #expect(again == record)
    }

    @Test func onlyKeysOfTheRightShapeUnlockOffline() {
        #expect(LicenseStatus.looksLikeKey("OUTBOUND-3F2A1B4C-1D2E-4F50-9A8B-7C6D5E4F3A2B"))
        #expect(LicenseStatus.looksLikeKey("3F2A1B4C-1D2E-4F50-9A8B-7C6D5E4F3A2B"))
        for text in ["ABCD-1234", "OUTBOUND-3F2A1B4C", "OUTBOUND-3F2A1B4C-1D2E-4F50-9A8B-7C6D5E4F3A2BX", ""] {
            #expect(!LicenseStatus.looksLikeKey(text), "\(text)")
        }
    }

    @Test func eachMacHasItsOwnCodeForEachKey() {
        let one = MacCode.code(for: "OUTBOUND-A")
        #expect(one == MacCode.code(for: "OUTBOUND-A"))
        #expect(one != MacCode.code(for: "OUTBOUND-B"))
        #expect(one.wholeMatch(of: /[0-9a-f]{64}/) != nil)
    }
}

/// The license controller against a small stand-in for Polar and the site. At login the network is often not up yet,
/// a reply can be lost on its way back after Polar has made the activation, and the site can be down: through all of it
/// a buyer keeps flying, and once the Mac is back online the key ends up activated once, on this Mac.
@Suite(.serialized)
@MainActor
struct LicenseCheckTests {
    /// Polar's public license key endpoints and the site's API, as one shop.
    final class Fake: URLProtocol {
        struct Key {
            var limit: Int
            var revoked = false
            var activations: [(id: String, mac: String?)] = []
            var expires: String?
        }

        nonisolated(unsafe) static var keys: [String: Key] = [:]
        /// Whether this Mac has a network at all.
        nonisolated(unsafe) static var online = true
        nonisolated(unsafe) static var siteUp = true
        /// A status Polar answers everything with, as when it is down.
        nonisolated(unsafe) static var polarDown: Int?
        /// Polar makes the activation, but the reply never arrives.
        nonisolated(unsafe) static var loseActivateReply = false
        nonisolated(unsafe) static var asked: [String] = []
        /// What the site's /api/license hands over for a paid checkout.
        nonisolated(unsafe) static var paidKey: String?
        /// A status Polar answers checks of a key's activations with, as when only that endpoint fails.
        nonisolated(unsafe) static var validateDown: Int?
        /// How long every answer takes.
        nonisolated(unsafe) static var delay: TimeInterval = 0

        static func reset() {
            keys = [:]
            online = true
            siteUp = true
            polarDown = nil
            loseActivateReply = false
            asked = []
            paidKey = nil
            validateDown = nil
            delay = 0
        }

        static var session: URLSession {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [Fake.self]
            return URLSession(configuration: configuration)
        }

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func stopLoading() {}

        override func startLoading() {
            guard Self.delay > 0 else { return respond() }
            DispatchQueue.global().asyncAfter(deadline: .now() + Self.delay) { self.respond() }
        }

        private func respond() {
            let path = request.url?.path ?? ""
            Self.asked.append(path)
            guard Self.online else { return fail(.notConnectedToInternet) }
            let body = (try? JSONSerialization.jsonObject(with: Self.body(of: request)) as? [String: Any]) ?? [:]
            let key = body["key"] as? String ?? ""
            if request.url?.host == "outbound.edbn.me" {
                guard Self.siteUp else { return fail(.cannotConnectToHost) }
                if path == "/api/activations" {
                    guard let held = Self.keys[key] else { return answer(404, #"{"error":"Unknown key."}"#) }
                    let mine = held.activations.filter { $0.mac == body["mac"] as? String }.map(\.id)
                    return answer(200, json(["activations": mine]))
                }
                if path == "/api/license", let paid = Self.paidKey {
                    return answer(200, json(["status": "ready", "key": paid, "email": "k•••@example.com"]))
                }
                return answer(404, "{}")
            }
            if let down = Self.polarDown { return answer(down, #"{"detail":"Down"}"#) }
            guard var held = Self.keys[key] else { return answer(404, #"{"error":"ResourceNotFound","detail":"Not found"}"#) }
            let activation = body["activation_id"] as? String
            switch path.split(separator: "/").last {
            case "validate":
                if activation != nil, let down = Self.validateDown { return answer(down, #"{"detail":"Down"}"#) }
                if held.revoked { return answer(404, #"{"detail":"License key is no longer active."}"#) }
                if let activation, !held.activations.contains(where: { $0.id == activation }) {
                    return answer(404, #"{"detail":"License key activation not found."}"#)
                }
                answer(200, json(["status": "granted", "expires_at": held.expires ?? NSNull()] as [String: Any]))
            case "activate":
                if held.revoked { return answer(403, #"{"detail":"License key is no longer active."}"#) }
                if held.activations.count >= held.limit {
                    return answer(403, #"{"detail":"License key activation limit already reached"}"#)
                }
                let id = UUID().uuidString.lowercased()
                held.activations.append((id, (body["meta"] as? [String: String])?["mac"]))
                Self.keys[key] = held
                if Self.loseActivateReply { return fail(.networkConnectionLost) }
                answer(200, json(["id": id, "license_key": ["expires_at": NSNull()]]))
            case "deactivate":
                guard let index = held.activations.firstIndex(where: { $0.id == activation }) else {
                    return answer(404, #"{"detail":"Not found"}"#)
                }
                held.activations.remove(at: index)
                Self.keys[key] = held
                answer(204, "")
            default:
                answer(404, "{}")
            }
        }

        private func fail(_ code: URLError.Code) {
            client?.urlProtocol(self, didFailWithError: URLError(code))
        }

        private func answer(_ status: Int, _ body: String) {
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil,
                                           headerFields: ["Content-Type": "application/json"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(body.utf8))
            client?.urlProtocolDidFinishLoading(self)
        }

        private func json(_ object: Any) -> String {
            String(decoding: try! JSONSerialization.data(withJSONObject: object), as: UTF8.self)
        }

        private static func body(of request: URLRequest) -> Data {
            var body = request.httpBody ?? Data()
            if let stream = request.httpBodyStream {
                stream.open()
                var buffer = [UInt8](repeating: 0, count: 4096)
                while stream.hasBytesAvailable {
                    let count = stream.read(&buffer, maxLength: buffer.count)
                    if count <= 0 { break }
                    body.append(buffer, count: count)
                }
                stream.close()
            }
            return body
        }
    }

    final class Kept: @unchecked Sendable {
        var record: LicenseRecord?
        init(_ record: LicenseRecord?) { self.record = record }
    }

    private let key = "OUTBOUND-3F2A1B4C-1D2E-4F50-9A8B-7C6D5E4F3A2B"
    private let other = "OUTBOUND-0B1C2D3E-4F50-4A6B-8C7D-9E0F1A2B3C4D"
    private let day: TimeInterval = 24 * 3600
    /// This Mac's code for any key, as the stand-in for MacCode.
    nonisolated private static func mac(_ key: String) -> String { "this-mac|\(key)" }

    private func controller(_ kept: Kept, retryAfter: TimeInterval = 3600,
                            patience: Duration = .seconds(5)) -> LicenseController {
        var polar = Polar()
        polar.session = Fake.session
        var shop = Shop()
        shop.session = Fake.session
        let vault = LicenseController.Vault(load: { kept.record }, save: { kept.record = $0; return true },
                                            delete: { kept.record = nil })
        let license = LicenseController(polar: polar, shop: shop, vault: vault, macCode: Self.mac)
        license.retryAfter = retryAfter
        license.launchPatience = patience
        return license
    }

    /// A key this Mac activated, as Polar holds it, last confirmed `daysAgo`.
    private func activated(_ key: String, daysAgo: Double, limit: Int = 1) -> LicenseRecord {
        let id = UUID().uuidString.lowercased()
        Fake.keys[key, default: .init(limit: limit)].activations.append((id, Self.mac(key)))
        return LicenseRecord(key: key, activationID: id, validatedAt: .now.addingTimeInterval(-daysAgo * day))
    }

    private func activations(of key: String) -> [String?] { Fake.keys[key]?.activations.map(\.mac) ?? [] }
    private var polarCalls: Int { Fake.asked.filter { $0.hasPrefix("/v1/") }.count }

    private func gated<T>(_ body: () async throws -> T) async rethrows -> T {
        Fake.reset()
        UserDefaults.standard.removeObject(forKey: "keysPastedOffline")
        let before = ProcessInfo.processInfo.environment["OUTBOUND_GATED"]
        setenv("OUTBOUND_GATED", "1", 1)
        defer {
            if let before { setenv("OUTBOUND_GATED", before, 1) } else { unsetenv("OUTBOUND_GATED") }
            UserDefaults.standard.removeObject(forKey: "keysPastedOffline")
        }
        return try await body()
    }

    // MARK: Confirmed keys

    @Test func aConfirmedKeyKeepsWorkingOfflineWithNothingToSay() async {
        await gated {
            let kept = Kept(activated(key, daysAgo: 400))
            let license = controller(kept)
            Fake.online = false
            #expect(license.unlocks)
            await license.refresh()
            #expect(license.unlocks)
            #expect(license.message == nil)
            #expect(kept.record?.revokedAt == nil)
        }
    }

    @Test func aConfirmedKeyIsCheckedOnceADay() async {
        await gated {
            let kept = Kept(activated(key, daysAgo: 2))
            let license = controller(kept, retryAfter: 0)
            await license.refresh()
            #expect(polarCalls == 1)
            #expect(Date.now.timeIntervalSince(kept.record?.validatedAt ?? .distantPast) < 60)
            // The hourly timer, the network coming and going, a relaunch: none asks again the same day.
            await license.refresh()
            await license.refresh(networkBack: true)
            await controller(kept, retryAfter: 0).refresh()
            #expect(polarCalls == 1)
            // A key checked yesterday isn't checked at launch either.
            Fake.asked = []
            let yesterday = Kept(activated(other, daysAgo: 0.9))
            await controller(yesterday).refresh()
            #expect(polarCalls == 0)
        }
    }

    @Test func aCheckThatFoundTheMacOfflineIsTriedAgainWhenTheNetworkComesBackAndNotBefore() async {
        await gated {
            let kept = Kept(activated(key, daysAgo: 2))
            let license = controller(kept)
            // At login, before the network is up.
            Fake.online = false
            await license.refresh()
            #expect(Fake.asked.count == 1)
            // The hourly timer within the hour: no try.
            await license.refresh()
            #expect(Fake.asked.count == 1)
            Fake.online = true
            await license.refresh(networkBack: true)
            #expect(Fake.asked.count == 2)
            #expect(Date.now.timeIntervalSince(kept.record?.validatedAt ?? .distantPast) < 60)
        }
    }

    @Test func aStoreThatIsDownIsNotAskedAgainForAnHour() async {
        await gated {
            let kept = Kept(activated(key, daysAgo: 2))
            let license = controller(kept)
            Fake.polarDown = 503
            await license.refresh()
            await license.refresh()
            // The network was never down, so it coming back (a new Wi-Fi network, say) doesn't count.
            await license.refresh(networkBack: true)
            #expect(polarCalls == 1)
            #expect(license.unlocks)
            #expect(license.message == nil)
        }
    }

    @Test func aRefundedKeyLocksAndIsAskedAboutAgainADayLater() async {
        await gated {
            let kept = Kept(activated(key, daysAgo: 2))
            Fake.keys[key]?.revoked = true
            let license = controller(kept, retryAfter: 0)
            await license.refresh()
            #expect(!license.unlocks)
            #expect(!license.awaitsCheck)
            #expect(license.message == String(localized: "Your license is no longer active."))
            await license.refresh()
            #expect(polarCalls == 1)
            // Pasting it again offline doesn't bring it back.
            Fake.online = false
            await license.activate(key)
            #expect(!license.unlocks)
            // A mistaken refusal is undone by the next day's check.
            Fake.online = true
            Fake.keys[key]?.revoked = false
            kept.record?.revokedAt = .now.addingTimeInterval(-2 * day)
            let tomorrow = controller(kept)
            await tomorrow.refresh()
            #expect(tomorrow.unlocks)
        }
    }

    @Test func pastingTheSameKeyAgainOfflineKeepsItsActivation() async {
        await gated {
            let record = activated(key, daysAgo: 3)
            let kept = Kept(record)
            let license = controller(kept)
            Fake.online = false
            await license.activate(key)
            #expect(license.unlocks)
            #expect(license.message == nil)
            #expect(kept.record?.activationID == record.activationID)
        }
    }

    @Test func aMacFreedInThePortalActivatesAgainWhenTheKeyIsPasted() async {
        await gated {
            let kept = Kept(activated(key, daysAgo: 3))
            Fake.keys[key]?.activations = []
            let license = controller(kept)
            await license.activate(key)
            #expect(license.unlocks)
            #expect(activations(of: key) == [Self.mac(key)])
            #expect(kept.record?.activationID == Fake.keys[key]?.activations.first?.id)
        }
    }

    // MARK: Keys pasted offline

    @Test func aKeyPastedOfflineUnlocksAtOnceAndIsActivatedWhenBackOnline() async {
        await gated {
            Fake.keys[key] = .init(limit: 1)
            let kept = Kept(nil)
            let license = controller(kept)
            Fake.online = false
            await license.activate(key)
            #expect(license.unlocks)
            #expect(license.message == nil)
            #expect(kept.record?.isActivated == false)
            #expect(activations(of: key).isEmpty)
            Fake.online = true
            await license.refresh(networkBack: true)
            #expect(license.unlocks)
            #expect(kept.record?.isActivated == true)
            #expect(activations(of: key) == [Self.mac(key)])
            #expect(kept.record?.checkStrays == nil)
        }
    }

    @Test func somethingThatIsNotAKeyNeverUnlocksOffline() async {
        await gated {
            let kept = Kept(nil)
            let license = controller(kept)
            Fake.online = false
            await license.activate("hello there")
            #expect(!license.unlocks)
            #expect(kept.record == nil)
            #expect(license.message == Polar.Failure.offline.errorDescription)
        }
    }

    @Test func aKeyTheStoreDoesNotKnowLocksAgainOnceOnline() async {
        await gated {
            let kept = Kept(nil)
            let license = controller(kept)
            Fake.online = false
            await license.activate(key)
            #expect(license.unlocks)
            Fake.online = true
            await license.refresh(networkBack: true)
            #expect(!license.unlocks)
            #expect(license.message == Polar.Failure.unknownKey.errorDescription)
            // Pasted again offline: still locked, as the store has said no.
            Fake.online = false
            await license.activate(key)
            #expect(!license.unlocks)
        }
    }

    @Test func aKeyOnAllItsMacsLocksOnceOnlineAndUnlocksWhenOneIsFreed() async {
        await gated {
            Fake.keys[key] = .init(limit: 1, activations: [("someone-else", "another-mac")])
            let kept = Kept(nil)
            let license = controller(kept)
            Fake.online = false
            await license.activate(key)
            #expect(license.unlocks)
            Fake.online = true
            await license.refresh(networkBack: true)
            #expect(!license.unlocks)
            #expect(license.offersPortal)
            #expect(activations(of: key) == ["another-mac"])
            // Freed in the customer portal; the next day's try activates it.
            Fake.keys[key]?.activations = []
            kept.record?.revokedAt = .now.addingTimeInterval(-2 * day)
            let tomorrow = controller(kept)
            #expect(!tomorrow.unlocks)
            await tomorrow.refresh()
            #expect(tomorrow.unlocks)
            #expect(activations(of: key) == [Self.mac(key)])
        }
    }

    @Test func pastingAgainOfflineDoesNotRestartTheMonth() async {
        await gated {
            let kept = Kept(LicenseRecord(key: key, activationID: "", validatedAt: .now.addingTimeInterval(-20 * day)))
            let license = controller(kept)
            Fake.online = false
            await license.activate(key)
            let pasted = kept.record?.validatedAt ?? .now
            #expect(Date.now.timeIntervalSince(pasted) > 19 * day)
        }
    }

    @Test func aKeyPastedOfflineAMonthAgoWaitsForTheNetworkAtLaunchBeforeAskingAgain() async {
        await gated {
            Fake.keys[key] = .init(limit: 1)
            let kept = Kept(LicenseRecord(key: key, activationID: "", validatedAt: .now.addingTimeInterval(-40 * day)))
            let license = controller(kept)
            #expect(!license.unlocks)
            #expect(license.awaitsCheck)
            Fake.online = false
            await license.refresh()
            #expect(license.message == String(localized: "Connect to the internet so Outbound can check your license."))
            Fake.online = true
            async let waited: Void = license.checkBeforeAsking()
            await license.refresh(networkBack: true)
            await waited
            #expect(license.unlocks)
            #expect(license.message == nil)
        }
    }

    @Test func aKeyRefusedYesterdayIsCheckedBeforeTheWindowOpens() async {
        await gated {
            var refused = activated(key, daysAgo: 3)
            refused.revokedAt = .now.addingTimeInterval(-2 * day)
            // Polar was wrong, or the refund was undone: the painting comes back and no window opens.
            let kept = Kept(refused)
            let license = controller(kept)
            #expect(!license.unlocks)
            #expect(license.awaitsCheck)
            await license.refresh()
            #expect(license.unlocks)
            #expect(!license.awaitsCheck)
            #expect(kept.record?.revokedAt == nil)
            // Still refused: the window opens once, already saying why.
            let still = Kept(refused)
            Fake.keys[key]?.revoked = true
            let locked = controller(still)
            #expect(locked.awaitsCheck)
            await locked.refresh()
            #expect(!locked.awaitsCheck)
            #expect(locked.message == String(localized: "Your license is no longer active."))
        }
    }

    @Test func aKeyRefusedWithinADayOpensTheWindowAtOnce() async {
        await gated {
            var refused = activated(key, daysAgo: 3)
            refused.revokedAt = .now.addingTimeInterval(-3600)
            let license = controller(Kept(refused))
            #expect(!license.awaitsCheck)
            let started = ContinuousClock.now
            await license.checkBeforeAsking()
            #expect(ContinuousClock.now - started < .milliseconds(100))
            #expect(polarCalls == 0)
        }
    }

    @Test func anExpiredKeyOpensTheWindowAsSoonAsItHasBeenChecked() async {
        await gated {
            var record = activated(key, daysAgo: 2)
            record.expiresAt = .now.addingTimeInterval(-3 * day)
            Fake.keys[key]?.expires = ISO8601DateFormatter().string(from: record.expiresAt!)
            let license = controller(Kept(record), patience: .seconds(20))
            #expect(license.awaitsCheck)
            await license.refresh()
            let started = ContinuousClock.now
            await license.checkBeforeAsking()
            #expect(ContinuousClock.now - started < .milliseconds(100))
            #expect(!license.unlocks)
        }
    }

    @Test func withNoNetworkAtAllTheKeyIsAskedForAfterAWhile() async {
        await gated {
            let kept = Kept(LicenseRecord(key: key, activationID: "", validatedAt: .now.addingTimeInterval(-40 * day)))
            let license = controller(kept, patience: .milliseconds(300))
            Fake.online = false
            await license.refresh()
            let started = ContinuousClock.now
            await license.checkBeforeAsking()
            let waited = ContinuousClock.now - started
            #expect(waited >= .milliseconds(250) && waited < .seconds(10))
            #expect(license.awaitsCheck)
            #expect(kept.record?.revokedAt == nil)
        }
    }

    // MARK: More than one activation

    @Test func aLostReplyDoesNotCostASecondMac() async {
        await gated {
            // A 1-Mac key: Polar makes the activation but the reply never comes back.
            Fake.keys[key] = .init(limit: 1)
            let kept = Kept(nil)
            let license = controller(kept)
            Fake.loseActivateReply = true
            await license.activate(key)
            #expect(license.unlocks)
            #expect(kept.record?.isActivated == false)
            #expect(activations(of: key) == [Self.mac(key)])
            // Back online, the site finds the activation this Mac already made, and Outbound keeps it.
            Fake.loseActivateReply = false
            await license.refresh(networkBack: true)
            #expect(license.unlocks)
            #expect(activations(of: key) == [Self.mac(key)])
            #expect(kept.record?.activationID == Fake.keys[key]?.activations.first?.id)
        }
    }

    @Test func extraActivationsOfThisMacAreGivenBackButNotOtherMacs() async {
        await gated {
            Fake.keys[key] = .init(limit: 3, activations: [("a", Self.mac(key)), ("b", "another-mac"), ("c", Self.mac(key))])
            let kept = Kept(nil)
            let license = controller(kept)
            await license.activate(key)
            #expect(license.unlocks)
            #expect(Fake.keys[key]?.activations.map(\.id) == ["a", "b"])
            #expect(kept.record?.activationID == "a")
        }
    }

    @Test func withTheSiteDownStraysAreGivenBackAtTheNextCheck() async {
        await gated {
            // A 3-Mac key whose reply was lost, then activated again while the site couldn't say which were this Mac's.
            Fake.keys[key] = .init(limit: 3)
            let kept = Kept(nil)
            let license = controller(kept, retryAfter: 0)
            Fake.loseActivateReply = true
            await license.activate(key)
            Fake.loseActivateReply = false
            Fake.siteUp = false
            await license.refresh(networkBack: true)
            #expect(license.unlocks)
            #expect(activations(of: key).count == 2)
            #expect(kept.record?.checkStrays == true)
            // The next day, with the site back.
            Fake.siteUp = true
            kept.record?.validatedAt = .now.addingTimeInterval(-2 * day)
            let tomorrow = controller(kept)
            await tomorrow.refresh()
            #expect(activations(of: key).count == 1)
            #expect(kept.record?.activationID == Fake.keys[key]?.activations.first?.id)
            #expect(kept.record?.checkStrays == nil)
        }
    }

    @Test func aOneMacKeyIsNotCalledFullWhileTheSiteCannotSayTheMacIsThisOne() async {
        await gated {
            Fake.keys[key] = .init(limit: 1)
            let kept = Kept(nil)
            let license = controller(kept, retryAfter: 0)
            Fake.loseActivateReply = true
            await license.activate(key)
            Fake.loseActivateReply = false
            Fake.siteUp = false
            await license.refresh(networkBack: true)
            // Still flying, still waiting to be activated.
            #expect(license.unlocks)
            #expect(kept.record?.isActivated == false)
            Fake.siteUp = true
            await license.refresh()
            #expect(license.unlocks)
            #expect(kept.record?.isActivated == true)
            #expect(activations(of: key) == [Self.mac(key)])
        }
    }

    @Test func aFoundActivationThatCannotBeCheckedRightNowIsNotReplaced() async {
        await gated {
            Fake.keys[key] = .init(limit: 1)
            let kept = Kept(nil)
            let license = controller(kept, retryAfter: 0)
            Fake.loseActivateReply = true
            await license.activate(key)
            Fake.loseActivateReply = false
            // Polar answers everything but checks of an activation.
            Fake.validateDown = 503
            await license.refresh(networkBack: true)
            #expect(license.unlocks)
            #expect(license.message == nil)
            #expect(kept.record?.isActivated == false)
            #expect(activations(of: key).count == 1)
            Fake.validateDown = nil
            await license.refresh()
            #expect(kept.record?.isActivated == true)
            #expect(activations(of: key).count == 1)
        }
    }

    @Test func aPasteWaitsForACheckInFlightSoTheKeyIsActivatedOnce() async {
        await gated {
            Fake.keys[key] = .init(limit: 3)
            let kept = Kept(nil)
            let license = controller(kept)
            Fake.online = false
            await license.activate(key)
            Fake.online = true
            Fake.delay = 0.05
            let check = Task { await license.refresh(networkBack: true) }
            try? await Task.sleep(for: .milliseconds(20))
            await license.activate(key)
            await check.value
            #expect(license.unlocks)
            #expect(activations(of: key).count == 1)
            #expect(kept.record?.activationID == Fake.keys[key]?.activations.first?.id)
        }
    }

    // MARK: Other ways in and out

    @Test func aKeyThatIsStillWorkingIsNotGivenUpForOneThatCannotBeActivatedYet() async {
        await gated {
            let old = activated(key, daysAgo: 1)
            let kept = Kept(old)
            Fake.keys[other] = .init(limit: 1)
            Fake.paidKey = other
            let license = controller(kept)
            Fake.polarDown = 503
            // Bought a second key while this one works, with Polar down: keep the first and try again later.
            #expect(await license.claim(UUID()) == .waiting)
            #expect(kept.record == old)
            #expect(activations(of: key).count == 1)
            Fake.polarDown = nil
            #expect(await license.claim(UUID()) == .activated)
            #expect(kept.record?.key == other)
            #expect(activations(of: key).isEmpty)
            #expect(activations(of: other) == [Self.mac(other)])
        }
    }

    @Test func aMistypedKeyLeavesTheOldOneAlone() async {
        await gated {
            var old = activated(key, daysAgo: 3)
            old.revokedAt = .now.addingTimeInterval(-3600)
            let kept = Kept(old)
            let license = controller(kept)
            await license.activate(other)
            #expect(license.message == Polar.Failure.unknownKey.errorDescription)
            #expect(kept.record == old)
            #expect(activations(of: key).count == 1)
        }
    }

    @Test func deactivatingAndPastingAgainOfflineDoesNotRestartTheMonth() async {
        await gated {
            let kept = Kept(nil)
            let license = controller(kept)
            Fake.online = false
            await license.activate(key)
            let first = kept.record?.validatedAt
            await license.deactivate()
            #expect(kept.record == nil)
            try? await Task.sleep(for: .milliseconds(20))
            await license.activate(key)
            #expect(kept.record?.validatedAt == first)
        }
    }

    @Test func anExpiredKeyIsAskedAboutOnceADayNotEveryHour() async {
        await gated {
            var record = activated(key, daysAgo: 2)
            record.expiresAt = .now.addingTimeInterval(-3 * day)
            Fake.keys[key]?.expires = ISO8601DateFormatter().string(from: record.expiresAt!)
            let kept = Kept(record)
            let license = controller(kept, retryAfter: 0)
            await license.refresh()
            #expect(!license.unlocks)
            await license.refresh()
            await license.refresh()
            #expect(polarCalls == 1)
        }
    }

    @Test func deactivatingAKeyPastedOfflineGivesBackWhateverWentThrough() async {
        await gated {
            Fake.keys[key] = .init(limit: 1)
            let kept = Kept(nil)
            let license = controller(kept)
            Fake.loseActivateReply = true
            await license.activate(key)
            Fake.loseActivateReply = false
            #expect(activations(of: key).count == 1)
            await license.deactivate()
            #expect(kept.record == nil)
            #expect(activations(of: key).isEmpty)
        }
    }

    @Test func aNewKeyReplacesTheOldOneAndFreesItsMac() async {
        await gated {
            let kept = Kept(activated(key, daysAgo: 1))
            Fake.keys[other] = .init(limit: 1)
            let license = controller(kept)
            await license.activate(other)
            #expect(license.unlocks)
            #expect(kept.record?.key == other)
            #expect(activations(of: key).isEmpty)
            #expect(activations(of: other) == [Self.mac(other)])
        }
    }

    @Test func aPurchaseUnlocksEvenWhilePolarIsDown() async {
        await gated {
            Fake.keys[key] = .init(limit: 1)
            Fake.paidKey = key
            let kept = Kept(nil)
            let license = controller(kept, retryAfter: 0)
            Fake.polarDown = 502
            let claimed = await license.claim(UUID())
            #expect(claimed == .activated)
            #expect(license.unlocks)
            Fake.polarDown = nil
            await license.refresh()
            #expect(license.unlocks)
            #expect(kept.record?.isActivated == true)
            #expect(activations(of: key) == [Self.mac(key)])
        }
    }
}
