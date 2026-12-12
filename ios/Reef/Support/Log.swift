import os

enum Log {
    static let playback = Logger(subsystem: "com.dreamingofu.reef", category: "playback")
    static let system = Logger(subsystem: "com.dreamingofu.reef", category: "system")
}
