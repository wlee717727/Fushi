import Foundation

/// 所有和時間有關的規則集中在這裡，方便測試，也避免數字散落各處。
enum SessionPolicy {
    /// 自動解鎖時間的範圍 (秒)
    static let minimumSeconds = 30
    static let maximumSeconds = 600
    /// 預設 5 分鐘：3 分鐘擦完螢幕、鍵盤、觸控板太趕 (0.4.2 以前是 180)
    static let defaultSeconds = 300
    static let stepSeconds = 10

    /// Debug 版 (開發測試用) 的自動解鎖上限：30 秒。
    static let debugCapSeconds = 30

    /// 開始前的倒數 (秒)
    static let countdownSeconds: TimeInterval = 3
    /// B 面控制面板亮起後，多久沒操作就回到全黑 (秒)
    static let panelIdleSeconds: TimeInterval = 8
    /// 「結束清潔」要按住多久 (秒)
    static let holdToEndSeconds: TimeInterval = 2
    /// 緊急退出：任何模式下長按 Esc 幾秒一定能結束 (鍵盤鎖住時也有效)
    static let emergencyEscapeSeconds: TimeInterval = 3

    /// 目前是不是 Debug 版。
    static var isDebugBuild: Bool {
        #if DEBUG
        return true
        #else
        return false
        #endif
    }

    /// 把使用者設定的秒數換算成實際使用的秒數：
    /// 先夾在 30～600 之間；Debug 版再強制不超過 30 秒。
    static func effectiveDuration(requested: Int, isDebug: Bool) -> Int {
        let clamped = min(max(requested, minimumSeconds), maximumSeconds)
        return isDebug ? min(clamped, debugCapSeconds) : clamped
    }

    /// 螢幕清潔時，全黑視窗自己的長按 Esc 計時 (墊底用)：比底層監聽的 3 秒多 0.3 秒，
    /// 正常情況讓底層監聽先完成；底層監聽收不到按鍵時，由這個計時結束清潔。
    static let overlayEscapeSeconds: TimeInterval = emergencyEscapeSeconds + 0.3
    /// 清潔中每隔多久檢查一次「安全輸入」(和主計時器同一個節奏)
    static let secureInputCheckInterval: TimeInterval = 0.2

    /// 把秒數格式化成「2:05」。
    static func clockText(seconds: Int) -> String {
        let s = max(seconds, 0)
        return String(format: "%d:%02d", s / 60, s % 60)
    }

    /// 把秒數格式化成「3 分 0 秒」。
    static func durationText(seconds: Int) -> String {
        let s = max(seconds, 0)
        if s < 60 { return String(localized: "\(s) s") }
        return s % 60 == 0 ? String(localized: "\(s / 60) min") : String(localized: "\(s / 60) min \(s % 60) s")
    }
}

/// 清潔中偵測「安全輸入」(游標進了密碼欄位)。
///
/// 安全輸入一打開，macOS 就不再把按鍵交給任何 App 的攔截器：鍵盤鎖等於失效
/// (擦鍵盤時按到的鍵會直接打進密碼欄位)，長按 Esc 也收不到 (只鎖觸控板時 Esc 是主要出口)。
/// 所以鎖鍵盤或鎖觸控板期間要持續檢查，偵測到就結束清潔並說明。
/// 連續幾次都偵測到才算數：切換視窗時安全輸入可能一閃而過，不要因此中斷清潔。
struct SecureInputWatch: Equatable, Sendable {
    /// 連續幾次 (每次間隔 `SessionPolicy.secureInputCheckInterval`) 才算數：3 次約 0.6 秒
    static let requiredConsecutive = 3
    private(set) var consecutive = 0

    /// 傳入這一次的檢查結果；回傳 true 代表「確定被安全輸入接管，該結束清潔了」。
    mutating func observe(_ secureInputActive: Bool) -> Bool {
        consecutive = secureInputActive ? consecutive + 1 : 0
        return consecutive >= Self.requiredConsecutive
    }

    mutating func reset() { consecutive = 0 }
}
