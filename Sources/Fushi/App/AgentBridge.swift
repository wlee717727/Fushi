import AppKit
import Carbon.HIToolbox   // IsSecureEventInputEnabled

/// 給 AI agent 用的指令入口 (App 這一端)。
///
/// 包在 App 裡的 `fushi-cli` 只會把申請單放進收件匣；這裡負責讀取、驗證、執行、寫結果。
/// 安全原則：申請單不能做任何削弱安全的事。
/// - 開始清潔走和按鈕完全相同的路 (3 秒倒數、權限、安全輸入、外接滑鼠檢查、自動解鎖)，秒數 30～600。
///   沒有任何指令能關掉長按 Esc、略過倒數或延長上限。
/// - 節流 (`AgentStartThrottle`)：使用者親手結束後 60 秒內不接受申請單開始；10 分鐘內最多開始 10 次。
/// - 自我檢查的假按鍵只在確定會被拂拭自己吃掉時才送 (`AgentSelftestGate`)。
/// - 超過 60 秒的申請單一律作廢：App 沒開時留下的舊申請單，不會在下次打開時突然上鎖。
/// - 只收一般檔案 (不跟著捷徑走)、最大 4 KB、檔名必須等於編號、同一張不重複執行、一輪最多 20 張。
/// - 資料夾必須是自己的真資料夾 (不是捷徑)，否則整個入口停用。
/// - 可以整個關掉：`defaults write com.wlee717727.Fushi agent.enabled -bool NO`
@MainActor
final class AgentBridge {
    static let enabledKey = "agent.enabled"

    private weak var model: AppModel?
    private var watcher: DispatchSourceFileSystemObject?
    private var activeObserver: NSObjectProtocol?
    private var handled: Set<String> = []
    private var started = false
    private var selftestRunning = false
    /// 「我是負責收件的那一份」的鎖檔 (整個執行期間握著)
    private var lockFD: Int32 = -1
    private var lockRetry: Timer?
    private var retryScheduled = false
    private var statusWriteScheduled = false
    private var lastWrittenStatus: AgentStatus?
    private var throttle = AgentStartThrottle()
    /// 正在由申請單結束清潔 (stop)：這次結束不算「使用者親手結束」
    private var endingByRequest = false
    /// 自我檢查正在送出「長按 Esc」：這次結束不算「使用者親手結束」
    private var escapeTestRunning = false
    /// 最近一次回到待命的時間 (開機後秒數)；自我檢查用來確認清潔是不是被假 Esc 結束的
    private var lastIdleAt: TimeInterval?
    /// 自我檢查進行中收到的 stop：等自我檢查結束後馬上執行 (避免假按鍵送出後、還沒被擋下前鎖就被拆掉)
    private var deferredStops: [ValidatedAgentRequest] = []

    private static let throttleStartsKey = "agent.throttle.starts"
    private static let throttleManualEndKey = "agent.throttle.manualEnd"

    init(model: AppModel) {
        self.model = model
    }

    var isEnabled: Bool {
        UserDefaults.standard.object(forKey: Self.enabledKey) as? Bool ?? true
    }

    private var uptime: TimeInterval { ProcessInfo.processInfo.systemUptime }

