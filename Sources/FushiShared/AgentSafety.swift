import Foundation

/// 申請單「開始清潔」的節流 (純邏輯，時間用開機後的秒數，不受調時鐘影響)。
///
/// 為什麼需要：沒有節流的話，有 bug 的腳本 (「等到待命就再開始」的迴圈) 或惡意程式，
/// 可以在使用者每次長按 Esc 解鎖後立刻又上鎖，等於借拂拭的權限讓人沒辦法用電腦。
/// 兩條規則，只管申請單，按鈕與選單列不受影響：
/// 1. 使用者「親手」結束 (長按 Esc、按住結束按鈕、取消倒數、拔掉滑鼠) 之後 60 秒內，不接受申請單開始。
///    由申請單自己結束 (stop、selftest --escape) 的不算，正常的自動測試流程不受影響。
/// 2. 10 分鐘內，申請單最多開始 10 次。
struct AgentStartThrottle: Equatable, Sendable {
    static let cooldownAfterManualEnd: TimeInterval = 60
    static let window: TimeInterval = 600
    static let maxStartsPerWindow = 10

    private(set) var starts: [TimeInterval] = []
    private(set) var manualEndAt: TimeInterval?

    init() {}

    /// 從存檔還原 (App 重新打開後節流不歸零)。傳入的是「距離現在幾秒前」：
    /// 負數 (時間在未來，代表時鐘被調過) 與超過 10 分鐘的都丟掉。
    init(startsSecondsAgo: [TimeInterval], manualEndSecondsAgo: TimeInterval?, now: TimeInterval) {
        starts = startsSecondsAgo.filter { $0 >= 0 && $0 < Self.window }.map { now - $0 }.sorted()
        if let ago = manualEndSecondsAgo, ago >= 0, ago < Self.cooldownAfterManualEnd {
            manualEndAt = now - ago
        }
    }

    enum Refusal: Equatable, Sendable {
        case coolingDown(secondsLeft: Int)
        case tooManyStarts(secondsLeft: Int)

        var message: String {
            switch self {
            case .coolingDown(let left):
                return "The user just ended cleaning by hand, so requests cannot start it again for \(left) more s. (The buttons in Fushi still work.)"
            case .tooManyStarts(let left):
                return "Too many starts by request (limit \(AgentStartThrottle.maxStartsPerWindow) per \(Int(AgentStartThrottle.window / 60)) minutes). Try again in \(left) s."
            }
        }
    }

    /// 現在不接受申請單開始的原因；nil 代表可以
    func refusal(at now: TimeInterval) -> Refusal? {
        if let end = manualEndAt {
            let left = Self.cooldownAfterManualEnd - (now - end)
            if left > 0 { return .coolingDown(secondsLeft: Int(left.rounded(.up))) }
        }
        let recent = starts.filter { now - $0 < Self.window }
        if recent.count >= Self.maxStartsPerWindow, let oldest = recent.first {
            return .tooManyStarts(secondsLeft: max(1, Int((Self.window - (now - oldest)).rounded(.up))))
        }
        return nil
    }

    mutating func noteStart(at now: TimeInterval) {
        starts = starts.filter { now - $0 < Self.window }
        starts.append(now)
    }

    mutating func noteManualEnd(at now: TimeInterval) {
        manualEndAt = now
    }
}

/// 自我檢查能不能送出假按鍵 (純邏輯)。
///
/// 原則：假按鍵只在「確定會被拂拭自己吃掉」時才送。否則它會借拂拭的「輔助使用」權限，
/// 把按鍵送進前景的其他 App，那是按鈕做不到的事。
struct AgentSelftestGate: Equatable, Sendable {
    var locksKeyboard: Bool
    var keyboardTapActive: Bool
    /// 只有全黑畫面、沒有鎖鍵盤的模式 (螢幕清潔)
    var isScreenOnly: Bool
    /// 全黑視窗目前是前景的焦點視窗 (按鍵會送到它那裡並被吃掉)
    var blackScreenIsFrontmost: Bool
    var accessibility: Bool
    /// 距離自動解鎖還有幾秒
    var remainingSeconds: Int

