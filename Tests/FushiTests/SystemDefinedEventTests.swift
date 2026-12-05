import AppKit
import XCTest

/// 鍵盤攔截在背景執行緒解讀系統定義事件：不可以經過 NSEvent (按到 Caps Lock 會閃退)。
final class SystemDefinedEventTests: XCTestCase {

    private func makeSystemDefined(subtype: Int16) -> CGEvent {
        let ns = NSEvent.otherEvent(with: .systemDefined, location: .zero, modifierFlags: [],
                                    timestamp: 0, windowNumber: 0, context: nil,
                                    subtype: subtype, data1: 0x0A00, data2: -1)!
        return ns.cgEvent!
    }

    /// 直接讀 CGEvent 欄位的結果要和 NSEvent.subtype 一致 (滑鼠按鍵 7、媒體鍵 8 等)
    func testSubtypeMatchesNSEvent() {
        for subtype: Int16 in [0, 1, 7, 8, 10] {
            let event = makeSystemDefined(subtype: subtype)
            XCTAssertEqual(SystemDefinedEvent.subtype(of: event), subtype)
            XCTAssertEqual(NSEvent(cgEvent: event)?.subtype.rawValue, subtype)
        }
    }

    /// 在背景執行緒讀取也要正常 (攔截跑在自己的執行緒)
    func testSubtypeReadableOffMainThread() {
        let event = makeSystemDefined(subtype: 7)
        let done = expectation(description: "背景執行緒讀取")
        Thread {
            XCTAssertFalse(Thread.isMainThread)
            XCTAssertEqual(SystemDefinedEvent.subtype(of: event), 7)
            done.fulfill()
        }.start()
        wait(for: [done], timeout: 2)
    }

    /// 防止回歸：攔截程式 (背景執行緒) 不可以再建立 NSEvent
    func testEventTapCodeNeverCreatesNSEvent() throws {
        let lockDir = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/Fushi/Lock")
        for name in ["KeyboardLocker.swift", "PointerLocker.swift"] {
            let code = try String(contentsOf: lockDir.appendingPathComponent(name), encoding: .utf8)
                .split(separator: "\n").filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
                .joined(separator: "\n")
            XCTAssertFalse(code.contains("NSEvent("), "\(name) 在攔截執行緒建立 NSEvent，按 Caps Lock 會閃退")
        }
    }
}
