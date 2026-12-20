import Foundation

/// How the movie studio writes times: a runtime ("1:05", "1:02:05") and a shot's length ("3 s", "2.5 s").
public enum MovieFormat {
    /// "1:05", "0:08", "1:02:05".
    public static func time(_ seconds: Double) -> String {
        let s = Int(seconds.rounded())
        if s >= 3600 { return String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60) }
        return String(format: "%d:%02d", s / 60, s % 60)
    }

    public static func seconds(_ s: Double) -> String {
        s == s.rounded() ? "\(Int(s)) s" : String(format: "%.1f s", s)
    }
}
