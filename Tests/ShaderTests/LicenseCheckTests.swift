import Foundation
import OutboundCore
import Testing
@testable import Outbound

/// How a key already on this Mac is confirmed. At login the network is often not up yet, so a check that can't reach
/// the store is tried again soon, and a key that only went too long without a check gets one before Outbound asks
/// for it again.
@Suite(.serialized)
@MainActor
struct LicenseCheckTests {
    /// Polar's validate endpoint, off the network until `up`.
    final class Line: URLProtocol {
        nonisolated(unsafe) static var up = false
        nonisolated(unsafe) static var reply: (status: Int, body: String) = (200, #"{"status":"granted","expires_at":null}"#)
        nonisolated(unsafe) static var asked = 0

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            Self.asked += 1
            guard Self.up else {
                client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
                return
            }
            let response = HTTPURLResponse(url: request.url!, statusCode: Self.reply.status, httpVersion: nil,
                                           headerFields: ["Content-Type": "application/json"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(Self.reply.body.utf8))
            client?.urlProtocolDidFinishLoading(self)
        }

        override func stopLoading() {}
    }

    final class Kept: @unchecked Sendable {
        var record: LicenseRecord?
        init(_ record: LicenseRecord?) { self.record = record }
    }

    private static let day: TimeInterval = 24 * 3600

    private func controller(_ kept: Kept, up: Bool, retry: [Duration] = [.milliseconds(30)],
                            patience: Duration = .seconds(5)) -> LicenseController {
        Line.up = up
        Line.asked = 0
        Line.reply = (200, #"{"status":"granted","expires_at":null}"#)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [Line.self]
        var polar = Polar()
        polar.session = URLSession(configuration: configuration)
        let vault = LicenseController.Vault(load: { kept.record }, save: { kept.record = $0; return true },
                                            delete: { kept.record = nil })
        let license = LicenseController(polar: polar, vault: vault)
        license.retryDelays = retry
        license.launchPatience = patience
        return license
    }

    private func record(checkedDaysAgo days: Double, revoked: Bool = false) -> LicenseRecord {
        LicenseRecord(key: "OUTBOUND-TEST", activationID: "aaaaaaaa-0000-4000-8000-000000000001",
                      validatedAt: .now.addingTimeInterval(-days * Self.day), revokedAt: revoked ? .now : nil)
    }

    /// Waits for `condition`, for as long as a busy test run may need.
    private func eventually(_ condition: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(10)
        while !condition() {
            if ContinuousClock.now > deadline { return false }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return true
    }

    private func gated<T>(_ body: () async throws -> T) async rethrows -> T {
        setenv("OUTBOUND_GATED", "1", 1)
        defer { unsetenv("OUTBOUND_GATED") }
        return try await body()
    }

    @Test func aLapsedKeyIsCheckedAgainOnceTheNetworkIsUpAndUnlocksWithoutAsking() async {
        await gated {
            let kept = Kept(record(checkedDaysAgo: 40))
            let license = controller(kept, up: false)
            #expect(!license.unlocks)
            #expect(license.awaitsCheck)
            // At login: no network yet.
            await license.refresh()
            #expect(!license.unlocks)
            #expect(license.message != nil)
            Line.up = true
            await license.checkBeforeAsking()
            #expect(license.unlocks)
            #expect(!license.awaitsCheck)
            #expect(license.message == nil)
            #expect(Line.asked >= 2)
            let saved = kept.record?.validatedAt ?? .distantPast
            #expect(Date.now.timeIntervalSince(saved) < 60)
        }
    }

    @Test func aCheckThatFailsIsTriedAgainSoonThenStopsOnceConfirmed() async throws {
        try await gated {
            // Still unlocked, but due for its daily check.
            let kept = Kept(record(checkedDaysAgo: 3))
            let license = controller(kept, up: false, retry: [.milliseconds(20), .milliseconds(40)])
            await license.refresh()
            #expect(await eventually { Line.asked >= 3 })
            #expect(license.unlocks)
            Line.up = true
            #expect(await eventually { Date.now.timeIntervalSince(kept.record?.validatedAt ?? .distantPast) < 60 })
            let confirmed = Line.asked
            // Confirmed today: no more asking, by the retries or the hourly check.
            try await Task.sleep(for: .milliseconds(200))
            await license.refresh()
            #expect(Line.asked == confirmed)
        }
    }

    @Test func aRefundedKeyIsAskedForAtOnce() async {
        await gated {
            let kept = Kept(record(checkedDaysAgo: 2, revoked: true))
            let license = controller(kept, up: true)
            #expect(!license.unlocks)
            #expect(!license.awaitsCheck)
            let started = ContinuousClock.now
            await license.checkBeforeAsking()
            #expect(ContinuousClock.now - started < .seconds(1))
        }
    }

    @Test func aKeyTheStoreNoLongerHonoursStopsTheWaitAndIsNotTriedAgain() async throws {
        try await gated {
            let kept = Kept(record(checkedDaysAgo: 40))
            let license = controller(kept, up: true)
            Line.reply = (404, #"{"error":"ResourceNotFound","detail":"License key is no longer active."}"#)
            await license.refresh()
            #expect(kept.record?.revokedAt != nil)
            #expect(!license.awaitsCheck)
            let started = ContinuousClock.now
            await license.checkBeforeAsking()
            #expect(ContinuousClock.now - started < .seconds(1))
            try await Task.sleep(for: .milliseconds(200))
            #expect(Line.asked == 1)
        }
    }

    @Test func withNoNetworkAtAllItAsksForTheKeyAfterAWhile() async {
        await gated {
            let kept = Kept(record(checkedDaysAgo: 40))
            let license = controller(kept, up: false, patience: .milliseconds(300))
            await license.refresh()
            let started = ContinuousClock.now
            await license.checkBeforeAsking()
            let waited = ContinuousClock.now - started
            #expect(waited >= .milliseconds(250) && waited < .seconds(10))
            #expect(license.awaitsCheck)
            #expect(license.message == String(localized: "Connect to the internet so Outbound can check your license."))
            // The record is kept as it was: nothing confirmed, nothing refused.
            #expect(kept.record?.revokedAt == nil)
        }
    }
}
