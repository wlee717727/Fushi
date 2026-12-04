import Foundation

// fushi-cli：給 AI agent 與腳本用的指令入口，包在 Fushi.app/Contents/Helpers/ 裡。
//
// 它只做兩件事：把申請單 (JSON) 放進收件匣、讀 App 寫出來的狀態與結果。
// 鎖定、解鎖全部由 App 自己執行，走和按按鈕相同的路 (3 秒倒數、權限檢查、自動解鎖)。
// 輸出一律是 JSON，方便程式讀取。結束代碼：0 成功、1 被退回、2 等不到回覆、3 Fushi 沒有在收件、64 用法錯誤。

let usage = """
fushi-cli — control Fushi (the cleaning lock) from a script or an AI agent.

Usage:
  fushi-cli status                     Show what Fushi is doing: phase, mode, time left, permissions.
  fushi-cli start <mode> [--seconds N] Start a mode after the usual 3 s countdown.
                                       Modes: screen, keyboard, keyboard-only, trackpad, all
                                       --seconds N  auto-unlock after N s for this run
                                                    (30-600, a multiple of 10)
  fushi-cli stop                       Cancel the countdown or end cleaning and unlock.
  fushi-cli set-duration <seconds>     Change the default auto-unlock time (30-600, a multiple of 10).
  fushi-cli selftest [--escape]        While cleaning: check that the locks are really active. With the
                                       keyboard locked, Fushi sends itself a harmless synthetic key (F19)
                                       and confirms it was blocked. --escape also confirms that holding
                                       Esc for 3 s ends cleaning (this ends the cleaning). Synthetic keys
                                       are sent only when Fushi is certain to swallow them itself.
  fushi-cli wait <phase> [--timeout N] Wait until the phase is idle, countdown or cleaning (default 15 s).
  fushi-cli launch                     Open Fushi if it is not running (does not start cleaning).
  fushi-cli paths                      Show where requests, results and status are kept.
  fushi-cli help                       Show this text.

Options:
  --dry-run      Check a start, stop or set-duration request without doing anything.
  --timeout N    Seconds to wait for Fushi's answer (default 10).

Safety: a request cannot weaken any safeguard. Starting goes through the same countdown and
checks as the buttons; nothing here can disable the Esc exit, skip the countdown, or extend the
10-minute limit. Holding Esc for 3 s always ends cleaning. After you end cleaning by hand,
requests cannot start it again for 60 s, and requests may start at most 10 times per 10 minutes.
Turn this entry off with: defaults write com.wlee717727.Fushi agent.enabled -bool NO

Output is JSON. Exit codes: 0 ok, 1 refused, 2 no answer, 3 Fushi is not listening, 64 usage error.
"""

func emit(_ object: [String: Any]) {
    if let data = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]),
       let text = String(data: data, encoding: .utf8) {
        print(text)
    }
}

func fail(_ message: String, code: Int32) -> Never {
    emit(["ok": false, "message": message])
    exit(code)
}

let notListening = "Fushi is not running, or its command-line entry is turned off (agent.enabled). Nothing was sent. Use: fushi-cli launch"

/// 有沒有一份拂拭正在收件 (看它握著的鎖檔，不看程序編號)
func isListening() -> Bool {
    AgentInbox.isSomeoneListening(lockFile: AgentPaths.lock)
}

func readStatusFile() -> AgentStatus? {
    guard let data = try? Data(contentsOf: AgentPaths.status) else { return nil }
    return try? AgentJSON.decoder.decode(AgentStatus.self, from: data)
}

/// 狀態加上「現在算出來」的欄位 (是否在收件、剩餘秒數)
func statusObject(_ status: AgentStatus?, listening: Bool) -> [String: Any] {
    guard let status, let data = try? AgentJSON.encoder.encode(status),
          var object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
        return ["running": listening, "phase": listening ? "unknown" : "not-running",
                "message": "No status yet. Open Fushi once (fushi-cli launch)."]
    }
    object["running"] = listening
    if !listening {
        object["phase"] = "not-running"
        object["mode"] = NSNull()
        object.removeValue(forKey: "deadline")
        object.removeValue(forKey: "countdownEndsAt")
        object["message"] = "Fushi is not running, or its command-line entry is turned off. Other fields are from the last time it ran."
    } else {
        let now = Date()
        if let deadline = status.deadline { object["unlocksInSeconds"] = max(0, Int(deadline.timeIntervalSince(now).rounded(.up))) }
        if let ends = status.countdownEndsAt { object["locksInSeconds"] = max(0, Int(ends.timeIntervalSince(now).rounded(.up))) }
    }
    return object
}

