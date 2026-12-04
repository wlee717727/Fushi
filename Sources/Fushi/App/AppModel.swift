import AppKit
import Carbon.HIToolbox   // IsSecureEventInputEnabled：偵測密碼欄位的安全輸入
import SwiftUI

/// 主視窗側邊欄的項目。
enum SidebarItem: Hashable {
    case mode(ModeKind)
    case permissions
}

/// App 的中樞：保存設定、驅動狀態機，並依照狀態變化執行「副作用」
/// (開關全黑視窗、開關鍵盤攔截、顯示浮動面板)。
@MainActor
final class AppModel: ObservableObject {
    static let shared = AppModel()

    // MARK: 狀態

    @Published private(set) var state = SessionState()
    @Published private(set) var now = Date()
    @Published private(set) var escHolding = false
    /// 開始按住 Esc 的時間 (畫面用來畫 3 秒倒數)
    @Published private(set) var escHoldStartedAt: Date?
    /// 全黑時碰到鍵盤／觸控板／滑鼠的時間：畫面呼吸一下並提示「長按 Esc 3 秒結束」
    @Published private(set) var nudgeAt: Date?
    /// 呼吸提示預計淡出完畢的時間；持續碰觸會一直往後延
    @Published private(set) var nudgeEndsAt: Date?
    static let nudgeSeconds: TimeInterval = 6
    /// 側邊欄目前選的頁面；選到模式時同步更新 kind。
    @Published var sidebar: SidebarItem {
        didSet {
            if sidebar != oldValue { Diagnostics.log("側邊欄：\(oldValue) → \(sidebar)") }
            if case .mode(let k) = sidebar, k != kind { kind = k }
        }
    }
    @Published var alertMessage: String?

    // MARK: 設定 (存在 UserDefaults)

    @Published var kind: ModeKind {
        didSet {
            defaults.set(kind.rawValue, forKey: Keys.kind)
            if case .mode(let k) = sidebar, k != kind { sidebar = .mode(kind) }
        }
    }
    /// 鍵盤清潔時是否同時鎖住觸控板 (擦鍵盤時手掌常會碰到觸控板，預設打開)
    @Published var keyboardAlsoLocksTrackpad: Bool {
        didSet { defaults.set(keyboardAlsoLocksTrackpad, forKey: Keys.keyboardAlsoTrackpad) }
    }
    @Published var durationSeconds: Int {
        didSet {
            defaults.set(durationSeconds, forKey: Keys.duration)
            agent.scheduleStatusWrite()
        }
    }
    @Published var autoStartLastMode: Bool { didSet { defaults.set(autoStartLastMode, forKey: Keys.autoStart) } }
    @Published private(set) var lastMode: CleaningMode?
    /// App 內選的語言：寫進這個 App 自己的 AppleLanguages (和「系統設定 › 語言與地區 › App」同一個設定)
    @Published var language: AppLanguage {
        didSet {
            relaunchError = nil   // 換了語言，上一次的失敗訊息就不再適用
            if let code = language.code {
                defaults.set([code], forKey: "AppleLanguages")
            } else {
                defaults.removeObject(forKey: "AppleLanguages")
            }
        }
    }
    /// 這次啟動時的語言設定；和 language 不同代表要重新開啟才會生效
    let launchLanguage: AppLanguage
    /// 正在重新打開 (防連點：開新的一份需要零點幾秒，這段時間按鈕要停用)
    @Published private(set) var isRelaunching = false
    /// 重新打開失敗的原因，顯示在設定視窗的語言區塊下方
    @Published private(set) var relaunchError: String?

    let permissions = PermissionCenter()
    /// 由畫面設定，用來在需要時把主視窗叫出來。
    var openMainWindow: (() -> Void)?