    /// 測 Esc 需要的時間 (按住 3 秒多再放開) 加上緩衝；剩餘時間不夠就不測，免得把「時間到」誤判成「Esc 有效」
    static let escapeTestNeedsSeconds = 6

    /// F19 假按鍵：鍵盤鎖生效時才送
    var canSendProbeKey: Bool { locksKeyboard && keyboardTapActive }

    /// 清潔是不是「被這次的假 Esc」結束的：必須在送出 Esc 之後按住夠久 (接近 3 秒) 才結束。
    /// 太早結束代表是別的原因 (另一張 stop 申請單、使用者自己結束)，不能算 Esc 測試通過。
    static func escapeCausedEnd(sentAt: TimeInterval, endedAt: TimeInterval?, holdSeconds: TimeInterval) -> Bool {
        guard let endedAt else { return false }
        return endedAt - sentAt >= holdSeconds - 0.1
    }

    /// 不能自動測「長按 Esc」的原因；nil 代表可以測
    var escapeRefusal: String? {
        if remainingSeconds < Self.escapeTestNeedsSeconds {
            return "Less than \(Self.escapeTestNeedsSeconds) s left before auto-unlock, so an Esc test could not tell Esc from the timer. Start again with more time."
        }
        if locksKeyboard {
            return keyboardTapActive ? nil
                : "The keyboard lock is not active, so a synthetic Esc would reach other apps. Not sent."
        }
        if isScreenOnly {
            if !accessibility {
                return "Without Accessibility permission Fushi cannot send a synthetic Esc. Hold Esc by hand to test."
            }
            return blackScreenIsFrontmost ? nil
                : "The black screen is not the frontmost window right now, so a synthetic Esc would reach another app. Not sent."
        }
        return "In Trackpad Cleaning the keyboard is not locked, so a synthetic Esc would reach the frontmost app. Hold Esc by hand to test this mode."
    }
}

/// 收件匣掃描的結果
enum AgentInboxEntry: Equatable, Sendable {
    /// 讀到一張格式上解得開的申請單 (內容還沒驗證)
    case request(id: String, AgentRequest)
    /// 讀不了或格式不對，要回覆原因
    case rejected(id: String, command: String, reason: String)
}

struct AgentInboxScan: Equatable, Sendable {
    var entries: [AgentInboxEntry] = []
    /// 有剛寫入、還沒靜止的檔案，稍後要再掃一次
    var needsRetry = false
    /// 超過一輪上限、直接丟掉的張數
    var dropped = 0
}

/// 收件匣的檔案處理 (不碰 App 的任何狀態，所以可以用暫存資料夾測試)。
enum AgentInbox {
    /// 檔案寫入後要靜止多久才讀：直接寫檔 (沒有先寫暫存檔再改名) 的程式，檔案可能還沒寫完
    static let settleSeconds: TimeInterval = 0.5

