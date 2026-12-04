import XCTest

/// 清潔中偵測「安全輸入」：連續偵測到才結束清潔，一閃而過的不算。
final class SecureInputWatchTests: XCTestCase {
    func testNeedsConsecutiveDetections() {
        var watch = SecureInputWatch()
        for _ in 0..<(SecureInputWatch.requiredConsecutive - 1) {
            XCTAssertFalse(watch.observe(true), "還沒連續滿次數，不該結束清潔")
        }
        XCTAssertTrue(watch.observe(true), "連續滿次數：確定被安全輸入接管")
    }

    func testBlipDoesNotTrigger() {
        var watch = SecureInputWatch()
        // 切換視窗時安全輸入一閃而過：每次中斷都要重新算
        for _ in 0..<10 {
            XCTAssertFalse(watch.observe(true))
            XCTAssertFalse(watch.observe(false))
        }
        XCTAssertEqual(watch.consecutive, 0)
    }

    func testNeverTriggersWhenInactive() {
        var watch = SecureInputWatch()
        for _ in 0..<100 { XCTAssertFalse(watch.observe(false)) }
    }

    func testResetStartsOver() {
        var watch = SecureInputWatch()
        _ = watch.observe(true)
        _ = watch.observe(true)
        watch.reset()
        XCTAssertFalse(watch.observe(true), "重設後要重新累計")
    }

    func testDetectionTakesAboutHalfASecond() {
        // 0.2 秒檢查一次、連續 3 次：約 0.6 秒內結束清潔，使用者來不及在密碼欄打進太多字
        let seconds = Double(SecureInputWatch.requiredConsecutive) * SessionPolicy.secureInputCheckInterval
        XCTAssertLessThanOrEqual(seconds, 1.0)
    }
}
