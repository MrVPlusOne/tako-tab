import Foundation

/// One progress report from a running download: how many bytes of the file are on disk so far and
/// how large the whole file is, when the server said. A resumed transfer counts the bytes it
/// resumed from, so `bytesWritten` is always a position in the file, not bytes moved this run.
nonisolated struct DownloadProgressSample: Equatable, Sendable {
    var bytesWritten: Int64
    /// Nil when the server sent no length, which leaves the percentage and time remaining unknown.
    var expectedBytes: Int64?

    var fraction: Double? {
        guard let expectedBytes, expectedBytes > 0 else {
            return nil
        }
        return Double(bytesWritten) / Double(expectedBytes)
    }
}

/// A download's measured speed and, when the file size is known, how long the rest will take.
nonisolated struct DownloadRate: Equatable, Sendable {
    var bytesPerSecond: Double
    /// Nil when the file size is unknown or nothing arrived during the measuring window.
    var secondsRemaining: TimeInterval?

    /// "42.5 MB/s · 1m 15s left", the form every download status line shows.
    var text: String {
        let speed = Self.speedText(bytesPerSecond: bytesPerSecond)
        guard let secondsRemaining else {
            return speed
        }
        return "\(speed) · \(Self.durationText(seconds: secondsRemaining)) left"
    }

    /// Decimal units, as Finder sizes files, so the speed matches the size shown beside the model.
    static func speedText(bytesPerSecond: Double) -> String {
        let units = ["B/s", "KB/s", "MB/s", "GB/s"]
        var value = max(bytesPerSecond, 0)
        var unitIndex = 0
        while value >= 1000, unitIndex < units.count - 1 {
            value /= 1000
            unitIndex += 1
        }
        // One decimal only while it is a meaningful share of the number ("4.2 MB/s", "42.5 MB/s"),
        // and none for bytes, where a fraction of a byte means nothing.
        let digits = unitIndex == 0 || value >= 100 ? 0 : 1
        return String(format: "%.\(digits)f %@", value, units[unitIndex])
    }

    /// The two largest units only ("1h 5m", "12m 30s", "45s"): beyond that the estimate is noise.
    static func durationText(seconds: TimeInterval) -> String {
        let total = Int(max(seconds, 0).rounded())
        let hours = total / 3600
        let minutes = total % 3600 / 60
        let remainder = total % 60
        if hours > 0 {
            return "\(hours)h \(minutes)m"
        }
        if minutes > 0 {
            return "\(minutes)m \(remainder)s"
        }
        return "\(remainder)s"
    }
}

/// Turns a download's progress reports into a steady speed and time remaining.
///
/// URLSession reports every chunk it writes, many times a second and in uneven bursts, so the rate
/// between two reports swings wildly. The estimator averages over the last few seconds and changes
/// the published `rate` at most once a second, so the numbers on screen are readable while they
/// still follow a real change in speed within a few seconds.
///
/// `ModelTransferTable` keeps one inside each running transfer, so a pause or a restart begins a
/// new measurement instead of counting the resumed bytes as instantly downloaded. Times are
/// `ProcessInfo.systemUptime` seconds passed in by the caller, which keeps this a pure value that
/// tests drive with made-up clocks.
nonisolated struct DownloadRateEstimator: Equatable, Sendable {
    /// How far back the speed is averaged.
    static let window: TimeInterval = 5
    /// The least time between two published estimates, and the least data behind the first one.
    static let refreshInterval: TimeInterval = 1

    private struct Sample: Equatable {
        var time: TimeInterval
        var progress: DownloadProgressSample
    }

    /// The estimate to show, nil until a second of data has arrived.
    private(set) var rate: DownloadRate?
    /// Oldest first. Holds the window plus the one sample just before it, so the averaged span
    /// covers the whole window instead of starting at the first report inside it.
    private var samples: [Sample] = []
    private var lastRefresh: TimeInterval?

    mutating func record(_ progress: DownloadProgressSample, at time: TimeInterval) {
        if let last = samples.last {
            // A report that hopped threads out of order says nothing new.
            guard time >= last.time else {
                return
            }
            // Fewer bytes than before means the server started the file over: measure afresh.
            if progress.bytesWritten < last.progress.bytesWritten {
                self = DownloadRateEstimator()
            }
        }

        samples.append(Sample(time: time, progress: progress))
        while samples.count > 2, samples[1].time <= time - Self.window {
            samples.removeFirst()
        }
        // The last bytes are in: what remains is checking the file, which no speed describes.
        if let expectedBytes = progress.expectedBytes, progress.bytesWritten >= expectedBytes {
            rate = nil
            return
        }

        guard let lastRefresh else {
            self.lastRefresh = time
            return
        }
        guard time - lastRefresh >= Self.refreshInterval, let first = samples.first else {
            return
        }
        let span = time - first.time
        guard span >= Self.refreshInterval else {
            return
        }
        let bytesPerSecond = Double(progress.bytesWritten - first.progress.bytesWritten) / span
        var secondsRemaining: TimeInterval?
        if let expectedBytes = progress.expectedBytes, expectedBytes > 0, bytesPerSecond > 0 {
            secondsRemaining = Double(max(expectedBytes - progress.bytesWritten, 0)) / bytesPerSecond
        }
        rate = DownloadRate(bytesPerSecond: bytesPerSecond, secondsRemaining: secondsRemaining)
        self.lastRefresh = time
    }

    /// Lets the clock run while no data arrives. URLSession reports nothing during a stall, so
    /// without this the last speed would stay on screen while the download sits still.
    mutating func advance(to time: TimeInterval) {
        guard let last = samples.last, time - last.time >= Self.refreshInterval else {
            return
        }
        record(last.progress, at: time)
    }
}
