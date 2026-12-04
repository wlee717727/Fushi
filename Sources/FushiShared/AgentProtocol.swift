import Foundation

/// 給 AI agent 與腳本用的指令入口 (fushi-cli) 和 App 之間的共用格式。
///
/// 做法：CLI 只把「申請單」(JSON) 放進收件匣資料夾，絕不直接操作鎖定；
/// App 自己讀取、驗證、執行 (走和按按鈕完全相同的路：3 秒倒數、權限檢查、自動解鎖都照舊)，
/// 再把結果寫到 results 資料夾。App 是唯一會動到鎖定狀態的一方。
/// 這個檔案同時編進 App、CLI 與測試，所以只用 Foundation。
enum AgentPaths {
    /// 資料夾名稱：開發版與正式版分開，互不干擾
    static var folderName: String {
        #if DEBUG
        return "Fushi Dev"
        #else
        return "Fushi"
        #endif
    }

    /// ~/Library/Application Support/Fushi：跟著每台電腦走，不放在專案資料夾或桌面
    static var root: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(folderName, isDirectory: true)
    }
    static var inbox: URL { root.appendingPathComponent("inbox", isDirectory: true) }
    static var results: URL { root.appendingPathComponent("results", isDirectory: true) }
    static var status: URL { root.appendingPathComponent("status.json") }
}

enum AgentLimits {
    static let protocolVersion = 1
    /// 一張申請單最大 4 KB (正常只有 200 位元組左右)
    static let maxRequestBytes = 4096
    /// 一次最多處理幾張，超過的直接退回
    static let maxPending = 20
    /// 申請單的有效時間：超過就作廢。避免 App 沒開時留下的舊申請單，在下次打開時突然把鍵盤鎖住
    static let maxAgeSeconds: TimeInterval = 60
    /// 時鐘誤差的容許值 (申請單的時間不能在未來太久)
    static let maxFutureSeconds: TimeInterval = 5
    /// results 資料夾只保留最近幾筆
    static let maxResultsKept = 50
    /// 自動解鎖時間的範圍，必須和 App 的 SessionPolicy 一致 (有測試守著)
    static let minimumSeconds = 30
    static let maximumSeconds = 600
    /// 秒數必須是 10 的倍數，和設定畫面的滑桿一樣 (滑桿拉不出來的值，申請單也不收)
    static let stepSeconds = 10
}

enum AgentCommand: String, CaseIterable, Sendable {
    case status
    case start
    case stop
    case setDuration = "set-duration"
    case selftest
}

/// CLI 用的模式名稱
enum AgentMode: String, CaseIterable, Sendable {
    case screen
    /// 鍵盤清潔，同時鎖住觸控板 (App 的預設)
    case keyboard
    /// 只鎖鍵盤，觸控板照常可用
    case keyboardOnly = "keyboard-only"
    case trackpad
    case all
}

/// 申請單 (CLI 寫、App 讀)。欄位都用寬鬆的型別收下來，再由 `validate` 一次檢查，
/// 這樣格式不對時可以回報清楚的原因，而不是只說「JSON 解不開」。
struct AgentRequest: Codable, Equatable, Sendable {
    var version: Int
    var id: String
    var command: String
    var mode: String?
    var seconds: Int?
    var dryRun: Bool?
    /// selftest 專用：連「長按 Esc 3 秒結束」一起測 (會結束這次清潔)
    var escape: Bool?
    var createdAt: Date

    /// 編號同時是檔名，所以只允許英數字與連字號 (不可能含 / 或 ..，寫不到別的資料夾)
    static func isValidID(_ id: String) -> Bool {
        guard (8...64).contains(id.utf8.count) else { return false }
        return id.utf8.allSatisfy { c in
            (c >= 48 && c <= 57) || (c >= 65 && c <= 90) || (c >= 97 && c <= 122) || c == 45
        }
    }
}

/// 檢查通過的申請單
struct ValidatedAgentRequest: Equatable, Sendable {
    var id: String
    var command: AgentCommand
    var mode: AgentMode?
    var seconds: Int?
    var dryRun: Bool
    var escape: Bool
}

enum AgentValidationError: Error, Equatable, Sendable {
    case unsupportedVersion(Int)
    case invalidID
    case unknownCommand(String)
    case missingMode
    case unknownMode(String)
    case missingSeconds
    case secondsOutOfRange(Int)
    case secondsNotOnStep(Int)
    case unexpectedField(String)
    case expired
    case fromTheFuture