    private let defaults = UserDefaults.standard
    private let locker = KeyboardLocker()
    private let pointerLocker = PointerLocker()
    /// 外接滑鼠 (全鎖需要)
    let externalMouse = ExternalMouseMonitor()
    private lazy var overlay = ScreenOverlayController(model: self)
    /// 給 AI agent 用的指令入口 (fushi-cli 的申請單由它處理)
    private(set) lazy var agent = AgentBridge(model: self)
    private let hud = FloatingHUD()
    private var ticker: Timer?
    private var escTimer: Timer?
    private var keyMonitor: Any?
    private var mouseMonitor: Any?
    private var safetyTimer: DispatchSourceTimer?
    /// 最後防線：主程式卡死、超過解鎖時間 5 秒還沒收掉畫面，就直接結束拂拭 (不經過主執行緒)
    private var lastResortTimer: DispatchSourceTimer?
    /// 「清潔中」旗標：背景的最後防線要讀，所以放在加鎖的盒子裡
    private let cleaningFlag = Locked(false)
    /// 上鎖失敗時是否要帶到權限頁 (外接滑鼠中斷、安全輸入這類失敗不需要)
    private var failureNeedsPermissionGuide = true
    /// 鎖鍵盤或鎖觸控板期間持續檢查「安全輸入」(密碼欄位)：被接管時攔截器收不到按鍵 (鍵盤鎖失效、長按 Esc 收不到)
    private var secureInputWatch = SecureInputWatch()

    private enum Keys {
        static let kind = "mode.kind"
        static let keyboardAlsoTrackpad = "mode.keyboard.alsoTrackpad"
        static let oldDeckKeyboard = "mode.deck.keyboard"   // 0.3.0 以前
        static let oldDeckTrackpad = "mode.deck.trackpad"   // 0.3.0 以前
        static let duration = "duration.seconds"
        static let autoStart = "launch.autoStartLastMode"
        static let lastMode = "mode.last"
        static let seenGuide = "permissions.seenGuide"
    }

    private init() {
        var savedKind = ModeKind(storedValue: defaults.string(forKey: Keys.kind) ?? "") ?? .screen
        var alsoTrackpad = defaults.object(forKey: Keys.keyboardAlsoTrackpad) as? Bool ?? true
        // 0.3.0 以前的「C 面兩個開關」換算成新設定 (只做一次，換算後刪掉舊值)
        if defaults.object(forKey: Keys.keyboardAlsoTrackpad) == nil,
           let old = ModeKind.migrate(storedKind: defaults.string(forKey: Keys.kind),
                                      deckKeyboard: defaults.object(forKey: Keys.oldDeckKeyboard) as? Bool,
                                      deckTrackpad: defaults.object(forKey: Keys.oldDeckTrackpad) as? Bool) {
            savedKind = old.kind
            alsoTrackpad = old.alsoTrackpad
            defaults.removeObject(forKey: Keys.oldDeckKeyboard)
            defaults.removeObject(forKey: Keys.oldDeckTrackpad)
        }
        kind = savedKind
        sidebar = .mode(savedKind)
        keyboardAlsoLocksTrackpad = alsoTrackpad
        let saved = defaults.integer(forKey: Keys.duration)
        durationSeconds = saved == 0 ? SessionPolicy.defaultSeconds
            : min(max(saved, SessionPolicy.minimumSeconds), SessionPolicy.maximumSeconds)
        autoStartLastMode = defaults.bool(forKey: Keys.autoStart)
        lastMode = defaults.string(forKey: Keys.lastMode).flatMap(CleaningMode.init(storageValue:))
        // 只看這個 App 自己的設定 (不含系統的偏好語言)，才分得出「跟隨系統」
        let ownLanguages = defaults.persistentDomain(forName: Bundle.main.bundleIdentifier ?? "")?["AppleLanguages"] as? [String]
        let current = AppLanguage.from(appleLanguages: ownLanguages)
        language = current
        launchLanguage = current
    }

    // MARK: 給畫面用的衍生資料

    /// 目前畫面上的選擇換算成實際的鎖定模式。
    var selectedMode: CleaningMode? { mode(for: kind) }

    /// 側邊欄的某一頁對應的鎖定模式 (鍵盤清潔會依「同時鎖住觸控板」決定)
    func mode(for kind: ModeKind) -> CleaningMode {
        kind.cleaningMode(keyboardAlsoLocksTrackpad: keyboardAlsoLocksTrackpad)
    }

    /// 不能按【開始清潔】的原因；nil 代表可以開始。
    var startBlockedReason: String? {
        guard let mode = selectedMode else { return nil }
        if mode == .all && !externalMouse.isConnected { return String(localized: "Connect an external mouse first") }
        return mode.unavailableReason
    }

