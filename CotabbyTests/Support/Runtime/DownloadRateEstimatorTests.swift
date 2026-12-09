import XCTest
@testable import Cotabby

/// Speed and time-remaining rules for model downloads, driven with a made-up clock: when the first
/// estimate appears, how far back it averages, how often it changes, and what resets it.
final class DownloadRateEstimatorTests: XCTestCase {
    private func sample(_ bytes: Int64, of expected: Int64? = 10_000) -> DownloadProgressSample {
        DownloadProgressSample(bytesWritten: bytes, expectedBytes: expected)
    }

    func test_firstEstimateWaitsForASecondOfData() {
        var estimator = DownloadRateEstimator()
        estimator.record(sample(0), at: 100)
        estimator.record(sample(500), at: 100.5)
        XCTAssertNil(estimator.rate)

        estimator.record(sample(1000), at: 101)
        XCTAssertEqual(estimator.rate, DownloadRate(bytesPerSecond: 1000, secondsRemaining: 9))
    }

    func test_estimateChangesAtMostOnceASecond() {
        var estimator = DownloadRateEstimator()
        estimator.record(sample(0), at: 0)
        estimator.record(sample(1000), at: 1)
        let first = estimator.rate

        estimator.record(sample(5000), at: 1.5)
        XCTAssertEqual(estimator.rate, first, "A burst inside the refresh interval must not flicker the numbers")

        estimator.record(sample(5000), at: 2)
        XCTAssertEqual(estimator.rate, DownloadRate(bytesPerSecond: 2500, secondsRemaining: 2))
    }

    func test_speedAveragesOnlyTheLastFiveSeconds() {
        var estimator = DownloadRateEstimator()
        // Ten seconds at 100 B/s, then the connection speeds up to 1,000 B/s.
        for second in 0...10 {
            estimator.record(sample(Int64(second) * 100, of: nil), at: TimeInterval(second))
        }
        for second in 11...15 {
            estimator.record(sample(1000 + Int64(second - 10) * 1000, of: nil), at: TimeInterval(second))
        }

        XCTAssertEqual(estimator.rate?.bytesPerSecond, 1000)
        XCTAssertNil(estimator.rate?.secondsRemaining, "No length was declared, so nothing says how much is left")
    }

    func test_advanceLetsAStalledDownloadShowNoSpeed() {
        var estimator = DownloadRateEstimator()
        estimator.record(sample(0), at: 0)
        estimator.record(sample(1000), at: 1)

        estimator.advance(to: 1.5)
        XCTAssertEqual(estimator.rate?.bytesPerSecond, 1000, "Less than a second without data is not a stall")

        estimator.advance(to: 2)
        XCTAssertEqual(estimator.rate?.bytesPerSecond, 500)
        estimator.advance(to: 8)
        XCTAssertEqual(estimator.rate, DownloadRate(bytesPerSecond: 0, secondsRemaining: nil))

        // Bytes arriving again are averaged over the window, which still holds the stall.
        estimator.record(sample(3000), at: 9)
        XCTAssertEqual(estimator.rate?.bytesPerSecond ?? 0, 2000.0 / 7, accuracy: 1e-9)
    }

    func test_advanceBeforeAnyDataDoesNothing() {
        var estimator = DownloadRateEstimator()
        estimator.advance(to: 50)
        estimator.record(sample(0), at: 51)
        estimator.record(sample(100), at: 52)
        XCTAssertEqual(estimator.rate?.bytesPerSecond, 100)
    }

    func test_fewerBytesThanBeforeStartsTheMeasurementOver() {
        var estimator = DownloadRateEstimator()
        estimator.record(sample(0), at: 0)
        estimator.record(sample(4000), at: 1)
        XCTAssertNotNil(estimator.rate)

        estimator.record(sample(0), at: 2)
        XCTAssertNil(estimator.rate)
        estimator.record(sample(300), at: 3)
        XCTAssertEqual(estimator.rate?.bytesPerSecond, 300)
    }

    func test_outOfOrderReportIsIgnored() {
        var estimator = DownloadRateEstimator()
        estimator.record(sample(0), at: 0)
        estimator.record(sample(1000), at: 2)
        let before = estimator

        estimator.record(sample(500), at: 1)
        XCTAssertEqual(estimator, before)
    }

    func test_completeFileShowsNoRate() {
        var estimator = DownloadRateEstimator()
        estimator.record(sample(0), at: 0)
        estimator.record(sample(5000), at: 1)
        XCTAssertNotNil(estimator.rate)

        estimator.record(sample(10_000), at: 1.2)
        XCTAssertNil(estimator.rate, "Validating the finished file is not part of the transfer")
    }

    func test_textFormatting() {
        XCTAssertEqual(DownloadRate(bytesPerSecond: 42_500_000, secondsRemaining: 75).text, "42.5 MB/s · 1m 15s left")
        XCTAssertEqual(DownloadRate(bytesPerSecond: 850_000).text, "850 KB/s")
        XCTAssertEqual(DownloadRate(bytesPerSecond: 0).text, "0 B/s")
        XCTAssertEqual(DownloadRate.speedText(bytesPerSecond: 999), "999 B/s")
        XCTAssertEqual(DownloadRate.speedText(bytesPerSecond: 4_210_000), "4.2 MB/s")
        XCTAssertEqual(DownloadRate.speedText(bytesPerSecond: 1_200_000_000), "1.2 GB/s")
        XCTAssertEqual(DownloadRate.durationText(seconds: 44.6), "45s")
        XCTAssertEqual(DownloadRate.durationText(seconds: 750), "12m 30s")
        XCTAssertEqual(DownloadRate.durationText(seconds: 3900), "1h 5m")
    }
}
