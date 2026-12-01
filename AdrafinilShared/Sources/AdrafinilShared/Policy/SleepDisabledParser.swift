import Foundation

/// Reads the `SleepDisabled` flag out of `pmset -g` output. `pmset` lists the key under
/// "System-wide power settings:" only while it is set, so a missing line means `0`.
public enum SleepDisabledParser {
    public static func isDisabled(pmsetOutput: String) -> Bool {
        for line in pmsetOutput.split(whereSeparator: \.isNewline) {
            let fields = line.split(whereSeparator: \.isWhitespace)
            if fields.first == "SleepDisabled" {
                return fields.dropFirst().first == "1"
            }
        }
        return false
    }
}
