/// A window that exists right now, as seen by whatever enumerates windows.
public struct LiveWindowInfo: Hashable, Sendable {
    public var bundleID: String
    public var title: String
    public var index: Int
    public var windowID: UInt32?
    /// Browser profile folder, when known (see `WindowRecord.profile`).
    public var profile: String?

    public init(bundleID: String, title: String, index: Int, windowID: UInt32? = nil, profile: String? = nil) {
        self.bundleID = bundleID
        self.title = title
        self.index = index
        self.windowID = windowID
        self.profile = profile
    }
}

public enum Matcher {
    /// Pairs saved records with live windows of the same app.
    /// Pass 0: same window ID (the app hasn't restarted). Pass 1: exact title. Pass 2: same title ending
    /// (Chrome ends every title with its profile, "… - Google Chrome – ian (aimable.ai)"; editors with the
    /// project). Pass 3: leftovers by capture order. A window of one browser profile never takes the place
    /// of another profile's window.
    /// Returns (index into `live`, record) pairs.
    public static func match(records: [WindowRecord], live: [LiveWindowInfo]) -> [(Int, WindowRecord)] {
        var result: [(Int, WindowRecord)] = []
        let byApp = Dictionary(grouping: records, by: \.bundleID)

        for (bundleID, appRecords) in byApp {
            var pendingRecords = appRecords.sorted { $0.index < $1.index }
            var pendingLive = live.indices
                .filter { live[$0].bundleID == bundleID }
                .sorted { live[$0].index < live[$1].index }

            for record in pendingRecords {
                guard let id = record.windowID,
                      let pos = pendingLive.firstIndex(where: { live[$0].windowID == id }) else { continue }
                result.append((pendingLive.remove(at: pos), record))
                pendingRecords.removeAll { $0 == record }
            }
            for record in pendingRecords where !record.title.isEmpty {
                if let pos = pendingLive.firstIndex(where: { live[$0].title == record.title && fits(record, live[$0]) }) {
                    result.append((pendingLive.remove(at: pos), record))
                    pendingRecords.removeAll { $0 == record }
                }
            }
            // Longest shared ending first, so each window goes to the profile (or project) it was saved with.
            // Windows that share only a short ending ("…)") aren't related; they're left to capture order.
            var pairs: [(record: WindowRecord, live: Int, length: Int)] = []
            for record in pendingRecords where !record.title.isEmpty {
                for liveIdx in pendingLive where fits(record, live[liveIdx]) {
                    let length = sharedEnding(record.title, live[liveIdx].title)
                    if length >= minimumSharedEnding { pairs.append((record, liveIdx, length)) }
                }
            }
            pairs.sort { a, b in
                if a.length != b.length { return a.length > b.length }
                if a.record.index != b.record.index { return a.record.index < b.record.index }
                return live[a.live].index < live[b.live].index
            }
            for pair in pairs {
                guard let r = pendingRecords.firstIndex(of: pair.record), let l = pendingLive.firstIndex(of: pair.live) else { continue }
                result.append((pendingLive.remove(at: l), pendingRecords.remove(at: r)))
            }
            // Same known profile first, so a window or record without one can't take another profile's only partner.
            for exact in [true, false] {
                for record in pendingRecords {
                    guard let pos = pendingLive.firstIndex(where: {
                        exact ? (record.profile != nil && record.profile == live[$0].profile) : fits(record, live[$0])
                    }) else { continue }
                    result.append((pendingLive.remove(at: pos), record))
                    pendingRecords.removeAll { $0 == record }
                }
            }
        }
        return result
    }

    /// Same browser profile, or one side doesn't know its profile.
    static func fits(_ record: WindowRecord, _ live: LiveWindowInfo) -> Bool {
        record.profile == nil || live.profile == nil || record.profile == live.profile
    }

    /// Shortest title ending that counts as a match: longer than " - Google Chrome" alone.
    static let minimumSharedEnding = 20

    /// Number of characters two titles share at their end.
    static func sharedEnding(_ a: String, _ b: String) -> Int {
        zip(a.reversed(), b.reversed()).prefix { $0 == $1 }.count
    }
}
