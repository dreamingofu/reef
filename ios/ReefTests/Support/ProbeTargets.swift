import Foundation

/// `label=url,label=url` (or plain `url,url`) from an environment variable. xcodebuild forwards
/// `TEST_RUNNER_<NAME>` from its own environment to the test process as `<NAME>`.
enum ProbeTargets {
    static func parse(_ name: String) -> [(label: String, url: URL)] {
        let raw = ProcessInfo.processInfo.environment[name] ?? ""
        return raw.split(separator: ",").compactMap { entry in
            let parts = entry.split(separator: "=", maxSplits: 1).map(String.init)
            let label = parts.count == 2 ? parts[0] : String(entry)
            return URL(string: parts.count == 2 ? parts[1] : String(entry)).map { (label, $0) }
        }
    }
}