/// 送出一張申請單並等回覆。回傳 nil 代表等不到 (申請單已撤回或可能已被收走)。
func send(_ request: AgentRequest, timeout: TimeInterval) -> (data: Data?, withdrawn: Bool) {
    let fm = FileManager.default
    guard AgentInbox.isOwnDirectory(AgentPaths.inbox) else {
        fail("Fushi's inbox folder is missing or is not a plain folder of yours.", code: 1)
    }
    guard let payload = try? AgentJSON.encoder.encode(request) else { fail("Could not encode the request.", code: 1) }
    // 先寫成暫存檔再改名：App 只看 .json，不會讀到寫一半的檔案
    let temporary = AgentPaths.inbox.appendingPathComponent(request.id + ".tmp")
    let final = AgentPaths.inbox.appendingPathComponent(request.id + ".json")
    do {
        try payload.write(to: temporary)
        try fm.moveItem(at: temporary, to: final)
    } catch {
        try? fm.removeItem(at: temporary)
        fail("Could not write the request: \(error.localizedDescription)", code: 1)
    }
    let deadline = Date().addingTimeInterval(timeout)
    let resultURL = AgentPaths.results.appendingPathComponent(request.id + ".json")
    while Date() < deadline {
        if let data = try? Data(contentsOf: resultURL), !data.isEmpty { return (data, false) }
        usleep(50_000)
    }
    // 沒等到：把還沒被收走的申請單撤回。檔案已經不在，代表 App 可能剛好收走了
    let withdrawn = unlink(final.path) == 0
    return (nil, withdrawn)
}

func newRequest(_ command: String) -> AgentRequest {
    AgentRequest(version: AgentLimits.protocolVersion, id: UUID().uuidString.lowercased(), command: command,
                 mode: nil, seconds: nil, dryRun: nil, escape: nil, createdAt: Date())
}

/// 這個執行檔自己的真實路徑 (透過 PATH 或捷徑執行時也正確)
func executableURL() -> URL {
    var size = UInt32(0)
    _NSGetExecutablePath(nil, &size)
    var buffer = [CChar](repeating: 0, count: Int(size))
    guard _NSGetExecutablePath(&buffer, &size) == 0 else { return URL(fileURLWithPath: CommandLine.arguments[0]) }
    return URL(fileURLWithPath: String(cString: buffer)).resolvingSymlinksInPath()
}

// MARK: 參數

var arguments = Array(CommandLine.arguments.dropFirst())

func takeFlag(_ name: String) -> Bool {
    guard let index = arguments.firstIndex(of: name) else { return false }
    arguments.remove(at: index)
    return true
}

func takeValue(_ name: String) -> Int? {
    guard let index = arguments.firstIndex(of: name) else { return nil }
    guard index + 1 < arguments.count, let value = Int(arguments[index + 1]) else {
        fail("\(name) needs a whole number.", code: 64)
    }
    arguments.removeSubrange(index...(index + 1))
    return value
}

let dryRun = takeFlag("--dry-run")
let escape = takeFlag("--escape")
let timeoutOption = takeValue("--timeout")
let secondsOption = takeValue("--seconds")
if let timeoutOption, !(1...600).contains(timeoutOption) { fail("--timeout must be between 1 and 600.", code: 64) }

guard let commandName = arguments.first else {
    print(usage)
    exit(64)
}
arguments.removeFirst()

/// 這個指令不接受的選項與多餘的參數，一律明講，不安靜忽略
func rejectExtras(allowDryRun: Bool = false, allowSeconds: Bool = false, allowEscape: Bool = false, allowTimeout: Bool = true) {
    if !arguments.isEmpty { fail("Unexpected argument \"\(arguments[0])\". Run: fushi-cli help", code: 64) }
    if dryRun && !allowDryRun { fail("--dry-run does not apply to \(commandName).", code: 64) }
    if secondsOption != nil && !allowSeconds { fail("--seconds only applies to start.", code: 64) }
    if escape && !allowEscape { fail("--escape only applies to selftest.", code: 64) }
    if timeoutOption != nil && !allowTimeout { fail("--timeout does not apply to \(commandName).", code: 64) }
}

// MARK: 不需要送申請單的指令

