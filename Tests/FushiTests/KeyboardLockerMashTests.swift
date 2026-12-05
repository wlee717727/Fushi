import AppKit
import XCTest

/// 清潔鍵盤時手掌會同時壓到一大片按鍵：任何組合都要擋下、不可以閃退，只有長按 Esc 3 秒能解鎖。
/// 這裡不建立真的攔截 (不會鎖住電腦的鍵盤)，直接在背景執行緒餵事件給攔截器的判斷函式，
/// 和真的攔截一樣跑在非主執行緒上。
final class KeyboardLockerMashTests: XCTestCase {

    private static let modifierCombos: [CGEventFlags] = {
        let singles: [CGEventFlags] = [.maskCommand, .maskAlternate, .maskControl, .maskShift, .maskSecondaryFn, .maskAlphaShift]
        // 6 個修飾鍵的所有組合 (64 種)
        return (0..<(1 << singles.count)).map { bits in
            singles.enumerated().reduce(into: CGEventFlags()) { flags, item in
                if bits & (1 << item.offset) != 0 { flags.insert(item.element) }
            }
        }
    }()

    private func keyEvent(_ code: CGKeyCode, down: Bool, flags: CGEventFlags = []) -> CGEvent {
        let event = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down)!
        event.flags = flags
        return event
    }

    private func flagsEvent(_ code: CGKeyCode, flags: CGEventFlags) -> CGEvent {
        let event = keyEvent(code, down: true, flags: flags)
        event.type = .flagsChanged
        return event
    }

    private func systemDefined(subtype: Int16, data1: Int, flags: NSEvent.ModifierFlags) -> CGEvent {
        NSEvent.otherEvent(with: .systemDefined, location: .zero, modifierFlags: flags, timestamp: 0,
                           windowNumber: 0, context: nil, subtype: subtype, data1: data1, data2: -1)!.cgEvent!
    }

    private func onBackgroundThread(_ work: @escaping () -> Void) {
        let done = expectation(description: "背景執行緒")
        let thread = Thread { work(); done.fulfill() }
        thread.stackSize = 4 << 20
        thread.start()
        wait(for: [done], timeout: 60)
    }

    /// 全部 128 個鍵 × 64 種修飾鍵組合 × 按下／放開，全部擋下 (包含 ⌘Q、⌘Tab、⌘Space、⌃⌘Q、⌘⌥Esc)
    func testEveryKeyWithEveryModifierComboIsBlocked() {
        let locker = KeyboardLocker()
        locker.activateForTesting(until: Date().addingTimeInterval(60))
        var leaked: [String] = []
        onBackgroundThread {
            for code in CGKeyCode(0)..<128 where code != CGKeyCode(EscapeKey.keyCode) {
                for flags in Self.modifierCombos {
                    for down in [true, false] {
                        let event = self.keyEvent(code, down: down, flags: flags)
                        if locker.handle(type: event.type, event: event) != nil {
                            leaked.append("key \(code) flags \(flags.rawValue) down \(down)")
                        }
                    }
                }
            }
        }
        XCTAssertEqual(leaked, [], "有按鍵沒被擋下")
        XCTAssertEqual(locker.blockedCount, 127 * 64 * 2)
    }

    /// 修飾鍵本身 (⌘ ⌥ ⌃ ⇧ Fn Caps Lock，左右兩邊) 的按下／放開全部擋下
    func testModifierKeysAndCapsLockAreBlocked() {
        let locker = KeyboardLocker()
        locker.activateForTesting(until: Date().addingTimeInterval(60))
        var leaked = 0
        onBackgroundThread {
            for code: CGKeyCode in [55, 54, 58, 61, 59, 62, 56, 60, 63, 57] {
                for flags in Self.modifierCombos {
                    let event = self.flagsEvent(code, flags: flags)
                    if locker.handle(type: .flagsChanged, event: event) != nil { leaked += 1 }
                }
            }
        }
        XCTAssertEqual(leaked, 0)
    }

    /// Caps Lock、音量、亮度、媒體鍵這類「系統定義事件」：在背景執行緒處理不可以閃退 (0.5.1 的當機原因)，
    /// 全部擋下；只有滑鼠按鍵狀態 (子類型 7) 放行
    func testSystemDefinedEventsOffMainThreadNeverCrash() {
        let locker = KeyboardLocker()
        locker.activateForTesting(until: Date().addingTimeInterval(60))
        var events: [(Int16, CGEvent)] = []
        let flagSets: [NSEvent.ModifierFlags] = [[], .capsLock, [.command, .capsLock], [.command, .option, .control, .shift, .function]]
        for subtype in Int16(0)...15 {
            for flags in flagSets {
                for data1 in [(0x39 << 16) | 0x0A00, (0x39 << 16) | 0x0B00, (0 << 16) | 0x0A00, (16 << 16) | 0x0A00] {
                    events.append((subtype, systemDefined(subtype: subtype, data1: data1, flags: flags)))
                }
            }
        }
        var wrong: [Int16] = []
        onBackgroundThread {
            for (subtype, event) in events {
                let passed = locker.handle(type: CGEventType(rawValue: 14)!, event: event) != nil
                if passed != (subtype == KeyboardLocker.auxMouseButtonsSubtype) { wrong.append(subtype) }
            }
        }
        XCTAssertEqual(wrong, [])
    }

    /// 快速連按 Esc (含 ⌘Esc) 不會解鎖；Esc 也一律被擋下，不會打進前景 App
    func testRapidEscapeTapsDoNotUnlock() {
        let locker = KeyboardLocker()
        let unlocked = Locked(false)
        locker.onEmergencyExit = { unlocked.set(true) }
        locker.activateForTesting(until: Date().addingTimeInterval(60))
        var leaked = 0
        onBackgroundThread {
            for i in 0..<200 {
                let flags: CGEventFlags = i % 2 == 0 ? [] : [.maskCommand, .maskAlternate]
                for down in [true, false] {
                    let event = self.keyEvent(CGKeyCode(EscapeKey.keyCode), down: down, flags: flags)
                    if locker.handle(type: event.type, event: event) != nil { leaked += 1 }
                }
            }
        }
        let settle = expectation(description: "等超過 3 秒")
        DispatchQueue.global().asyncAfter(deadline: .now() + 3.5) { settle.fulfill() }
        wait(for: [settle], timeout: 5)
        XCTAssertEqual(leaked, 0)
        XCTAssertFalse(unlocked.get(), "快速連按 Esc 不可以解鎖")
    }

    /// 按住 Esc 的同時手掌一直狂壓其他鍵與組合鍵：3 秒後照樣解鎖，其他鍵不會打斷倒數
    func testHoldingEscapeWhileMashingStillUnlocks() {
        let locker = KeyboardLocker()
        let unlocked = expectation(description: "長按 Esc 解鎖")
        locker.onEmergencyExit = { unlocked.fulfill() }
        locker.activateForTesting(until: Date().addingTimeInterval(60))
        let escDown = keyEvent(CGKeyCode(EscapeKey.keyCode), down: true)
        XCTAssertNil(locker.handle(type: .keyDown, event: escDown), "Esc 也要被擋下")
        let mashing = Thread {
            let end = Date().addingTimeInterval(3.4)
            var i = 0
            while Date() < end {
                let code = CGKeyCode([0, 1, 12, 13, 48, 49, 50, 18, 57, 55, 122, 123][i % 12])
                let flags = Self.modifierCombos[i % Self.modifierCombos.count]
                let event = self.keyEvent(code, down: i % 2 == 0, flags: flags)
                _ = locker.handle(type: event.type, event: event)
                // Esc 的按鍵重複 (系統重送 keyDown) 也不能重設倒數
                if i % 50 == 0 { _ = locker.handle(type: .keyDown, event: escDown) }
                i += 1
                usleep(500)
            }
        }
        mashing.start()
        wait(for: [unlocked], timeout: 5)
    }
}
