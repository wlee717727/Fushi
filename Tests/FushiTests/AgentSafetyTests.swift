import XCTest

/// 指令入口的安全邏輯：節流、假按鍵把關、收件匣的檔案處理、模式對應。
final class AgentSafetyTests: XCTestCase {

    // MARK: 節流

    func testCooldownAfterTheUserEndsByHand() {
        var throttle = AgentStartThrottle()
        XCTAssertNil(throttle.refusal(at: 1000), "一開始可以開始")
        throttle.noteManualEnd(at: 1000)
        XCTAssertEqual(throttle.refusal(at: 1000), .coolingDown(secondsLeft: 60))
        XCTAssertEqual(throttle.refusal(at: 1030.5), .coolingDown(secondsLeft: 30))
        XCTAssertEqual(throttle.refusal(at: 1059.9), .coolingDown(secondsLeft: 1))
        XCTAssertNil(throttle.refusal(at: 1060), "滿 60 秒就可以")
    }

    /// 最壞的情況：「一解鎖就再上鎖」的迴圈。使用者每解一次，至少換到 60 秒可以用電腦
    func testRelockLoopIsBroken() {
        var throttle = AgentStartThrottle()
        var now: TimeInterval = 0
        var started = 0
        for _ in 0..<600 {                      // 惡意程式每秒試一次，試 10 分鐘
            if throttle.refusal(at: now) == nil {
                throttle.noteStart(at: now)
                started += 1
                throttle.noteManualEnd(at: now + 6)   // 使用者倒數 3 秒後長按 Esc 3 秒解開
            }
            now += 1
        }
        XCTAssertLessThanOrEqual(started, 10, "10 分鐘內最多開始 10 次")
        XCTAssertLessThanOrEqual(started, 600 / 60, "每次親手解開後至少有 60 秒")
    }

    func testAtMostTenStartsPerTenMinutes() {
        var throttle = AgentStartThrottle()
        for i in 0..<AgentStartThrottle.maxStartsPerWindow {
            XCTAssertNil(throttle.refusal(at: TimeInterval(i)))
            throttle.noteStart(at: TimeInterval(i))
        }
        XCTAssertEqual(throttle.refusal(at: 10), .tooManyStarts(secondsLeft: 590))
        XCTAssertNotNil(throttle.refusal(at: 599))
        XCTAssertNil(throttle.refusal(at: 600), "最早那一次滿 10 分鐘後就有名額")
    }

    /// 由申請單自己結束 (stop、selftest --escape) 不會記成「親手結束」，正常的自動測試流程不受影響
    func testStartsWithoutManualEndAreNotCooledDown() {
        var throttle = AgentStartThrottle()
        throttle.noteStart(at: 0)
        XCTAssertNil(throttle.refusal(at: 5))
        throttle.noteStart(at: 5)
        XCTAssertNil(throttle.refusal(at: 10))
    }

    /// App 重新打開後節流不歸零：從存檔還原
    func testThrottleSurvivesARelaunch() {
        // 20 秒前使用者親手結束；App 重開後 (開機秒數從別的數字開始) 還要再等 40 秒
        let restored = AgentStartThrottle(startsSecondsAgo: [], manualEndSecondsAgo: 20, now: 5000)
        XCTAssertEqual(restored.refusal(at: 5000), .coolingDown(secondsLeft: 40))
        XCTAssertNil(restored.refusal(at: 5040))
        // 次數也還原
        let busy = AgentStartThrottle(startsSecondsAgo: Array(repeating: 30, count: AgentStartThrottle.maxStartsPerWindow),
                                      manualEndSecondsAgo: nil, now: 100)
        XCTAssertEqual(busy.refusal(at: 100), .tooManyStarts(secondsLeft: 570))
    }

    /// 存檔裡不合理的時間 (未來的、太久以前的) 要丟掉，不能讓人永遠開始不了
    func testRestoredThrottleIgnoresBadTimes() {
        let future = AgentStartThrottle(startsSecondsAgo: [-3600, -1], manualEndSecondsAgo: -86_400, now: 100)
        XCTAssertNil(future.refusal(at: 100), "時間在未來 (時鐘被調過)：不算")
        XCTAssertTrue(future.starts.isEmpty)
        let old = AgentStartThrottle(startsSecondsAgo: [601, 5000], manualEndSecondsAgo: 61, now: 100)
        XCTAssertNil(old.refusal(at: 100), "已經過期的不算")
        XCTAssertNil(old.manualEndAt)
    }

    func testRefusalMessagesSayHowLong() {
        XCTAssertTrue(AgentStartThrottle.Refusal.coolingDown(secondsLeft: 42).message.contains("42"))
        XCTAssertTrue(AgentStartThrottle.Refusal.tooManyStarts(secondsLeft: 77).message.contains("77"))
    }