switch commandName {
case "help", "--help", "-h":
    print(usage)
    exit(0)

case "paths":
    rejectExtras(allowTimeout: false)
    emit(["root": AgentPaths.root.path, "inbox": AgentPaths.inbox.path,
          "results": AgentPaths.results.path, "status": AgentPaths.status.path])
    exit(0)

case "status":
    rejectExtras()
    guard isListening() else {
        emit(statusObject(readStatusFile(), listening: false))
        exit(3)
    }
    // 寫不進收件匣 (例如在沙箱裡執行的 AI agent)：退回讀狀態檔，status 永遠查得到
    guard AgentInbox.isOwnDirectory(AgentPaths.inbox), access(AgentPaths.inbox.path, W_OK) == 0 else {
        var object = statusObject(readStatusFile(), listening: true)
        object["message"] = "Cannot write to Fushi's inbox from here, so this is the last status Fushi wrote; permission fields may not be current."
        emit(object)
        exit(0)
    }
    // 向 App 要即時狀態 (權限、安全輸入、外接滑鼠都是現在的值)；等不到才退回讀狀態檔
    let answer = send(newRequest("status"), timeout: TimeInterval(timeoutOption ?? 3))
    if let data = answer.data, let result = try? AgentJSON.decoder.decode(AgentResult.self, from: data) {
        emit(statusObject(result.status, listening: true))
    } else {
        var object = statusObject(readStatusFile(), listening: true)
        object["message"] = "Fushi did not answer in time; this is the last status it wrote."
        emit(object)
    }
    exit(0)

case "launch":
    rejectExtras()
    if isListening() {
        emit(["ok": true, "message": "Fushi is already running."])
        exit(0)
    }
    // CLI 在 Fushi.app/Contents/Helpers/ 裡：往上三層就是 App 本身
    let bundle = executableURL().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    guard bundle.pathExtension == "app" else {
        fail("fushi-cli is not inside Fushi.app, so it cannot find the app to open.", code: 1)
    }
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
    // -FushiRelaunched YES：這次打開不要觸發「打開時直接開始上次的模式」
    process.arguments = ["-g", bundle.path, "--args", "-FushiRelaunched", "YES"]
    do { try process.run() } catch { fail("Could not open Fushi: \(error.localizedDescription)", code: 1) }
    process.waitUntilExit()
    let deadline = Date().addingTimeInterval(TimeInterval(timeoutOption ?? 10))
    while Date() < deadline {
        if isListening() {
            emit(["ok": true, "message": "Fushi is running."])
            exit(0)
        }
        usleep(100_000)
    }
    fail("Fushi did not start listening in time. It may be turned off with agent.enabled, or macOS may be asking you to allow the app.", code: 2)

case "wait":
    guard let phase = arguments.first, ["idle", "countdown", "cleaning"].contains(phase) else {
        fail("wait needs a phase: idle, countdown or cleaning.", code: 64)
    }
    arguments.removeFirst()
    rejectExtras()
    let deadline = Date().addingTimeInterval(TimeInterval(timeoutOption ?? 15))
    while true {
        guard isListening() else { fail(notListening, code: 3) }
        let status = readStatusFile()
        if status?.phase == phase {
            var object = statusObject(status, listening: true)
            object["ok"] = true
            emit(object)
            exit(0)
        }
        if Date() >= deadline {
            var object = statusObject(status, listening: true)
            object["ok"] = false
            object["message"] = "Timed out waiting for phase \"\(phase)\"."
            emit(object)
            exit(2)
        }
        usleep(100_000)
    }

default:
    break
}

// MARK: 要送申請單的指令

var request = newRequest(commandName)
request.dryRun = dryRun ? true : nil
switch commandName {
case "start":
    guard let mode = arguments.first else { fail("start needs a mode: \(AgentMode.allCases.map(\.rawValue).joined(separator: ", ")).", code: 64) }
    arguments.removeFirst()
    rejectExtras(allowDryRun: true, allowSeconds: true)
    request.mode = mode
    request.seconds = secondsOption
case "set-duration":
    guard let text = arguments.first, let seconds = Int(text) else { fail("set-duration needs seconds, for example: fushi-cli set-duration 300", code: 64) }
    arguments.removeFirst()
    rejectExtras(allowDryRun: true)
    request.seconds = seconds
case "selftest":
    rejectExtras(allowEscape: true)
    request.escape = escape ? true : nil
case "stop":
    rejectExtras(allowDryRun: true)
default:
    fail("Unknown command \"\(commandName)\". Run: fushi-cli help", code: 64)
}

// 先在這裡檢查一次，格式不對就不送
if case .failure(let error) = request.validate(now: Date()) { fail(error.message, code: 64) }

guard isListening() else { fail(notListening, code: 3) }

// selftest --escape 要等 4 秒多，預設等久一點
let defaultTimeout = (commandName == "selftest" && escape) ? 15 : 10
let answer = send(request, timeout: TimeInterval(timeoutOption ?? defaultTimeout))
if let data = answer.data, let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
    emit(object)
    exit((object["ok"] as? Bool ?? false) ? 0 : 1)
}
if answer.withdrawn {
    fail("Fushi did not answer in time. The request was withdrawn and will not run.", code: 2)
}
fail("Fushi did not answer in time, but it may have picked the request up. Check with: fushi-cli status", code: 2)