    var effectiveDuration: Int {
        SessionPolicy.effectiveDuration(requested: durationSeconds, isDebug: SessionPolicy.isDebugBuild)
    }

    var remainingText: String {
        SessionPolicy.clockText(seconds: state.remainingSeconds(at: now) ?? 0)
    }

    var menuBarSymbol: String {
        if state.isCleaning { return "lock.fill" }
        if state.isCountingDown { return "timer" }
        return "sparkles"
    }

    var needsFirstRunGuide: Bool { !defaults.bool(forKey: Keys.seenGuide) }

    func markGuideSeen() { defaults.set(true, forKey: Keys.seenGuide) }

    // MARK: 使用者操作

    func startSelected() {
        guard let mode = selectedMode else { return }
        start(mode)
    }

    /// 開始清潔的結果 (畫面與指令入口共用)
    enum StartOutcome: Equatable {
        case started
        /// 正在倒數或清潔中
        case busy
        /// 缺少「輔助使用」權限
        case needsPermission
        /// 其他不能開始的原因 (給使用者看的文字)
        case blocked(String)
    }

    /// 現在不能開始這個模式的原因；nil 代表可以開始。只檢查，不改任何狀態、不跳出任何畫面。
    func startBlocker(for mode: CleaningMode) -> StartOutcome? {
        guard state.isIdle else { return .busy }
        if mode == .all && !externalMouse.isConnected {
            return .blocked(String(localized: "Full Lock needs an external mouse (Bluetooth or USB); you’ll use it to finish."))
        }
        if let reason = mode.unavailableReason { return .blocked(reason) }
        // 缺少權限就不進入鎖定
        permissions.refresh()
        if mode.needsAccessibility && !permissions.accessibility { return .needsPermission }
        // 有 App 正在用「安全輸入」(例如游標停在密碼欄位)：macOS 不讓任何 App 攔截鍵盤，鎖了也沒用
        if IsSecureEventInputEnabled(), let message = Self.secureInputStartMessage(for: mode) {
            return .blocked(message)
        }
        return nil
    }

    /// 開始清潔 (先倒數 3 秒)。
    /// - seconds：這一次的自動解鎖秒數；nil 用設定值。
    /// - presentUI：不能開始時要不要跳出提示或帶到權限頁 (指令入口呼叫時為 false，原因寫在回覆裡)。
    @discardableResult
    func start(_ mode: CleaningMode, seconds: Int? = nil, presentUI: Bool = true) -> StartOutcome {
        if let blocker = startBlocker(for: mode) {
            if presentUI {
                switch blocker {
                case .blocked(let message): alertMessage = message
                case .needsPermission: presentPermissionGuide()
                case .busy, .started: break
                }
            }
            return blocker
        }
        let requested = seconds ?? durationSeconds
        Diagnostics.log("開始倒數：\(mode.storageValue)，設定 \(requested) 秒")
        send(.start(mode, requestedSeconds: requested, now: Date()))
        return state.isCountingDown ? .started : .busy
    }

    static let secureInputMessage = String(localized: "An app is using Secure Input (for example, the cursor is in a password field, or Terminal has Secure Keyboard Entry on), so macOS won’t let any app lock the keyboard. Click outside the password field, then start cleaning.")

    /// 只鎖觸控板時的說法：鍵盤沒鎖，問題是「長按 Esc 會收不到」
    static let secureInputEscapeMessage = String(localized: "An app is using Secure Input (for example, the cursor is in a password field, or Terminal has Secure Keyboard Entry on). While it’s on, macOS hides the keyboard from Fushi, so you couldn’t end cleaning by holding Esc. Click outside the password field, then start cleaning.")
    /// 清潔途中被安全輸入接管：說清楚「已經自動結束、已經解鎖」
    static let secureInputDuringCleaningMessage = String(localized: "Cleaning ended and everything is unlocked. An app turned on Secure Input (for example, a password field appeared). While it’s on, macOS hides the keyboard from Fushi, so the keyboard lock and holding Esc can’t work.")