    // MARK: 假按鍵把關

    private func gate(locksKeyboard: Bool = false, tap: Bool = false, screenOnly: Bool = false,
                      frontmost: Bool = false, accessibility: Bool = true, remaining: Int = 30) -> AgentSelftestGate {
        AgentSelftestGate(locksKeyboard: locksKeyboard, keyboardTapActive: tap, isScreenOnly: screenOnly,
                          blackScreenIsFrontmost: frontmost, accessibility: accessibility, remainingSeconds: remaining)
    }

    /// F19 假按鍵：只有鍵盤鎖真的生效才送
    func testProbeKeyOnlyWhenKeyboardLockIsActive() {
        XCTAssertTrue(gate(locksKeyboard: true, tap: true).canSendProbeKey)
        XCTAssertFalse(gate(locksKeyboard: true, tap: false).canSendProbeKey, "鎖沒生效：不送，否則會打進前景 App")
        XCTAssertFalse(gate(locksKeyboard: false, tap: false, screenOnly: true, frontmost: true).canSendProbeKey)
        XCTAssertFalse(gate().canSendProbeKey, "只鎖觸控板：鍵盤沒鎖，不送")
    }

    /// Esc 假按鍵：只在確定會被拂拭自己吃掉時才送
    func testEscapeTestOnlyWhenFushiWillSwallowIt() {
        XCTAssertNil(gate(locksKeyboard: true, tap: true).escapeRefusal)
        XCTAssertNotNil(gate(locksKeyboard: true, tap: false).escapeRefusal)
        XCTAssertNil(gate(screenOnly: true, frontmost: true).escapeRefusal)
        XCTAssertNotNil(gate(screenOnly: true, frontmost: false).escapeRefusal, "全黑視窗不在前景：Esc 會送到別的 App")
        XCTAssertNotNil(gate(screenOnly: true, frontmost: true, accessibility: false).escapeRefusal, "沒有權限送不出按鍵")
        XCTAssertNotNil(gate().escapeRefusal, "只鎖觸控板：鍵盤沒鎖，Esc 會送到前景 App")
    }

    /// 快到自動解鎖時間就不測 Esc，免得把「時間到」誤判成「Esc 有效」
    func testEscapeTestNeedsEnoughTimeLeft() {
        XCTAssertNotNil(gate(locksKeyboard: true, tap: true, remaining: 5).escapeRefusal)
        XCTAssertNil(gate(locksKeyboard: true, tap: true, remaining: 6).escapeRefusal)
        XCTAssertGreaterThan(Double(AgentSelftestGate.escapeTestNeedsSeconds), SessionPolicy.overlayEscapeSeconds + 0.7)
    }

    /// 清潔必須是在假 Esc 按住接近 3 秒之後才結束，才算 Esc 測試通過。
    /// (先送自我檢查、再送 stop 的兩張申請單，不能騙到一個「通過」)
    func testEscapeTestOnlyPassesWhenEscWasHeldLongEnough() {
        XCTAssertTrue(AgentSelftestGate.escapeCausedEnd(sentAt: 100, endedAt: 103.0, holdSeconds: 3))
        XCTAssertTrue(AgentSelftestGate.escapeCausedEnd(sentAt: 100, endedAt: 103.3, holdSeconds: 3), "全黑視窗那一道晚 0.3 秒")
        XCTAssertFalse(AgentSelftestGate.escapeCausedEnd(sentAt: 100, endedAt: 100.05, holdSeconds: 3), "馬上就結束：是 stop 造成的")
        XCTAssertFalse(AgentSelftestGate.escapeCausedEnd(sentAt: 100, endedAt: 101.5, holdSeconds: 3), "使用者自己提早結束")
        XCTAssertFalse(AgentSelftestGate.escapeCausedEnd(sentAt: 100, endedAt: 99, holdSeconds: 3), "送出之前就結束了")
        XCTAssertFalse(AgentSelftestGate.escapeCausedEnd(sentAt: 100, endedAt: nil, holdSeconds: 3))
    }

    // MARK: 模式對應

    func testAgentModeMappingRoundTrips() {
        for mode in AgentMode.allCases {
            XCTAssertEqual(CleaningMode(agentMode: mode).agentMode, mode, mode.rawValue)
        }
        XCTAssertEqual(CleaningMode(agentMode: .keyboard), .deckC(.keyboardAndTrackpad))
        XCTAssertEqual(CleaningMode(agentMode: .keyboardOnly), .deckC(.keyboard))
        XCTAssertEqual(CleaningMode(agentMode: .all), .all)
    }

    // MARK: 收件匣 (用暫存資料夾實際建檔測試)

