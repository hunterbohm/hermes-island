import Foundation
import Testing
@testable import IslandCore

@Suite("Automatic update policy") struct UpdatePolicyTests {
    static let now = Date(timeIntervalSince1970: 1_800_000_000)
    static let old = ReleaseVersion(tag: "v0.2.0")!
    static let new = ReleaseVersion(tag: "v0.3.0")!

    static func situation(automatic: Bool = true, offered: ReleaseVersion? = new, staged: ReleaseVersion? = nil,
                          attempt: UpdateAttempt? = nil, inCall: Bool = false, sinceCall: TimeInterval? = nil,
                          idle: TimeInterval = 0, justLaunched: Bool = false) -> UpdatePolicy.Situation {
        .init(automatic: automatic, offered: offered, staged: staged, attempt: attempt, inCall: inCall,
              secondsSinceCall: sinceCall, secondsIdle: idle, justLaunched: justLaunched, now: now)
    }

    @Test func withTheSwitchOffNothingHappensByItself() {
        #expect(UpdatePolicy.step(Self.situation(automatic: false)) == .wait)
        #expect(UpdatePolicy.step(Self.situation(automatic: false, staged: Self.new, idle: 3600)) == .wait)
    }

    @Test func withNothingOfferedNothingHappens() {
        #expect(UpdatePolicy.step(Self.situation(offered: nil, idle: 3600)) == .wait)
        #expect(UpdatePolicy.step(Self.situation(offered: nil, staged: Self.old, idle: 3600)) == .wait)
    }

    @Test func anOfferIsDownloadedInTheBackgroundEvenWhileYouWork() {
        #expect(UpdatePolicy.step(Self.situation(idle: 0)) == .stage)
        #expect(UpdatePolicy.step(Self.situation(inCall: true)) == .stage)
    }

    @Test func aNewerOfferThanTheOneStagedIsStagedAgain() {
        #expect(UpdatePolicy.step(Self.situation(offered: Self.new, staged: Self.old, idle: 3600)) == .stage)
    }

    @Test func aStagedReleaseInstallsOnlyOnceTheMacIsIdle() {
        #expect(UpdatePolicy.step(Self.situation(staged: Self.new, idle: 0)) == .wait)
        #expect(UpdatePolicy.step(Self.situation(staged: Self.new, idle: UpdatePolicy.idleBeforeInstall - 1)) == .wait)
        #expect(UpdatePolicy.step(Self.situation(staged: Self.new, idle: UpdatePolicy.idleBeforeInstall)) == .install)
    }

    @Test func aTalkOrCallBackIsNeverInterrupted() {
        #expect(UpdatePolicy.step(Self.situation(staged: Self.new, inCall: true, idle: 3600)) == .wait)
        #expect(UpdatePolicy.step(Self.situation(staged: Self.new, inCall: true, idle: 3600, justLaunched: true)) == .wait)
    }

    @Test func aTalkThatJustEndedKeepsTheAppUpAForAWhile() {
        #expect(UpdatePolicy.step(Self.situation(staged: Self.new, sinceCall: 30, idle: 3600)) == .wait)
        #expect(UpdatePolicy.step(Self.situation(staged: Self.new, sinceCall: UpdatePolicy.quietAfterCall, idle: 3600)) == .install)
    }

    @Test func aStagedReleaseInstallsAtOnceWhenTheAppHasJustStarted() {
        #expect(UpdatePolicy.step(Self.situation(staged: Self.new, idle: 0, justLaunched: true)) == .install)
    }

    @Test func aFailedReleaseIsNotTriedAgainForADay() {
        let failed = UpdateAttempt(version: Self.new, at: Self.now.addingTimeInterval(-3600))
        #expect(UpdatePolicy.step(Self.situation(attempt: failed, idle: 3600)) == .wait)
        #expect(UpdatePolicy.step(Self.situation(staged: Self.new, attempt: failed, idle: 3600)) == .wait)
        let stale = UpdateAttempt(version: Self.new, at: Self.now.addingTimeInterval(-UpdatePolicy.retryAfter))
        #expect(UpdatePolicy.step(Self.situation(attempt: stale, idle: 3600)) == .stage)
        #expect(UpdatePolicy.step(Self.situation(staged: Self.new, attempt: stale, idle: 3600)) == .install)
    }

    @Test func aFailureOfAnOlderReleaseDoesNotBlockANewerOne() {
        let failed = UpdateAttempt(version: Self.old, at: Self.now.addingTimeInterval(-60))
        #expect(UpdatePolicy.step(Self.situation(attempt: failed)) == .stage)
    }

    @Test func anAttemptDatedInTheFutureDoesNotBlockForever() {
        let odd = UpdateAttempt(version: Self.new, at: Self.now.addingTimeInterval(86_400 * 30))
        #expect(UpdatePolicy.step(Self.situation(attempt: odd)) == .stage)
    }

    @Test func anAttemptRoundTripsThroughJSON() throws {
        let attempt = UpdateAttempt(version: Self.new, at: Date(timeIntervalSince1970: 1_800_000_000))
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        #expect(try decoder.decode(UpdateAttempt.self, from: encoder.encode(attempt)) == attempt)
    }
}