    /// App 啟動後呼叫：建立資料夾、寫出狀態、開始監看收件匣。
    func start() {
        guard !started else { return }
        guard isEnabled else {
            Diagnostics.log("指令入口：已用 agent.enabled 關閉")
            return
        }
        let fm = FileManager.default
        let folders = [AgentPaths.root, AgentPaths.inbox, AgentPaths.results]
        do {
            for dir in folders {
                try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            }
        } catch {
            Diagnostics.log("指令入口：無法建立資料夾，停用 (\(error.localizedDescription))")
            return
        }
        // 三個資料夾都必須是「自己的真資料夾」。被換成捷徑的話，讀檔、刪檔、寫檔都會跑到別的地方去，所以整個停用
        guard folders.allSatisfy(AgentInbox.isOwnDirectory) else {
            Diagnostics.log("指令入口：資料夾不是自己的一般資料夾 (可能被換成捷徑)，停用")
            return
        }
        for dir in folders { chmod(dir.path, 0o700) }   // 只有自己能讀寫

        // 同時開著兩份拂拭時 (例如換語言重新打開的那一瞬間)，只有搶到鎖的那一份收件，
        // 才不會兩份搶著處理同一張申請單。另一份每 2 秒再試一次，前一份結束後自動接手。
        guard acquireLock() else {
            if lockRetry == nil {
                Diagnostics.log("指令入口：另一份拂拭正在收件，等它結束後接手")
                let timer = Timer(timeInterval: 2, repeats: true) { [weak self] _ in
                    MainActor.assumeIsolated { self?.start() }
                }
                RunLoop.main.add(timer, forMode: .common)
                lockRetry = timer
            }
            return
        }
        lockRetry?.invalidate()
        lockRetry = nil
        started = true
        loadThrottle()
        writeStatusNow()

        let fd = open(AgentPaths.inbox.path, O_EVTONLY | O_NOFOLLOW | O_CLOEXEC)
        if fd >= 0 {
            let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .rename], queue: .main)
            source.setEventHandler { [weak self] in
                MainActor.assumeIsolated { self?.processInbox() }
            }
            source.setCancelHandler { close(fd) }
            source.resume()
            watcher = source
        } else {
            Diagnostics.log("指令入口：無法監看收件匣，只在切回前景時處理")
        }
        activeObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.processInbox() }
        }
        Diagnostics.log("指令入口啟動：\(AgentPaths.root.path)")
        processInbox()
    }

    /// 用 flock 搶「收件權」。程序結束 (包含當掉) 時系統會自動放掉，不會留下卡死的鎖。
    private func acquireLock() -> Bool {
        if lockFD >= 0 { return true }
        let fd = open(AgentPaths.lock.path, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return false }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            close(fd)
            return false
        }
        lockFD = fd
        return true
    }

    /// 資料夾還是不是自己的真資料夾 (啟動後才被換成捷徑的話，這裡會發現)
    private var foldersAreSafe: Bool {
        [AgentPaths.root, AgentPaths.inbox, AgentPaths.results].allSatisfy(AgentInbox.isOwnDirectory)
    }

    /// 發現資料夾被動過手腳：整個入口停用到 App 重新打開
    private func shutDown(reason: String) {
        Diagnostics.log("指令入口停用：\(reason)")
        started = false
        watcher?.cancel()
        watcher = nil
        if let activeObserver { NotificationCenter.default.removeObserver(activeObserver) }
        activeObserver = nil
        // 放掉收件的鎖：CLI 才會馬上知道沒有人在收件 (回報代碼 3，而不是空等到逾時)
        if lockFD >= 0 {
            flock(lockFD, LOCK_UN)
            close(lockFD)
            lockFD = -1
        }
    }

    /// App 結束前呼叫：清潔中直接結束拂拭，也算「使用者親手結束」(冷卻照記)
    func appWillTerminate(wasIdle: Bool) {
        guard started, !wasIdle, !endingByRequest, !escapeTestRunning else { return }
        throttle.noteManualEnd(at: uptime)
        saveThrottle()
    }

    // MARK: 節流的存檔 (App 重新打開後不歸零)

    private func loadThrottle() {
        let defaults = UserDefaults.standard
        let now = Date().timeIntervalSince1970
        let starts = (defaults.array(forKey: Self.throttleStartsKey) as? [Double] ?? []).map { now - $0 }
        let manualEnd = (defaults.object(forKey: Self.throttleManualEndKey) as? Double).map { now - $0 }
        throttle = AgentStartThrottle(startsSecondsAgo: starts, manualEndSecondsAgo: manualEnd, now: uptime)
    }

    private func saveThrottle() {
        let defaults = UserDefaults.standard
        let wallNow = Date().timeIntervalSince1970
        let upNow = uptime
        defaults.set(throttle.starts.map { wallNow - (upNow - $0) }, forKey: Self.throttleStartsKey)
        if let end = throttle.manualEndAt {
            defaults.set(wallNow - (upNow - end), forKey: Self.throttleManualEndKey)
        } else {
            defaults.removeObject(forKey: Self.throttleManualEndKey)
        }
    }

    // MARK: 給 AppModel 呼叫

    /// 狀態機有變化時呼叫 (可能非常頻繁，例如控制面板亮著時每次滑鼠移動)。
    /// 這裡只記下「使用者親手結束」並排一次合併後的寫檔，不做任何重的工作。
    func stateChanged(from old: SessionState, to new: SessionState) {
        guard started else { return }
        if !old.isIdle && new.isIdle {
            lastIdleAt = uptime
            let byHand = new.lastEnd == .userConfirmed || new.lastEnd == .countdownCancelled
            if byHand && !endingByRequest && !escapeTestRunning {
                throttle.noteManualEnd(at: uptime)
                saveThrottle()
            }
        }
        scheduleStatusWrite()
    }

    /// 最多每 0.1 秒寫一次狀態檔，而且內容沒變就不寫。
    func scheduleStatusWrite() {
        guard started, !statusWriteScheduled else { return }
        statusWriteScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
            self?.statusWriteScheduled = false
            self?.writeStatusNow()
        }
    }

    // MARK: 狀態檔

    func currentStatus() -> AgentStatus {
        let info = Bundle.main.infoDictionary
        var status = AgentStatus(
            version: AgentLimits.protocolVersion,
            appVersion: info?["CFBundleShortVersionString"] as? String ?? "?",
            build: info?["CFBundleVersion"] as? String ?? "?",
            pid: ProcessInfo.processInfo.processIdentifier,
            updatedAt: Date(),
            phase: "idle", mode: nil, countdownEndsAt: nil, deadline: nil,
            durationSeconds: model?.durationSeconds ?? SessionPolicy.defaultSeconds,
            lastEnd: nil,
            accessibility: false, externalMouse: false,
            touchScreen: TouchScreen.isPresent,
            secureInput: IsSecureEventInputEnabled(),
            blackScreen: false, controlPanelVisible: false)
        guard let model else { return status }
        model.permissions.refresh()
        status.accessibility = model.permissions.accessibility
        status.externalMouse = model.externalMouse.isConnected
        switch model.state.phase {
        case .idle:
            status.phase = "idle"
        case .countdown(let mode, let endsAt, _):
            status.phase = "countdown"
            status.mode = mode.agentMode.rawValue
            status.countdownEndsAt = endsAt
        case .cleaning(let mode, let deadline, _):
            status.phase = "cleaning"
            status.mode = mode.agentMode.rawValue
            status.deadline = deadline
            status.blackScreen = mode.usesBlackScreen
            status.controlPanelVisible = model.state.isPanelVisible
        }
        switch model.state.lastEnd {
        case nil: status.lastEnd = nil
        case .userConfirmed?: status.lastEnd = "ended-by-user"
        case .timeout?: status.lastEnd = "auto-unlocked"
        case .countdownCancelled?: status.lastEnd = "countdown-cancelled"
        case .lockFailed?: status.lastEnd = "lock-failed"
        }
        return status
    }

    private func writeStatusNow() {
        guard started else { return }
        let status = currentStatus()
        // 只有時間戳不同就不用重寫
        var comparable = status
        comparable.updatedAt = lastWrittenStatus?.updatedAt ?? status.updatedAt
        guard comparable != lastWrittenStatus else { return }
        // 寫成功才記下來；失敗的話下次還會再試
        if write(status, to: AgentPaths.status) { lastWrittenStatus = status }
    }

    @discardableResult
    private func write<T: Encodable>(_ value: T, to url: URL) -> Bool {
        guard let data = try? AgentJSON.encoder.encode(value) else { return false }
        do {
            try data.write(to: url, options: .atomic)
            chmod(url.path, 0o600)
            return true
        } catch {
            Diagnostics.log("指令入口：寫檔失敗 \(url.lastPathComponent)：\(error.localizedDescription)")
            return false
        }
    }

    // MARK: 收件匣

    func processInbox() {
        guard started, model != nil else { return }
        // 每一輪都重新確認資料夾沒有被換成捷徑，才去讀檔、刪檔
        guard foldersAreSafe else {
            shutDown(reason: "資料夾不再是自己的一般資料夾 (可能被換成捷徑)")
            return
        }
        let scan = AgentInbox.scan(inbox: AgentPaths.inbox)
        if scan.dropped > 0 {
            Diagnostics.log("指令入口：一次送來太多申請單，丟掉 \(scan.dropped) 張")
        }
        for entry in scan.entries {
            switch entry {
            case .rejected(let id, let command, let reason):
                guard claim(id) else { continue }
                finish(id: id, command: command, ok: false, dryRun: false, message: reason)
            case .request(let id, let request):
                guard claim(id) else { continue }
                switch request.validate(now: Date()) {
                case .failure(let error):
                    finish(id: id, command: request.command, ok: false, dryRun: request.dryRun ?? false, message: error.message)
                case .success(let valid):
                    handle(valid)
                }
            }
        }
        if scan.needsRetry && !retryScheduled {
            retryScheduled = true
            DispatchQueue.main.asyncAfter(deadline: .now() + AgentInbox.settleSeconds + 0.1) { [weak self] in
                self?.retryScheduled = false
                self?.processInbox()
            }
        }
    }

    /// 同一個編號只處理一次 (已經有結果檔的也不再處理)
    private func claim(_ id: String) -> Bool {
        let resultPath = AgentPaths.results.appendingPathComponent(id + ".json").path
        guard !handled.contains(id), !FileManager.default.fileExists(atPath: resultPath) else { return false }
        if handled.count > 2000 { handled.removeAll() }
        handled.insert(id)
        return true
    }

    private func handle(_ request: ValidatedAgentRequest) {
        guard let model else { return }
        let command = request.command.rawValue
        switch request.command {
        case .status:
            finish(id: request.id, command: command, ok: true, dryRun: request.dryRun, message: "Status read.")

        case .start:
            guard let agentMode = request.mode else { return }
            let mode = CleaningMode(agentMode: agentMode)
            let seconds = request.seconds ?? model.durationSeconds
            let effective = SessionPolicy.effectiveDuration(requested: seconds, isDebug: SessionPolicy.isDebugBuild)
            var details = ["mode": agentMode.rawValue, "unlockAfterSeconds": String(effective),
                           "countdownSeconds": String(Int(SessionPolicy.countdownSeconds))]
            if effective != seconds { details["note"] = "This is a development build: auto-unlock is capped at \(effective) s." }
            // 節流只管申請單；按鈕與選單列不受影響
            if let refusal = throttle.refusal(at: uptime) {
                finish(id: request.id, command: command, ok: false, dryRun: request.dryRun,
                       message: (request.dryRun ? "Would not start: " : "Did not start: ") + refusal.message, details: details)
                return
            }
            if request.dryRun {
                if let blocker = model.startBlocker(for: mode) {
                    finish(id: request.id, command: command, ok: false, dryRun: true,
                           message: "Would not start: \(Self.describe(blocker))", details: details)
                } else {
                    finish(id: request.id, command: command, ok: true, dryRun: true,
                           message: "Would start \(agentMode.rawValue) after a \(Int(SessionPolicy.countdownSeconds)) s countdown and unlock \(effective) s later.",
                           details: details)
                }
                return
            }
            let outcome = model.start(mode, seconds: request.seconds, presentUI: false)
            if outcome == .started {
                throttle.noteStart(at: uptime)
                saveThrottle()
                finish(id: request.id, command: command, ok: true, dryRun: false,
                       message: "Countdown started; \(agentMode.rawValue) locks in \(Int(SessionPolicy.countdownSeconds)) s and unlocks \(effective) s later. Check status to confirm it reached \"cleaning\".",
                       details: details)
            } else {
                finish(id: request.id, command: command, ok: false, dryRun: false,
                       message: "Did not start: \(Self.describe(outcome))", details: details)
            }

        case .stop:
            let phase = model.state.phase
            if request.dryRun {
                let text: String
                switch phase {
                case .idle: text = "Nothing to stop; Fushi is idle."
                case .countdown: text = "Would cancel the countdown."
                case .cleaning: text = "Would end cleaning and unlock."
                }
                finish(id: request.id, command: command, ok: true, dryRun: true, message: text)
                return
            }
            if selftestRunning {
                deferredStops.append(request)
                Diagnostics.log("指令入口：自我檢查進行中，stop 等它結束後執行")
                return
            }
            endingByRequest = true
            defer { endingByRequest = false }
            switch phase {
            case .idle:
                finish(id: request.id, command: command, ok: true, dryRun: false, message: "Already idle; nothing was locked.")
            case .countdown:
                model.cancelCountdown()
                finish(id: request.id, command: command, ok: model.state.isIdle, dryRun: false, message: "Countdown cancelled.")
            case .cleaning:
                model.confirmEnd()
                finish(id: request.id, command: command, ok: model.state.isIdle, dryRun: false, message: "Cleaning ended; everything is unlocked.")
            }

        case .setDuration:
            guard let seconds = request.seconds else { return }
            let before = model.durationSeconds
            let details = ["before": String(before), "after": String(seconds)]
            if request.dryRun {
                finish(id: request.id, command: command, ok: true, dryRun: true,
                       message: "Would change the auto-unlock time from \(before) s to \(seconds) s.", details: details)
                return
            }
            model.durationSeconds = seconds
            finish(id: request.id, command: command, ok: model.durationSeconds == seconds, dryRun: false,
                   message: "Auto-unlock time changed from \(before) s to \(seconds) s (applies to the next cleaning).", details: details)

        case .selftest:
            guard !selftestRunning else {
                finish(id: request.id, command: command, ok: false, dryRun: false, message: "Another self-test is still running.")
                return
            }
            selftestRunning = true
            selftest(model: model, includeEscape: request.escape) { [weak self] ok, message, details in
                guard let self else { return }
                self.selftestRunning = false
                self.finish(id: request.id, command: command, ok: ok, dryRun: false, message: message, details: details)
                // 自我檢查期間被延後的 stop，現在執行 (自我檢查最多約 5 秒)
                let stops = self.deferredStops
                self.deferredStops.removeAll()
                for stop in stops { self.handle(stop) }
            }
        }
    }

    // MARK: 自我檢查

    /// 清潔中確認各道鎖真的在運作；鍵盤鎖生效時送出 F19 假按鍵確認「鎖得住」，需要時再確認「長按 Esc 解得開」。
    /// 假按鍵只在確定會被拂拭自己吃掉時才送 (判斷在 `AgentSelftestGate`)，否則回報無法自動測，不送任何按鍵。
    /// 限制：分辨內建觸控板／外接滑鼠／觸控螢幕靠實體裝置的訊號，程式假造不出來，所以觸控板只回報攔截是否在運作。
    private func selftest(model: AppModel, includeEscape: Bool,
                          completion: @escaping (Bool, String, [String: String]) -> Void) {
        guard model.state.isCleaning, let mode = model.state.activeMode else {
            completion(false, "Self-test only works while cleaning. Start a mode first and wait for the countdown.", [:])
            return
        }
        let probe = model.lockProbe
        model.permissions.refresh()
        // 把關用的資料每次都重新取 (不是只在一開始取一次)：送出按鍵前的那一刻，鎖必須還在
        let makeGate: () -> AgentSelftestGate? = { [weak model] in
            guard let model, model.state.isCleaning, model.state.activeMode == mode else { return nil }
            let now = model.lockProbe
            return AgentSelftestGate(locksKeyboard: mode.locksKeyboard,
                                     keyboardTapActive: now.keyboardTapActive,
                                     isScreenOnly: mode == .screenB,
                                     blackScreenIsFrontmost: now.blackScreenIsFrontmost,
                                     accessibility: model.permissions.accessibility,
                                     remainingSeconds: model.state.remainingSeconds(at: Date()) ?? 0)
        }
        guard let gate = makeGate() else {
            completion(false, "Cleaning ended before the self-test could run.", [:])
            return
        }
        var details: [String: String] = ["mode": mode.agentMode.rawValue]
        var problems: [String] = []
        if mode.usesBlackScreen {
            details["blackScreenShown"] = String(probe.blackScreenShown)
            if !probe.blackScreenShown { problems.append("the black screen is not showing") }
        }
        if mode.locksKeyboard {
            details["keyboardTapActive"] = String(probe.keyboardTapActive)
            if !probe.keyboardTapActive { problems.append("the keyboard lock is not active") }
        }
        if mode.locksTrackpad {
            details["pointerTapActive"] = String(probe.pointerTapActive)
            details["trackpadNote"] = "Blocking of the physical built-in trackpad cannot be verified by software; test it by hand."
            if !probe.pointerTapActive { problems.append("the trackpad lock is not active") }
        }

        let finish: () -> Void = {
            if problems.isEmpty {
                completion(true, includeEscape ? "Self-test passed, and holding Esc ended cleaning." : "Self-test passed.", details)
            } else {
                let text = problems.joined(separator: "; ")
                completion(false, "Self-test failed: " + text + (text.hasSuffix(".") ? "" : "."), details)
            }
        }
        // 前面的檢查已經有問題：鎖可能沒生效，這時不送任何假按鍵
        guard problems.isEmpty else { finish(); return }

        let escapeStep: () -> Void = { [weak self, weak model] in
            guard includeEscape else { finish(); return }
            // 送出前的最後一刻重新判斷：前一步 (F19) 之後隔了 0.4 秒，這段時間清潔可能已經被結束、鎖已經拆掉
            guard let current = makeGate() else {
                details["escapeTest"] = "not sent"
                problems.append("the Esc test was not run: cleaning ended before Esc could be sent")
                finish()
                return
            }
            if let refusal = current.escapeRefusal {
                details["escapeTest"] = "not sent"
                problems.append("the Esc test was not run: " + refusal)
                finish()
                return
            }
            // 送出「按住 Esc」，超過 3 秒後確認清潔是被這個 Esc 結束的，再送出放開
            let sentAt = ProcessInfo.processInfo.systemUptime
            self?.escapeTestRunning = true
            Self.postKey(UInt16(EscapeKey.keyCode), down: true)
            let wait = SessionPolicy.overlayEscapeSeconds + 0.7
            DispatchQueue.main.asyncAfter(deadline: .now() + wait) {
                Self.postKey(UInt16(EscapeKey.keyCode), down: false)
                self?.escapeTestRunning = false
                let idle = (model?.state.isIdle ?? false) && model?.state.lastEnd == .userConfirmed
                // 必須是按住接近 3 秒之後才結束的；更早結束代表是別的原因 (另一張 stop、使用者自己結束)
                let byEscape = AgentSelftestGate.escapeCausedEnd(sentAt: sentAt, endedAt: self?.lastIdleAt,
                                                                 holdSeconds: SessionPolicy.emergencyEscapeSeconds)
                let ended = idle && byEscape
                details["escapeHoldEndedCleaning"] = String(ended)
                if idle && !byEscape {
                    problems.append("cleaning ended for another reason before Esc had been held for 3 s, so the Esc test is inconclusive")
                } else if !ended {
                    problems.append("holding Esc did not end cleaning")
                }
                finish()
            }
        }
        guard gate.canSendProbeKey else { escapeStep(); return }
        let before = probe.keysBlocked
        Self.postKey(Self.selftestKeyCode, down: true)
        Self.postKey(Self.selftestKeyCode, down: false)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak model] in
            let blocked = (model?.lockProbe.keysBlocked ?? before) - before
            // 送了按下與放開共 2 個假事件；同一時間使用者按到的鍵也會算進去，所以可能大於 2
            details["keyEventsBlockedDuringTest"] = String(blocked)
            details["keyEventsExpectedAtLeast"] = "2"
            if blocked < 2 {
                problems.append("a synthetic key press was not blocked")
                finish()   // 鍵盤鎖沒擋下假按鍵：不再送 Esc
                return
            }
            escapeStep()
        }
    }

    /// 自我檢查用的假按鍵：F19 (按鍵代碼 80)
    private static let selftestKeyCode: UInt16 = 80

    private static func postKey(_ code: UInt16, down: Bool) {
        CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down)?.post(tap: .cghidEventTap)
    }

    private static func describe(_ outcome: AppModel.StartOutcome) -> String {
        switch outcome {
        case .started: return "started."
        case .busy: return "Fushi is already counting down or cleaning. Use stop first."
        case .needsPermission: return "Accessibility permission is not granted. Turn on Fushi in System Settings › Privacy & Security › Accessibility."
        case .blocked(let reason): return reason
        }
    }

    private func finish(id: String, command: String, ok: Bool, dryRun: Bool, message: String, details: [String: String] = [:]) {
        guard started else { return }   // 入口已停用：不再寫任何檔案
        let result = AgentResult(id: id, command: command, ok: ok, dryRun: dryRun, message: message,
                                 details: details, status: currentStatus(), finishedAt: Date())
        write(result, to: AgentPaths.results.appendingPathComponent(id + ".json"))
        writeStatusNow()
        Diagnostics.log("指令入口：\(command)\(dryRun ? " (只檢查)" : "") → \(ok ? "成功" : "退回")")
        AgentInbox.pruneResults(in: AgentPaths.results)
    }
}