    /// 安全輸入開著時不能開始的原因；nil 代表這個模式不受影響 (螢幕清潔：全黑視窗自己收得到 Esc)
    static func secureInputStartMessage(for mode: CleaningMode) -> String? {
        if mode.locksKeyboard { return secureInputMessage }
        if mode.escapeNeedsEventTap { return secureInputEscapeMessage }
        return nil
    }

    func startLastMode() {
        if let lastMode { start(lastMode) }
    }

    func cancelCountdown() { send(.cancelCountdown) }
    func confirmEnd() { send(.confirmEnd) }
    func resumeDark() { send(.resumeDark) }
    func panelInteraction() { send(.interaction(now: Date())) }

    /// 重新打開時帶的啟動參數：新的一份看到就跳過「自動開始上次的模式」
    static let relaunchArgument = "FushiRelaunched"

    /// 重新打開拂拭 (套用新的語言)。清潔中不做，避免鎖定被中途結束。
    /// 先用系統的「開啟 App」開新的一份，確認開成功才結束自己：
    /// 從「下載」資料夾直接執行時，macOS 會讓 App 跑在臨時路徑，等自己結束後再開可能會找不到。
    func relaunch() {
        guard state.isIdle, !isRelaunching else { return }
        isRelaunching = true
        relaunchError = nil
        let config = NSWorkspace.OpenConfiguration()
        config.createsNewApplicationInstance = true
        config.arguments = ["-" + Self.relaunchArgument, "YES"]
        NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: config) { app, error in
            DispatchQueue.main.async {
                let model = AppModel.shared
                guard error == nil, app != nil else {
                    Diagnostics.log("重新打開失敗：\(error?.localizedDescription ?? "沒有開出新的一份")")
                    model.isRelaunching = false
                    model.relaunchError = String(localized: "Couldn’t reopen Fushi. Quit and open it again to use the new language.")
                    return
                }
                NSApp.terminate(nil)
            }
        }
    }

    func presentPermissionGuide() {
        Diagnostics.log("打開權限頁")
        openMainWindow?()
        NSApp.activate()
        sidebar = .permissions
    }

    /// 目前選的模式缺少權限時，開始按鈕會改成「先允許權限」。
    var selectedModeNeedsPermission: Bool {
        guard let mode = selectedMode, mode.unavailableReason == nil else { return false }
        return mode.needsAccessibility && !permissions.accessibility
    }

    /// App 啟動後呼叫：需要的話自動開始上次的模式 (一樣有 3 秒倒數可以取消)。
    func handleLaunch() {
        #if DEBUG
        // 開發用：-FushiTestRelaunch YES 啟動 2 秒後自動執行「立即重新打開」，用來實測重新打開的流程
        // 重新打開的那一次不再觸發，就算這個參數被寫進設定也不會無限重開
        if UserDefaults.standard.bool(forKey: "FushiTestRelaunch"),
           !UserDefaults.standard.bool(forKey: Self.relaunchArgument) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in self?.relaunch() }
        }
        #endif
        agent.start()
        // 只有「真的還沒允許」時才主動帶到權限頁；已經允許就直接停在模式頁
        permissions.refresh()
        if needsFirstRunGuide && !permissions.accessibility {
            presentPermissionGuide()
            return
        }
        // 為了換語言而重新打開的那一次，不要自動開始清潔 (使用者只是想換語言)
        let isRelaunch = UserDefaults.standard.bool(forKey: Self.relaunchArgument)
        if autoStartLastMode, !isRelaunch, let lastMode, lastMode.isAvailableInPhase1 {
            start(lastMode)
        }
    }

    /// App 結束前：保證所有鎖定都解除。
    func emergencyStop() {
        agent.appWillTerminate(wasIdle: state.isIdle)
        locker.stop()
        pointerLocker.stop()
        overlay.hide()
        hud.hide()
        removeMonitors()
    }

    // MARK: 指令入口的自我檢查

    /// 各道鎖「現在實際上」的狀態 (只讀)，給指令入口的自我檢查用。
    struct LockProbe: Equatable {
        var blackScreenShown: Bool
        /// 全黑視窗是前景的焦點視窗 (按鍵會送到它那裡並被吃掉)
        var blackScreenIsFrontmost: Bool
        var keyboardTapActive: Bool
        var pointerTapActive: Bool
        /// 鍵盤鎖到目前為止擋下幾個事件 (只有數量，沒有內容)
        var keysBlocked: Int
    }

    var lockProbe: LockProbe {
        LockProbe(blackScreenShown: overlay.isShowing, blackScreenIsFrontmost: overlay.isFrontmostKey,
                  keyboardTapActive: locker.isActive,
                  pointerTapActive: pointerLocker.isActive, keysBlocked: locker.blockedCount)
    }

    #if DEBUG
    /// 開發用：直接設定狀態，讓面板截圖工具畫出指定的畫面 (不會真的鎖定)。
    func debugPreview(state: SessionState, now: Date, escHoldStartedAt: Date? = nil, nudgeAt: Date? = nil) {
        self.state = state
        self.now = now
        self.nudgeAt = nudgeAt
        self.nudgeEndsAt = nudgeAt?.addingTimeInterval(Self.nudgeSeconds)
        self.escHoldStartedAt = escHoldStartedAt
        self.escHolding = escHoldStartedAt != nil
    }
    #endif

    // MARK: 狀態機與副作用

    private func send(_ event: SessionEvent) {
        let old = state
        var new = old
        new.handle(event)
        guard new != old else { return }
        Diagnostics.log("狀態：\(Diagnostics.describe(old)) → \(Diagnostics.describe(new))")
        state = new
        now = Date()
        applyEffects(from: old, to: new)
        agent.stateChanged(from: old, to: new)
    }

    private func applyEffects(from old: SessionState, to new: SessionState) {
        // 倒數開始／結束
        if new.isCountingDown && !old.isCountingDown {
            startTicker()
            showCountdownHUD()
        }
        if old.isCountingDown && !new.isCountingDown {
            hud.hide()
        }

        // 進入清潔
        if new.isCleaning && !old.isCleaning, let mode = new.activeMode, let deadline = new.deadline {
            beginCleaning(mode: mode, deadline: deadline)
            // 上鎖途中失敗 (已經收拾完、回到待命)：後面用舊狀態的步驟一律不做，免得又把游標藏起來
            guard state == new else { return }
        }
        // B 面全黑／控制面板切換
        if let display = new.screenDisplay, display != old.screenDisplay {
            overlay.update(display: display)
        }
        // 離開清潔
        if old.isCleaning && !new.isCleaning {
            endCleaning()
        }

        if new.isIdle {
            stopTicker()
            if case .lockFailed(let message)? = new.lastEnd {
                alertMessage = message
                // 主視窗可能是關著的 (從選單列開始)：一定打開並帶到前景，提示才看得到；權限問題再切到權限頁
                if failureNeedsPermissionGuide {
                    presentPermissionGuide()
                } else {
                    openMainWindow?()
                    NSApp.activate()
                }
                failureNeedsPermissionGuide = true
            }
        }
    }

    private func beginCleaning(mode: CleaningMode, deadline: Date) {
        lastMode = mode
        defaults.set(mode.storageValue, forKey: Keys.lastMode)
        armSafetyTimer(deadline: deadline)

        let failMessage = String(localized: "Couldn’t lock: make sure “Fushi” is turned on in System Settings › Privacy & Security › Accessibility.")

        // 倒數的 3 秒內情況可能變了，真正上鎖前再檢查一次
        if mode == .all && !externalMouse.isConnected {
            failureNeedsPermissionGuide = false
            send(.lockFailed(String(localized: "The external mouse disconnected, so Full Lock can’t start safely. Make sure the mouse is charged and connected, then try again."))); return
        }
        if IsSecureEventInputEnabled(), let message = Self.secureInputStartMessage(for: mode) {
            failureNeedsPermissionGuide = false
            send(.lockFailed(message)); return
        }
        cleaningFlag.set(true)
        armLastResort(deadline: deadline)
        // 清潔中「輔助使用」被關掉：攔截已經自己停了，這裡結束清潔並說明
        let lost: () -> Void = { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.state.isCleaning else { return }
                Diagnostics.log("清潔中輔助使用權限被撤銷，自動解除")
                self.send(.lockFailed(String(localized: "Accessibility permission was turned off during cleaning, so the lock was released.")))
            }
        }
        locker.onPermissionLost = lost
        pointerLocker.onPermissionLost = lost
        let emergency: () -> Void = { [weak self] in
            MainActor.assumeIsolated {
                Diagnostics.log("緊急退出：長按 Esc 3 秒")
                self?.confirmEnd()
            }
        }
        locker.onEmergencyExit = emergency
        pointerLocker.onEmergencyExit = emergency
        // 鍵盤或觸控板鎖住時，Esc 由攔截器偵測；畫面只負責顯示倒數 (時間到由攔截器結束)
        let escapeChanged: (Bool) -> Void = { [weak self] holding in
            MainActor.assumeIsolated { self?.setEscHold(holding) }
        }
        locker.onEscapeHoldChanged = escapeChanged
        pointerLocker.onEscapeHoldChanged = escapeChanged
        let blocked: () -> Void = { [weak self] in
            MainActor.assumeIsolated { self?.nudge() }
        }
        locker.onBlockedInput = blocked
        pointerLocker.onBlockedInput = blocked

        // 1. 鍵盤
        if mode.locksKeyboard && !locker.start(until: deadline) {
            send(.lockFailed(failMessage)); return
        }
        // 2. 指標：鎖觸控板 (全鎖時連觸控螢幕一起擋)。它也同時監看長按 Esc 3 秒 (只鎖觸控板時鍵盤沒鎖，靠它退出)
        if mode.locksTrackpad {
            let policy = PointerBlockPolicy(blockBuiltInTrackpad: true, blockTouchScreen: mode == .all)
            if !pointerLocker.start(policy: policy, until: deadline) {
                locker.stop()
                send(.lockFailed(failMessage)); return
            }
        }
        // 3. 畫面
        switch mode {
        case .screenB:
            overlay.show()
            installOverlayMonitors()
            startScreenEscapeGuard(deadline: deadline)
        case .deckC(let target):
            hud.show(DeckLockHUD(model: self, target: target))
        case .all:
            overlay.show()
            installOverlayMonitors()
            // 動外接滑鼠 → 叫出控制面板 (鍵盤已鎖，觸控螢幕被全黑畫面擋住)
            pointerLocker.onExternalActivity = { [weak self] in
                MainActor.assumeIsolated { self?.send(.keyPressed(now: Date())) }
            }
            // 外接滑鼠全部斷線 → 立刻全部解鎖
            externalMouse.onAllDisconnected = { [weak self] in
                MainActor.assumeIsolated {
                    Diagnostics.log("全鎖：外接滑鼠斷線，立刻解鎖")
                    self?.confirmEnd()
                }
            }
        }
    }

    /// 螢幕清潔的第二道 Esc 保險：有「輔助使用」權限時，另外用底層監聽看長按 Esc 3 秒 (只看按鍵、什麼都不擋)。
    /// 全黑視窗自己的按鍵處理要靠拂拭在前景；萬一前景被系統對話框搶走又搶不回來，
    /// 按鍵會送到別的 App，長按 Esc 就收不到。底層監聽不受前景影響，也不經過主執行緒。
    /// 這是「多一道」而不是「取代」：全黑視窗照常自己計時 (handleOverlayKey)，
    /// 因為底層監聽也有收不到的時候 (別的 App 開著安全輸入、按鍵來自遠端控制)。
    /// 沒有權限或啟動失敗時就只有全黑視窗那一道 (螢幕清潔本來就不需要權限)。
    private func startScreenEscapeGuard(deadline: Date) {
        guard permissions.accessibility else { return }
        pointerLocker.onPermissionLost = {
            // 螢幕清潔不靠這個權限上鎖：權限被關掉只是少一道保險，全黑視窗那一道還在，不結束清潔
            Diagnostics.log("螢幕清潔：輔助使用權限被撤銷，Esc 只剩全黑視窗處理")
        }
        let started = pointerLocker.start(policy: .watchEscapeOnly, until: deadline)
        Diagnostics.log("螢幕清潔：Esc 底層監聽\(started ? "已啟動" : "無法啟動，只由全黑視窗處理")")
    }

    /// 鎖鍵盤或鎖觸控板期間每 0.2 秒檢查一次：有 App 打開了「安全輸入」(例如跳出密碼視窗)，
    /// 攔截器就收不到按鍵：鍵盤鎖失效、長按 Esc 也收不到 (只鎖觸控板時 Esc 是主要出口)。
    /// 這時結束清潔並告訴使用者，不要讓畫面繼續顯示「已鎖定」。螢幕清潔不受影響，不檢查。
    private func checkSecureInput() {
        guard state.isCleaning, state.activeMode?.escapeNeedsEventTap == true else {
            secureInputWatch.reset()
            return
        }
        guard secureInputWatch.observe(IsSecureEventInputEnabled()) else { return }
        secureInputWatch.reset()
        Diagnostics.log("清潔中偵測到安全輸入，攔截器收不到按鍵，自動結束清潔")
        failureNeedsPermissionGuide = false
        send(.lockFailed(Self.secureInputDuringCleaningMessage))
    }

    private func endCleaning() {
        cleaningFlag.set(false)
        secureInputWatch.reset()
        safetyTimer?.cancel()
        safetyTimer = nil
        lastResortTimer?.cancel()
        lastResortTimer = nil
        locker.stop()
        pointerLocker.stop()
        pointerLocker.onExternalActivity = nil
        externalMouse.onAllDisconnected = nil
        overlay.hide()
        removeMonitors()
        cancelEscHold()
        locker.onBlockedInput = nil
        pointerLocker.onBlockedInput = nil
        nudgeAt = nil
        nudgeEndsAt = nil
        hud.hide()
    }

    /// 獨立於主計時器的保險：用背景佇列的計時器在截止時間送出 tick。
    private func armSafetyTimer(deadline: Date) {
        safetyTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: .global(qos: .userInitiated))
        timer.schedule(deadline: .now() + max(0, deadline.timeIntervalSinceNow) + 0.1)
        timer.setEventHandler { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.send(.tick(now: Date()))
                // 時鐘被往回調時 tick 不會判定到期；保險計時器到了就一定結束
                if self.state.isCleaning {
                    Diagnostics.log("保險計時器到期，強制結束清潔")
                    self.confirmEnd()
                }
            }
        }
        timer.resume()
        safetyTimer = timer
    }

    /// 最後防線：超過解鎖時間 5 秒，主程式還沒結束清潔 (例如主執行緒卡死)，就直接結束拂拭。
    /// 程式結束時全黑視窗與所有攔截都會跟著消失。完全不經過主執行緒。
    private func armLastResort(deadline: Date) {
        lastResortTimer?.cancel()
        let flag = cleaningFlag
        let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        timer.schedule(deadline: .now() + max(0, deadline.timeIntervalSinceNow) + 5)
        timer.setEventHandler {
            guard flag.get() else { return }
            Diagnostics.log("最後防線：超過解鎖時間仍未結束，直接結束拂拭")
            // 用 _exit 不用 exit：exit 會先跑收尾程序，主執行緒卡死時收尾也可能卡在同一個鎖上
            _exit(0)
        }
        timer.resume()
        lastResortTimer = timer
    }

    private func startTicker() {
        guard ticker == nil else { return }
        // 加到 .common 模式：選單打開或拖曳時計時器也照常跑
        let timer = Timer(timeInterval: SessionPolicy.secureInputCheckInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.now = Date()
                self.send(.tick(now: self.now))
                self.checkSecureInput()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        ticker = timer
    }

    private func stopTicker() {
        ticker?.invalidate()
        ticker = nil
    }

    private func showCountdownHUD() {
        hud.show(CountdownHUD(model: self))
    }

    // MARK: B 面的鍵盤處理

    /// B 面期間，App 收到的鍵盤事件全部在這裡處理後吃掉，不會打進任何地方 (包含 ⌘Q)。
    private func installOverlayMonitors() {
        removeMonitors()
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp, .flagsChanged]) { [weak self] event in
            MainActor.assumeIsolated { self?.handleOverlayKey(event) }
            return nil
        }
        mouseMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.mouseMoved, .leftMouseDown, .rightMouseDown, .leftMouseDragged, .scrollWheel]
        ) { [weak self] event in
            MainActor.assumeIsolated {
                guard let self else { return }
                if self.state.isPanelVisible {
                    self.panelInteraction()
                } else if let cg = event.cgEvent {
                    // 全黑時：觸控板或滑鼠 → 畫面呼吸一下；觸控螢幕 (擦螢幕) 不反應
                    let source = PointerSource.classify(EventSourceLookup.sender(of: cg))
                    if source == .builtInTrackpad || source == .externalPointer { self.nudge() }
                }
            }
            return event
        }
    }

    private func removeMonitors() {
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        if let mouseMonitor { NSEvent.removeMonitor(mouseMonitor) }
        keyMonitor = nil
        mouseMonitor = nil
    }

    private func handleOverlayKey(_ event: NSEvent) {
        let escape: UInt16 = 53
        switch event.type {
        case .keyDown:
            // B 面：按鍵不叫出控制面板 (面板一出現，觸控螢幕就能按到東西，擦螢幕時會誤觸)。
            // 只讓畫面呼吸一下提示「長按 Esc 3 秒結束」；按住 Esc 則顯示倒數。
            // 全黑視窗永遠自己計時。有底層監聽時 (startScreenEscapeGuard) 兩條路同時跑、互不排斥：
            // 底層監聽收得到就由它先完成；收不到時 (別的 App 開著安全輸入、遠端控制送來的按鍵) 由這裡墊底
            if event.keyCode == escape && !event.isARepeat { beginEscHold() }
            nudge()
        case .keyUp:
            if event.keyCode == escape { cancelEscHold() }
        case .flagsChanged:
            nudge()
        default:
            break
        }
    }

    /// 全黑時有人碰到鍵盤、觸控板或滑鼠：畫面呼吸一下，提示怎麼結束 (控制面板亮著時不需要)。
    private func nudge() {
        guard state.isCleaning, state.activeMode?.usesBlackScreen == true,
              !state.isPanelVisible, escHoldStartedAt == nil else { return }
        let now = Date()
        let end = now.addingTimeInterval(Self.nudgeSeconds)
        // 已經在顯示：只把結束時間往後延，畫面維持亮著、繼續緩慢呼吸
        if nudgeAt == nil || (nudgeEndsAt ?? .distantPast) <= now {
            nudgeAt = now
        }
        nudgeEndsAt = end
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.nudgeSeconds + 0.1) { [weak self] in
            guard let self, let e = self.nudgeEndsAt, e <= Date() else { return }
            self.nudgeAt = nil
            self.nudgeEndsAt = nil
        }
    }

    /// 攔截器回報 Esc 按住／放開：只更新畫面狀態。
    private func setEscHold(_ holding: Bool) {
        guard state.isCleaning else { return }
        if holding {
            if !escHolding {
                let start = Date()
                escHolding = true
                escHoldStartedAt = start
                // 放開事件萬一漏掉：4.5 秒後還在清潔中，就把倒數收掉，讓結束按鈕回來
                DispatchQueue.main.asyncAfter(deadline: .now() + SessionPolicy.emergencyEscapeSeconds + 1.5) { [weak self] in
                    guard let self, self.escHoldStartedAt == start, self.state.isCleaning else { return }
                    self.cancelEscHold()
                }
            }
        } else {
            cancelEscHold()
        }
    }

    /// 長按 Esc 3 秒結束清潔 (B 面：鍵盤沒鎖，由畫面自己計時)。
    private func beginEscHold() {
        cancelEscHold()
        escHolding = true
        escHoldStartedAt = Date()
        // 比底層監聽晚一點點到期：正常情況讓底層監聽先完成 (它會吞掉還按著的 Esc，不會打進前景 App)
        let timer = Timer(timeInterval: SessionPolicy.overlayEscapeSeconds, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.escHolding else { return }
                self.escHolding = false
                self.confirmEnd()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        escTimer = timer
    }

    private func cancelEscHold() {
        escTimer?.invalidate()
        escTimer = nil
        if escHolding { escHolding = false }
        if escHoldStartedAt != nil { escHoldStartedAt = nil }
    }
}
