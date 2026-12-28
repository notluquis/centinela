import Foundation

/// The hours when the menu bar shows no numbers. An outage still turns it red: this silences the
/// count, not the alarm.
public struct QuietHours: Equatable, Sendable {
    public var isOn: Bool
    /// Minutes since midnight, local time.
    public var start: Int
    public var end: Int

    public init(isOn: Bool = false, start: Int = 22 * 60, end: Int = 8 * 60) {
        self.isOn = isOn
        self.start = start
        self.end = end
    }

    /// The end is outside, so 22:00 to 08:00 is over at 08:00. Two equal times are no hours at
    /// all rather than the whole day: that hides nothing by surprise.
    public func contains(_ date: Date, calendar: Calendar = .current) -> Bool {
        guard isOn else { return false }
        let parts = calendar.dateComponents([.hour, .minute], from: date)
        let now = (parts.hour ?? 0) * 60 + (parts.minute ?? 0)
        return start <= end ? (start..<end).contains(now) : now >= start || now < end
    }

    /// The next time `contains` can change its answer, or `nil` when it never does.
    public func nextChange(after date: Date, calendar: Calendar = .current) -> Date? {
        guard isOn, start != end else { return nil }
        return [start, end].compactMap { minutes in
            calendar.nextDate(
                after: date,
                matching: DateComponents(hour: minutes / 60, minute: minutes % 60, second: 0),
                matchingPolicy: .nextTime
            )
        }.min()
    }
}
