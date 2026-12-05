import XCTest

/// 和「一定解得開」有關的模式判斷。
final class ModeSafetyTests: XCTestCase {
    /// 長按 Esc 要靠攔截器的模式：安全輸入 (密碼欄位) 開著時不能開始、清潔中要結束。
    func testModesWhoseEscapeNeedsEventTap() {
        XCTAssertTrue(CleaningMode.deckC(.keyboard).escapeNeedsEventTap)
        XCTAssertTrue(CleaningMode.deckC(.keyboardAndTrackpad).escapeNeedsEventTap)
        XCTAssertTrue(CleaningMode.deckC(.trackpad).escapeNeedsEventTap, "只鎖觸控板：Esc 靠攔截器，安全輸入時收不到")
        XCTAssertTrue(CleaningMode.all.escapeNeedsEventTap)
        XCTAssertTrue(CleaningMode.screenB.escapeNeedsEventTap, "螢幕清潔也鎖整個鍵盤，Esc 由攔截器偵測")
    }

    /// 需要攔截器的模式一定也需要「輔助使用」權限 (兩個判斷不能互相矛盾)
    func testEscapeTapModesNeedAccessibility() {
        let modes: [CleaningMode] = [.screenB, .deckC(.keyboard), .deckC(.trackpad), .deckC(.keyboardAndTrackpad), .all]
        for mode in modes where mode.escapeNeedsEventTap {
            XCTAssertTrue(mode.needsAccessibility, "\(mode.storageValue)")
        }
    }

    /// 螢幕清潔借用攔截器監看 Esc 時，任何來源的指標事件都不能被擋 (否則螢幕清潔會變成鎖觸控板)
    func testWatchEscapeOnlyBlocksNothing() {
        let policy = PointerBlockPolicy.watchEscapeOnly
        XCTAssertFalse(policy.blocksAnything)
        for source in [PointerSource.builtInTrackpad, .touchScreen, .externalPointer, .unknown] {
            XCTAssertFalse(policy.shouldBlock(source), "\(source)")
        }
        XCTAssertTrue(PointerBlockPolicy(blockBuiltInTrackpad: true, blockTouchScreen: false).blocksAnything)
        XCTAssertTrue(PointerBlockPolicy(blockBuiltInTrackpad: false, blockTouchScreen: true).blocksAnything)
    }

    /// 全黑視窗自己的 Esc 計時要比底層監聽晚一點 (讓底層監聽先完成)，但不能晚到讓人覺得沒反應
    func testOverlayEscapeIsSlightlyLaterThanTap() {
        XCTAssertGreaterThan(SessionPolicy.overlayEscapeSeconds, SessionPolicy.emergencyEscapeSeconds)
        XCTAssertLessThanOrEqual(SessionPolicy.overlayEscapeSeconds - SessionPolicy.emergencyEscapeSeconds, 0.5)
    }

    /// 使用者定案：任何清潔模式下整個鍵盤都沒有作用，只有長按 Esc 3 秒能解鎖
    func testEveryModeLocksTheWholeKeyboard() {
        let modes: [CleaningMode] = [.screenB, .all] + DeckTarget.allCases.map { .deckC($0) }
        for mode in modes {
            XCTAssertTrue(mode.locksKeyboard, "\(mode.storageValue) 沒有鎖鍵盤")
            XCTAssertTrue(mode.needsAccessibility, "\(mode.storageValue)")
        }
        for kind in ModeKind.allCases {
            XCTAssertTrue(kind.cleaningMode(keyboardAlsoLocksTrackpad: false).locksKeyboard, "\(kind.rawValue)")
        }
    }
}
