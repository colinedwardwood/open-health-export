// SPDX-FileCopyrightText: 2026 Colin Edward Wood and contributors
// SPDX-License-Identifier: FSL-1.1-ALv2

import Foundation

/// Reads the UTC instants this app writes. Day bounds (`BucketKey.boundsP1D`) carry
/// fractional seconds; sample times (`Date.ISO8601Format()`) do not. Each ISO 8601
/// style rejects the other form, so every reader goes through here.
public enum UTCTimestamp {
    private static let whole = Date.ISO8601FormatStyle()
    private static let fractional = Date.ISO8601FormatStyle(includingFractionalSeconds: true)

    public static func parse(_ string: String) -> Date? {
        (try? whole.parse(string)) ?? (try? fractional.parse(string))
    }
}

/// The only module that constructs `Calendar`, `TimeZone`, and `Locale`.
public struct TemporalContext: Sendable {
    public var timeZoneIdentifier: String
    public var localeIdentifier: String
    public var tzDatabaseVersion: String

    public init(
        timeZoneIdentifier: String,
        localeIdentifier: String,
        tzDatabaseVersion: String
    ) {
        self.timeZoneIdentifier = timeZoneIdentifier
        self.localeIdentifier = localeIdentifier
        self.tzDatabaseVersion = tzDatabaseVersion
    }

    public static let utc = TemporalContext(
        timeZoneIdentifier: "UTC",
        localeIdentifier: "en_US_POSIX",
        tzDatabaseVersion: "unknown"
    )

    /// Host tzdata identity for live checkpoints and wire headers (R-84).
    public static var hostTzDatabaseVersion: String {
        let version = TimeZone.timeZoneDataVersion
        return version.isEmpty ? "unknown" : version
    }

    public static var utcHost: TemporalContext {
        TemporalContext(
            timeZoneIdentifier: "UTC",
            localeIdentifier: "en_US_POSIX",
            tzDatabaseVersion: hostTzDatabaseVersion
        )
    }

    /// #223: the device's own time zone, so a daily total is the day Health shows.
    /// Read at each export: after a time-zone change, new days are bucketed in the new
    /// zone. A day already exported keeps its bucket, whose key carries its `tzId`, so a
    /// day spanning the change can appear under both zones and receivers tell them apart
    /// by `tzId`.
    public static var deviceHost: TemporalContext {
        TemporalContext(
            timeZoneIdentifier: TimeZone.current.identifier,
            localeIdentifier: "en_US_POSIX",
            tzDatabaseVersion: hostTzDatabaseVersion
        )
    }

    /// The context of a zone recorded with stored day labels (#223): UTC when none was
    /// recorded, which is what labels written before then are. Nil for a zone this host
    /// cannot resolve, so a caller refuses rather than guesses.
    public init?(recordedZone identifier: String?) {
        guard let identifier else {
            self = .utc
            return
        }
        guard TimeZone(identifier: identifier) != nil else { return nil }
        self.init(
            timeZoneIdentifier: identifier,
            localeIdentifier: "en_US_POSIX",
            tzDatabaseVersion: Self.hostTzDatabaseVersion
        )
    }

    /// The `yyyy-MM-dd` day containing `date` in this context's zone. Every day key
    /// (census, emitted index, aggregate plans, "today") comes from here, so they all
    /// agree with the bucket bounds (#223). Loops over many records use `dayKeys()`.
    public func day(of date: Date) -> String {
        dayKeys().day(of: date)
    }

    /// `day(of:)` for an RFC 3339 UTC timestamp; its own date when it can't be read.
    public func day(ofTimestamp string: String) -> String {
        dayKeys().day(ofTimestamp: string)
    }

    /// The instants `[local midnight, next local midnight)` of a `yyyy-MM-dd` day in
    /// this context's zone. Nil when `day` is not a real calendar day.
    public func interval(ofDay day: String) -> DateInterval? {
        let parts = day.split(separator: "-", omittingEmptySubsequences: false).map { Int($0) }
        guard parts.count == 3, let year = parts[0], let month = parts[1], let dayOfMonth = parts[2]
        else { return nil }
        let calendar = calendar()
        guard let start = calendar.date(from: DateComponents(year: year, month: month, day: dayOfMonth)),
              let end = calendar.date(byAdding: .day, value: 1, to: start)
        else { return nil }
        return DateInterval(start: start, end: end)
    }

