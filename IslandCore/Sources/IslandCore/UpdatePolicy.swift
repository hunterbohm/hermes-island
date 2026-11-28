import Foundation

/// A release the app tried to stage or install on its own and failed at, or started installing and has not been seen
/// to finish. The app does not try the same release again automatically for a day.
public struct UpdateAttempt: Codable, Sendable, Equatable {
    public var version: ReleaseVersion
    public var at: Date

    public init(version: ReleaseVersion, at: Date) { self.version = version; self.at = at }
}

/// What a signed app does about a newer release when it updates itself, so a talk is never cut short.
public enum UpdateStep: Sendable, Equatable {
    /// Nothing to do now.
    case wait
    /// Download the offered release and check it, but leave the running app alone.
    case stage
    /// Install the staged release: quit, swap the app, start the new copy.
    case install
}

/// When a signed app downloads and installs an update by itself. Pure, so the rules that keep it out of the way are
/// tested: it downloads in the background at any time, and quits to install only when no talk or call back is under
/// way, none ended a moment ago, and the Mac has had no keyboard or mouse input for a while. A launch is the one
/// exception to the idle rule: the app has just started, so there is nothing to interrupt.
public enum UpdatePolicy {
    /// After a talk or call back ends, the app stays up this long.
    public static let quietAfterCall: TimeInterval = 120
    /// No keyboard or mouse input for this long counts as idle.
    public static let idleBeforeInstall: TimeInterval = 5 * 60
    /// A release that failed, or whose install started and has not shown up, is not tried again for this long.
    public static let retryAfter: TimeInterval = 24 * 60 * 60

    public struct Situation: Sendable {
        public var automatic: Bool
        /// The release the feed offers this app now, if any.
        public var offered: ReleaseVersion?
        /// The release downloaded and checked, ready to install, if any.
        public var staged: ReleaseVersion?
        public var attempt: UpdateAttempt?
        public var inCall: Bool
        /// Seconds since a talk or call back was last under way. Nil when none has been since the app started.
        public var secondsSinceCall: TimeInterval?
        /// Seconds since the last keyboard or mouse input.
        public var secondsIdle: TimeInterval
        /// The app started a moment ago.
        public var justLaunched: Bool
        public var now: Date

        public init(automatic: Bool, offered: ReleaseVersion?, staged: ReleaseVersion?, attempt: UpdateAttempt? = nil,
                    inCall: Bool, secondsSinceCall: TimeInterval? = nil, secondsIdle: TimeInterval,
                    justLaunched: Bool = false, now: Date = .now) {
            self.automatic = automatic; self.offered = offered; self.staged = staged; self.attempt = attempt
            self.inCall = inCall; self.secondsSinceCall = secondsSinceCall; self.secondsIdle = secondsIdle
            self.justLaunched = justLaunched; self.now = now
        }
    }

    public static func step(_ situation: Situation) -> UpdateStep {
        guard situation.automatic, let offered = situation.offered else { return .wait }
        if let attempt = situation.attempt, attempt.version == offered {
            let elapsed = situation.now.timeIntervalSince(attempt.at)
            if elapsed >= 0, elapsed < retryAfter { return .wait }
        }
        guard situation.staged == offered else { return .stage }
        if situation.inCall { return .wait }
        if let sinceCall = situation.secondsSinceCall, sinceCall < quietAfterCall { return .wait }
        if situation.justLaunched || situation.secondsIdle >= idleBeforeInstall { return .install }
        return .wait
    }
}