    /// 是不是「真的資料夾、而且是自己的」(不是捷徑、不是別人的)
    static func isOwnDirectory(_ url: URL) -> Bool {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return false }
        return (info.st_mode & S_IFMT) == S_IFDIR && info.st_uid == getuid()
    }

    /// 掃一輪收件匣：讀出申請單並把檔案移除。一輪最多處理 `limit` 張，超過的只移除、不回覆。
    static func scan(inbox: URL, now: Date = Date(), limit: Int = AgentLimits.maxPending) -> AgentInboxScan {
        var scan = AgentInboxScan()
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: inbox.path) else { return scan }
        var processed = 0
        for name in names.filter({ $0.hasSuffix(".json") }).sorted() {
            let path = inbox.appendingPathComponent(name).path
            var info = stat()
            guard lstat(path, &info) == 0 else { continue }
            let modified = TimeInterval(info.st_mtimespec.tv_sec) + TimeInterval(info.st_mtimespec.tv_nsec) / 1_000_000_000
            if abs(now.timeIntervalSince1970 - modified) < settleSeconds {
                scan.needsRetry = true
                continue
            }
            if processed >= limit {
                remove(path)
                scan.dropped += 1
                continue
            }
            let data = readRegularFile(atPath: path, maxBytes: AgentLimits.maxRequestBytes)
            // 讀完就移除 (不管收不收)，同一張不會被處理第二次
            remove(path)
            // 移除不掉的 (例如名字像申請單、裡面有東西的資料夾)：不處理、不回覆，也不占這一輪的名額，
            // 否則放 20 個這種東西就能讓真正的申請單永遠排不到
            if lstat(path, &info) == 0 { continue }
            processed += 1

            let id = String(name.dropLast(".json".count))
            guard AgentRequest.isValidID(id) else { continue }   // 檔名不合規定：沒有地方可以回覆，直接略過
            guard let data else {
                scan.entries.append(.rejected(id: id, command: "?",
                    reason: "Request must be a regular file of at most \(AgentLimits.maxRequestBytes) bytes."))
                continue
            }
            guard let request = try? AgentJSON.decoder.decode(AgentRequest.self, from: data) else {
                scan.entries.append(.rejected(id: id, command: "?", reason: "Request is not valid JSON for this version."))
                continue
            }
            guard request.id == id else {
                scan.entries.append(.rejected(id: id, command: request.command, reason: "Request id does not match its file name."))
                continue
            }
            scan.entries.append(.request(id: id, request))
        }
        return scan
    }

    /// 只移除檔案或捷徑本身：用 unlink，不會跟著捷徑走，也不會把資料夾連同內容刪掉。
    /// (有人放了一個名字像申請單的資料夾時，只在它是空的時候移除。)
    static func remove(_ path: String) {
        if unlink(path) != 0 { _ = rmdir(path) }
    }

    /// 只讀一般檔案、不跟著捷徑走、超過大小就不讀。
    static func readRegularFile(atPath path: String, maxBytes: Int) -> Data? {
        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
              info.st_size > 0, info.st_size <= off_t(maxBytes) else { return nil }
        var buffer = [UInt8](repeating: 0, count: maxBytes)
        let count = read(fd, &buffer, maxBytes)
        guard count > 0 else { return nil }
        return Data(buffer[0..<count])
    }

    /// 整理結果資料夾：只留最近 `keep` 筆，而且只動「檔名是合法編號＋.json 的一般檔案」。
    static func pruneResults(in folder: URL, keep: Int = AgentLimits.maxResultsKept) {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else { return }
        var files: [(path: String, modified: TimeInterval)] = []
        for name in names where name.hasSuffix(".json") && AgentRequest.isValidID(String(name.dropLast(5))) {
            let path = folder.appendingPathComponent(name).path
            var info = stat()
            guard lstat(path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { continue }
            files.append((path, TimeInterval(info.st_mtimespec.tv_sec) + TimeInterval(info.st_mtimespec.tv_nsec) / 1_000_000_000))
        }
        guard files.count > keep else { return }
        for file in files.sorted(by: { $0.modified < $1.modified }).prefix(files.count - keep) {
            _ = unlink(file.path)
        }
    }

    /// 有沒有一份拂拭正握著收件的鎖 (App 與 CLI 共用的判斷)。
    /// 用鎖檔判斷比看程序編號可靠：重開機後編號被別的程式用掉、或在沙箱裡查不到別的程序，都不會誤判。
    static func isSomeoneListening(lockFile: URL) -> Bool {
        let fd = open(lockFile.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        // 用共享鎖探測：App 握著獨占鎖時一樣拿不到 (判斷正確)，而同時探測的多個 CLI 不會互相擋到
        if flock(fd, LOCK_SH | LOCK_NB) == 0 {
            flock(fd, LOCK_UN)
            return false
        }
        return errno == EWOULDBLOCK
    }
}

extension AgentPaths {
    static var lock: URL { root.appendingPathComponent("agent.lock") }
}
