#if os(Windows)
import Foundation
import WinSDK

/// Foundation can report GMT as the current time zone on Windows (seen with Swift 6.4.4), which moved
/// the start of "today" by hours. Windows itself knows the offset.
public enum LocalTimeZone {
    public static var current: TimeZone {
        var info = TIME_ZONE_INFORMATION()
        let state = GetTimeZoneInformation(&info)
        // Minutes to add to local time to get UTC. 2 is TIME_ZONE_ID_DAYLIGHT.
        let bias = info.Bias + (state == 2 ? info.DaylightBias : info.StandardBias)
        return TimeZone(secondsFromGMT: -Int(bias) * 60) ?? .current
    }

    /// Makes it the default. Call before anything reads `Calendar.current`. The offset is fixed until
    /// the next start, so a daylight saving change is picked up then.
    public static func apply() { NSTimeZone.default = current }
}
#endif
