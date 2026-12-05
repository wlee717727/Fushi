import CoreGraphics

/// 在背景攔截執行緒上解讀「系統定義事件」(NX_SYSDEFINED，type 14) 的工具。
///
/// 為什麼不用 `NSEvent(cgEvent:)`：鍵盤攔截跑在自己的執行緒上，按到 Caps Lock 時，
/// AppKit 建立 NSEvent 的過程會進到 HIToolbox 處理大寫鎖定切換，而 HIToolbox
/// 要求必須在主執行緒，否則 `dispatch_assert_queue` 直接中止整個 App。
/// 0.5.1 清潔鍵盤時手掌壓到左上角 (Esc、Tab、Caps Lock 一帶) 就會閃退，原因就是這個。
/// 所以攔截執行緒上一律只用 CGEvent 的 API。
enum SystemDefinedEvent {
    /// CGEvent 存放 NX_SYSDEFINED 子類型的欄位 (未公開；實測與 NSEvent.subtype 完全相同)
    static let subtypeField = CGEventField(rawValue: 99)!

    /// 讀取子類型 (例如 7 = 滑鼠按鍵狀態、8 = 音量／亮度／媒體鍵)，可以在任何執行緒呼叫
    static func subtype(of event: CGEvent) -> Int16 {
        Int16(truncatingIfNeeded: event.getIntegerValueField(subtypeField))
    }
}