    private var folder: URL!
    private var inbox: URL { folder.appendingPathComponent("inbox") }
    private var outside: URL { folder.appendingPathComponent("outside") }
    /// 掃描時假裝現在是 5 秒後，剛建立的檔案才算「已經靜止」
    private var later: Date { Date().addingTimeInterval(5) }

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("fushi-agent-tests-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: folder)
    }

    private func json(id: String, command: String = "status") -> Data {
        let request = AgentRequest(version: 1, id: id, command: command, mode: nil, seconds: nil,
                                   dryRun: nil, escape: nil, createdAt: Date())
        return try! AgentJSON.encoder.encode(request)
    }

    private func exists(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0
    }

    func testScanReadsAValidRequestAndRemovesTheFile() throws {
        let file = inbox.appendingPathComponent("good-request-0001.json")
        try json(id: "good-request-0001").write(to: file)
        let scan = AgentInbox.scan(inbox: inbox, now: later)
        guard case .request(let id, let request)? = scan.entries.first else { return XCTFail("應該讀到一張申請單") }
        XCTAssertEqual(id, "good-request-0001")
        XCTAssertEqual(request.command, "status")
        XCTAssertFalse(exists(file), "讀完就移除，不會被處理第二次")
        XCTAssertTrue(AgentInbox.scan(inbox: inbox, now: later).entries.isEmpty)
    }

    /// 剛寫入的檔案先不讀也不刪 (可能還沒寫完)，稍後再掃
    func testFreshFilesAreDeferredNotRejected() throws {
        let file = inbox.appendingPathComponent("fresh-request-0001.json")
        try json(id: "fresh-request-0001").write(to: file)
        let scan = AgentInbox.scan(inbox: inbox, now: Date())
        XCTAssertTrue(scan.entries.isEmpty)
        XCTAssertTrue(scan.needsRetry)
        XCTAssertTrue(exists(file))
    }