    /// One calendar for many day keys.
    public func dayKeys() -> DayKeys {
        DayKeys(calendar: calendar())
    }

    public func timeZone() -> TimeZone {
        TimeZone(identifier: timeZoneIdentifier) ?? TimeZone(secondsFromGMT: 0)!
    }

    public func locale() -> Locale {
        Locale(identifier: localeIdentifier)
    }

    public func calendar() -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone()
        calendar.locale = locale()
        return calendar
    }
}

public protocol Clock: Sendable {
    func now() -> Date
}

public struct SystemClock: Clock {
    public init() {}
    public func now() -> Date { Date() }
}

public struct FrozenClock: Clock {
    public var instant: Date
    public init(instant: Date) { self.instant = instant }
    public func now() -> Date { instant }
}

public struct DayBucket: Hashable, Sendable {
    public var year: Int
    public var month: Int
    public var day: Int

    public init(year: Int, month: Int, day: Int) {
        self.year = year
        self.month = month
        self.day = day
    }

    public static func containing(_ date: Date, context: TemporalContext) -> DayBucket {
        containing(date, calendar: context.calendar())
    }

    static func containing(_ date: Date, calendar: Calendar) -> DayBucket {
        let components = calendar.dateComponents([.year, .month, .day], from: date)
        return DayBucket(year: components.year ?? 0, month: components.month ?? 0, day: components.day ?? 0)
    }

    public var isoDay: String {
        func padded(_ value: Int, _ width: Int) -> String {
            let digits = String(value)
            return String(repeating: "0", count: max(0, width - digits.count)) + digits
        }
        return "\(padded(year, 4))-\(padded(month, 2))-\(padded(day, 2))"
    }
}

/// Day keys from one calendar, built once per context (see `TemporalContext.dayKeys()`).
public struct DayKeys: Sendable {
    let calendar: Calendar

    public func day(of date: Date) -> String {
        DayBucket.containing(date, calendar: calendar).isoDay
    }

    public func day(ofTimestamp string: String) -> String {
        UTCTimestamp.parse(string).map(day(of:)) ?? String(string.prefix(10))
    }
}

public struct DayBucketBounds: Sendable, Equatable {
    public var bucketStart: String
    public var bucketEnd: String
    public var bucketDurationSeconds: Int
    public var localStart: String

    public init(bucketStart: String, bucketEnd: String, bucketDurationSeconds: Int, localStart: String) {
        self.bucketStart = bucketStart
        self.bucketEnd = bucketEnd
        self.bucketDurationSeconds = bucketDurationSeconds
        self.localStart = localStart
    }
}

public enum BucketKey {
    /// Stable R-06 identity: metric|statistic|granularity|bucketStart|tz|scope.
    public static func render(
        metricWireId: String,
        statistic: String,
        granularity: String,
        bucketStart: String,
        timeZoneIdentifier: String,
        sourceScope: String
    ) -> String {
        [metricWireId, statistic, granularity, bucketStart, timeZoneIdentifier, sourceScope]
            .joined(separator: "|")
    }

    /// P1D bounds in the context time zone. DST may yield 23h/25h durations.
    public static func boundsP1D(day: String, context: TemporalContext) -> DayBucketBounds? {
        let parts = day.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3 else { return nil }
        let calendar = context.calendar()
        var startComponents = DateComponents()
        startComponents.year = parts[0]
        startComponents.month = parts[1]
        startComponents.day = parts[2]
        startComponents.hour = 0
        startComponents.minute = 0
        startComponents.second = 0
        guard let start = calendar.date(from: startComponents),
              let end = calendar.date(byAdding: .day, value: 1, to: start)
        else { return nil }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        let duration = Int(end.timeIntervalSince(start))
        return DayBucketBounds(
            bucketStart: formatter.string(from: start),
            bucketEnd: formatter.string(from: end),
            bucketDurationSeconds: duration,
            localStart: "\(day)T00:00:00"
        )
    }
}