    var message: String {
        switch self {
        case .unsupportedVersion(let v):
            return "Unsupported request version \(v); this Fushi understands version \(AgentLimits.protocolVersion)."
        case .invalidID:
            return "Invalid request id: use 8-64 letters, digits or hyphens."
        case .unknownCommand(let c):
            return "Unknown command \"\(c)\". Commands: \(AgentCommand.allCases.map(\.rawValue).joined(separator: ", "))."
        case .missingMode:
            return "start needs a mode: \(AgentMode.allCases.map(\.rawValue).joined(separator: ", "))."
        case .unknownMode(let m):
            return "Unknown mode \"\(m)\". Modes: \(AgentMode.allCases.map(\.rawValue).joined(separator: ", "))."
        case .missingSeconds:
            return "set-duration needs seconds (\(AgentLimits.minimumSeconds)-\(AgentLimits.maximumSeconds))."
        case .secondsOutOfRange(let s):
            return "seconds \(s) is out of range; allowed: \(AgentLimits.minimumSeconds)-\(AgentLimits.maximumSeconds). The 10-minute limit cannot be extended."
        case .secondsNotOnStep(let s):
            return "seconds \(s) must be a multiple of \(AgentLimits.stepSeconds), like the slider in Settings."
        case .unexpectedField(let f):
            return "Field \"\(f)\" is not allowed for this command."
        case .expired:
            return "Request expired (older than \(Int(AgentLimits.maxAgeSeconds)) s). Send it again."
        case .fromTheFuture:
            return "Request time is in the future; check the clock."
        }
    }
}

extension AgentRequest {
    /// 一項不對就整張不收，並說明原因。
    func validate(now: Date) -> Result<ValidatedAgentRequest, AgentValidationError> {
        guard version == AgentLimits.protocolVersion else { return .failure(.unsupportedVersion(version)) }
        guard Self.isValidID(id) else { return .failure(.invalidID) }
        guard let command = AgentCommand(rawValue: command) else { return .failure(.unknownCommand(self.command)) }
        let age = now.timeIntervalSince(createdAt)
        guard age <= AgentLimits.maxAgeSeconds else { return .failure(.expired) }
        guard age >= -AgentLimits.maxFutureSeconds else { return .failure(.fromTheFuture) }

        var parsedMode: AgentMode?
        switch command {
        case .start:
            guard let mode else { return .failure(.missingMode) }
            guard let m = AgentMode(rawValue: mode) else { return .failure(.unknownMode(mode)) }
            parsedMode = m
            if let seconds, let problem = Self.durationProblem(seconds) { return .failure(problem) }
            if escape != nil { return .failure(.unexpectedField("escape")) }
        case .setDuration:
            guard let seconds else { return .failure(.missingSeconds) }
            if let problem = Self.durationProblem(seconds) { return .failure(problem) }
            if mode != nil { return .failure(.unexpectedField("mode")) }
            if escape != nil { return .failure(.unexpectedField("escape")) }
        case .selftest:
            if mode != nil { return .failure(.unexpectedField("mode")) }
            if seconds != nil { return .failure(.unexpectedField("seconds")) }
            if dryRun == true { return .failure(.unexpectedField("dryRun")) }
        case .status, .stop:
            if mode != nil { return .failure(.unexpectedField("mode")) }
            if seconds != nil { return .failure(.unexpectedField("seconds")) }
            if escape != nil { return .failure(.unexpectedField("escape")) }
        }
        return .success(ValidatedAgentRequest(id: id, command: command, mode: parsedMode, seconds: seconds,
                                              dryRun: dryRun ?? false, escape: escape ?? false))
    }

    /// 秒數不合規定的原因；nil 代表可以用
    static func durationProblem(_ seconds: Int) -> AgentValidationError? {
        guard (AgentLimits.minimumSeconds...AgentLimits.maximumSeconds).contains(seconds) else {
            return .secondsOutOfRange(seconds)
        }
        guard seconds % AgentLimits.stepSeconds == 0 else { return .secondsNotOnStep(seconds) }
        return nil
    }
}

/// App 目前的狀態 (App 寫、CLI 讀)。不含任何按鍵內容。
struct AgentStatus: Codable, Equatable, Sendable {
    var version: Int
    var appVersion: String
    var build: String
    var pid: Int32
    var updatedAt: Date
    /// idle、countdown、cleaning
    var phase: String
    var mode: String?
    /// 倒數結束 (開始上鎖) 的時間
    var countdownEndsAt: Date?
    /// 自動解鎖的時間
    var deadline: Date?
    /// 設定裡的自動解鎖秒數 (下一次清潔用)
    var durationSeconds: Int
    /// 上一次清潔怎麼結束的
    var lastEnd: String?
    var accessibility: Bool
    var externalMouse: Bool
    var touchScreen: Bool
    var secureInput: Bool
    var blackScreen: Bool
    var controlPanelVisible: Bool
}

/// 一張申請單的處理結果 (App 寫、CLI 讀)
struct AgentResult: Codable, Equatable, Sendable {
    var id: String
    var command: String
    var ok: Bool
    var dryRun: Bool
    var message: String
    var details: [String: String]
    var status: AgentStatus
    var finishedAt: Date
}

enum AgentJSON {
    static var encoder: JSONEncoder {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        e.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return e
    }
    static var decoder: JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }
}