    /// 捷徑指向收件匣外面的檔案：不讀內容，只移除捷徑本身，外面的檔案不能被動到
    func testSymlinkIsNotFollowedAndTargetSurvives() throws {
        let secret = outside.appendingPathComponent("secret.json")
        try json(id: "symlink-attack-001").write(to: secret)
        let before = try Data(contentsOf: secret)
        let link = inbox.appendingPathComponent("symlink-attack-001.json")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: secret)
        let scan = AgentInbox.scan(inbox: inbox, now: later)
        guard case .rejected(let id, _, _)? = scan.entries.first else { return XCTFail("捷徑應該被退回") }
        XCTAssertEqual(id, "symlink-attack-001")
        XCTAssertFalse(exists(link), "捷徑本身被移除")
        XCTAssertTrue(exists(secret), "捷徑指向的檔案還在")
        XCTAssertEqual(try Data(contentsOf: secret), before, "內容也不能被改")
    }

    /// 名字像申請單的「資料夾」：不能連同裡面的東西一起刪掉
    func testDirectoryNamedLikeARequestKeepsItsContents() throws {
        let dir = inbox.appendingPathComponent("directory-trap-0001.json")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let inner = dir.appendingPathComponent("important.txt")
        try Data("keep me".utf8).write(to: inner)
        let scan = AgentInbox.scan(inbox: inbox, now: later)
        XCTAssertTrue(exists(inner), "資料夾裡的檔案不能被刪")
        if case .request? = scan.entries.first { XCTFail("資料夾不能被當成申請單") }
    }

    /// 移除不掉的東西不占名額：放 20 個「裡面有東西的資料夾」也不能讓真正的申請單排不到
    func testUnremovableItemsDoNotUseUpTheRoundLimit() throws {
        for i in 0..<AgentLimits.maxPending {
            let dir = inbox.appendingPathComponent(String(format: "aaa-blocker-%04d.json", i))
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try Data("x".utf8).write(to: dir.appendingPathComponent("keep.txt"))
        }
        try json(id: "zzz-real-request-1").write(to: inbox.appendingPathComponent("zzz-real-request-1.json"))
        let scan = AgentInbox.scan(inbox: inbox, now: later)
        XCTAssertEqual(scan.dropped, 0)
        XCTAssertEqual(scan.entries.count, 1, "只有真正的那一張被處理；資料夾不回覆")
        guard case .request(let id, _)? = scan.entries.first else { return XCTFail("真正的申請單應該被處理") }
        XCTAssertEqual(id, "zzz-real-request-1")
    }

    func testOversizedEmptyBrokenAndMismatchedFilesAreRejected() throws {
        try Data(repeating: 0x20, count: AgentLimits.maxRequestBytes + 1).write(to: inbox.appendingPathComponent("too-large-00001.json"))
        try Data().write(to: inbox.appendingPathComponent("empty-file-00001.json"))
        try Data("{not json".utf8).write(to: inbox.appendingPathComponent("broken-json-0001.json"))
        try json(id: "another-id-00001").write(to: inbox.appendingPathComponent("mismatch-id-0001.json"))
        let scan = AgentInbox.scan(inbox: inbox, now: later)
        XCTAssertEqual(scan.entries.count, 4)
        for entry in scan.entries {
            guard case .rejected = entry else { return XCTFail("四個都應該被退回：\(entry)") }
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: inbox.path).count, 0, "退回的也要移除")
    }

    /// 檔名不合規定的 (含空白、太短) 直接移除、不回覆；不是 .json 的完全不碰
    func testBadNamesAreDroppedAndOtherFilesIgnored() throws {
        try json(id: "whatever-0000001").write(to: inbox.appendingPathComponent("has space 0001.json"))
        try json(id: "whatever-0000002").write(to: inbox.appendingPathComponent("ab.json"))
        let temp = inbox.appendingPathComponent("in-progress-0001.tmp")
        try json(id: "in-progress-0001").write(to: temp)
        let scan = AgentInbox.scan(inbox: inbox, now: later)
        XCTAssertTrue(scan.entries.isEmpty)
        XCTAssertTrue(exists(temp), "還在寫的暫存檔不能動")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: inbox.path), ["in-progress-0001.tmp"])
    }

    /// 一次塞很多張：一輪只處理上限的張數，其餘直接移除、不逐一回覆 (不讓主程式忙不完)
    func testFloodIsCappedPerRound() throws {
        for i in 0..<60 {
            let id = String(format: "flood-request-%04d", i)
            try json(id: id).write(to: inbox.appendingPathComponent(id + ".json"))
        }
        let scan = AgentInbox.scan(inbox: inbox, now: later)
        XCTAssertEqual(scan.entries.count, AgentLimits.maxPending)
        XCTAssertEqual(scan.dropped, 60 - AgentLimits.maxPending)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: inbox.path).count, 0)
    }

    func testPruneOnlyTouchesResultFiles() throws {
        let results = folder.appendingPathComponent("results")
        try FileManager.default.createDirectory(at: results, withIntermediateDirectories: true)
        for i in 0..<8 {
            let url = results.appendingPathComponent(String(format: "result-file-%04d.json", i))
            try Data("{}".utf8).write(to: url)
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_000_000 + Double(i))], ofItemAtPath: url.path)
        }
        let notes = results.appendingPathComponent("my notes.txt")
        try Data("mine".utf8).write(to: notes)
        let target = outside.appendingPathComponent("victim.json")
        try Data("{}".utf8).write(to: target)
        let link = results.appendingPathComponent("linked-result-0001.json")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)

        AgentInbox.pruneResults(in: results, keep: 3)
        let left = try FileManager.default.contentsOfDirectory(atPath: results.path).sorted()
        XCTAssertEqual(left, ["linked-result-0001.json", "my notes.txt",
                              "result-file-0005.json", "result-file-0006.json", "result-file-0007.json"],
                       "只刪最舊的結果檔；別的檔案與捷徑都不碰")
        XCTAssertTrue(exists(target))
    }

    func testOwnDirectoryCheckRejectsSymlinksAndFiles() throws {
        XCTAssertTrue(AgentInbox.isOwnDirectory(inbox))
        let link = folder.appendingPathComponent("inbox-link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside)
        XCTAssertFalse(AgentInbox.isOwnDirectory(link), "資料夾被換成捷徑：整個入口要停用")
        let file = folder.appendingPathComponent("plain-file")
        try Data("x".utf8).write(to: file)
        XCTAssertFalse(AgentInbox.isOwnDirectory(file))
        XCTAssertFalse(AgentInbox.isOwnDirectory(folder.appendingPathComponent("missing")))
    }

    /// CLI 用鎖檔判斷「有沒有一份拂拭在收件」
    func testListeningIsDetectedThroughTheLockFile() throws {
        let lock = folder.appendingPathComponent("agent.lock")
        XCTAssertFalse(AgentInbox.isSomeoneListening(lockFile: lock), "沒有鎖檔：沒有在收件")
        let fd = open(lock.path, O_CREAT | O_RDWR, 0o600)
        XCTAssertGreaterThanOrEqual(fd, 0)
        XCTAssertFalse(AgentInbox.isSomeoneListening(lockFile: lock), "有鎖檔但沒人握著：沒有在收件 (例如 App 已結束)")
        XCTAssertEqual(flock(fd, LOCK_EX | LOCK_NB), 0)
        XCTAssertTrue(AgentInbox.isSomeoneListening(lockFile: lock), "有人握著鎖：正在收件")
        flock(fd, LOCK_UN)
        close(fd)
        XCTAssertFalse(AgentInbox.isSomeoneListening(lockFile: lock))
    }
}
