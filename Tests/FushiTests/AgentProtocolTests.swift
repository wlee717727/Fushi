import XCTest

/// 指令入口 (fushi-cli) 的申請單驗證：一項不對就整張不收，而且沒有任何寫法能繞過安全上限。
final class AgentProtocolTests: XCTestCase {
    let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func request(_ command: String, mode: String? = nil, seconds: Int? = nil, dryRun: Bool? = nil,
                         escape: Bool? = nil, id: String = "0f8fad5b-d9cb-469f-a165-70867728950e",
                         version: Int = 1, age: TimeInterval = 1) -> AgentRequest {
        AgentRequest(version: version, id: id, command: command, mode: mode, seconds: seconds,
                     dryRun: dryRun, escape: escape, createdAt: now.addingTimeInterval(-age))
    }

    private func error(_ r: AgentRequest) -> AgentValidationError? {
        if case .failure(let e) = r.validate(now: now) { return e }
        return nil
    }

    func testValidRequests() throws {
        let start = try request("start", mode: "keyboard", seconds: 60).validate(now: now).get()
        XCTAssertEqual(start.command, .start)
        XCTAssertEqual(start.mode, .keyboard)
        XCTAssertEqual(start.seconds, 60)
        XCTAssertFalse(start.dryRun)
        XCTAssertNil(error(request("start", mode: "screen")), "不指定秒數就用設定值")
        XCTAssertNil(error(request("status")))
        XCTAssertNil(error(request("stop", dryRun: true)))
        XCTAssertNil(error(request("set-duration", seconds: 300)))
        XCTAssertTrue(try request("selftest", escape: true).validate(now: now).get().escape)
        for mode in AgentMode.allCases {
            XCTAssertNil(error(request("start", mode: mode.rawValue)), mode.rawValue)
        }
    }

    /// 最重要的一條：不管怎麼寫，都不能把自動解鎖時間拉到上限以外
    func testDurationCannotExceedLimits() {
        XCTAssertEqual(error(request("start", mode: "all", seconds: 601)), .secondsOutOfRange(601))
        XCTAssertEqual(error(request("start", mode: "all", seconds: 86_400)), .secondsOutOfRange(86_400))
        XCTAssertEqual(error(request("start", mode: "all", seconds: 29)), .secondsOutOfRange(29))
        XCTAssertEqual(error(request("start", mode: "all", seconds: 0)), .secondsOutOfRange(0))
        XCTAssertEqual(error(request("start", mode: "all", seconds: -1)), .secondsOutOfRange(-1))
        XCTAssertEqual(error(request("start", mode: "all", seconds: Int.max)), .secondsOutOfRange(Int.max))
        XCTAssertEqual(error(request("set-duration", seconds: 601)), .secondsOutOfRange(601))
        XCTAssertEqual(error(request("set-duration")), .missingSeconds)
        XCTAssertNil(error(request("start", mode: "all", seconds: 30)))
        XCTAssertNil(error(request("start", mode: "all", seconds: 600)))
    }

    /// 秒數要和設定畫面的滑桿一樣是 10 的倍數 (滑桿拉不出來的值，申請單也不收)
    func testDurationMustBeOnTheSliderStep() {
        XCTAssertEqual(AgentLimits.stepSeconds, SessionPolicy.stepSeconds)
        XCTAssertEqual(error(request("start", mode: "screen", seconds: 37)), .secondsNotOnStep(37))
        XCTAssertEqual(error(request("set-duration", seconds: 301)), .secondsNotOnStep(301))
        XCTAssertNil(error(request("set-duration", seconds: 310)))
        XCTAssertEqual(SessionPolicy.defaultSeconds % AgentLimits.stepSeconds, 0)
    }

    /// CLI 與 App 的上下限必須是同一組數字
    func testLimitsMatchSessionPolicy() {
        XCTAssertEqual(AgentLimits.minimumSeconds, SessionPolicy.minimumSeconds)
        XCTAssertEqual(AgentLimits.maximumSeconds, SessionPolicy.maximumSeconds)
        // 就算驗證漏了，狀態機自己也會夾住
        XCTAssertEqual(SessionPolicy.effectiveDuration(requested: 99_999, isDebug: false), SessionPolicy.maximumSeconds)
    }

    func testUnknownCommandAndMode() {
        XCTAssertEqual(error(request("unlock-forever")), .unknownCommand("unlock-forever"))
        XCTAssertEqual(error(request("disable-escape")), .unknownCommand("disable-escape"))
        XCTAssertEqual(error(request("start")), .missingMode)
        XCTAssertEqual(error(request("start", mode: "everything")), .unknownMode("everything"))
        XCTAssertEqual(error(request("start", mode: "Screen")), .unknownMode("Screen"), "大小寫要完全相同")
    }

    func testFieldsThatDoNotBelongAreRejected() {
        XCTAssertEqual(error(request("stop", mode: "screen")), .unexpectedField("mode"))
        XCTAssertEqual(error(request("status", seconds: 60)), .unexpectedField("seconds"))
        XCTAssertEqual(error(request("set-duration", mode: "all", seconds: 60)), .unexpectedField("mode"))
        XCTAssertEqual(error(request("start", mode: "all", escape: true)), .unexpectedField("escape"))
        XCTAssertEqual(error(request("selftest", dryRun: true)), .unexpectedField("dryRun"), "自我檢查會真的送出按鍵，沒有只檢查的版本")
    }

    /// 舊申請單一律作廢：App 沒開時留下的申請單，不能在下次打開時突然上鎖
    func testExpiredAndFutureRequests() {
        XCTAssertNil(error(request("start", mode: "keyboard", age: 59)))
        XCTAssertEqual(error(request("start", mode: "keyboard", age: 61)), .expired)
        XCTAssertEqual(error(request("start", mode: "keyboard", age: 86_400)), .expired)
        XCTAssertNil(error(request("status", age: -3)), "時鐘差幾秒可以接受")
        XCTAssertEqual(error(request("status", age: -30)), .fromTheFuture)
    }

    /// 編號同時是檔名：不能含路徑符號，否則結果檔可能被寫到別的資料夾
    func testRequestIDCannotEscapeTheFolder() {
        for bad in ["../../etc/passwd", "a/b/c/d/e/f", "..", "abc", "has space-1234", "id.with.dots-123",
                    String(repeating: "a", count: 65), "", "résumé-12345", "tab\there-1234"] {
            XCTAssertFalse(AgentRequest.isValidID(bad), bad)
            XCTAssertEqual(error(request("status", id: bad)), .invalidID, bad)
        }
        XCTAssertTrue(AgentRequest.isValidID("0f8fad5b-d9cb-469f-a165-70867728950e"))
        XCTAssertTrue(AgentRequest.isValidID("ABCDEFGH"))
    }

    func testUnsupportedVersion() {
        XCTAssertEqual(error(request("status", version: 2)), .unsupportedVersion(2))
        XCTAssertEqual(error(request("status", version: 0)), .unsupportedVersion(0))
    }

    /// CLI 寫出的 JSON，App 要讀得回來 (日期格式、選填欄位)
    func testRequestRoundTripsThroughJSON() throws {
        let original = request("start", mode: "keyboard-only", seconds: 40, dryRun: true)
        let data = try AgentJSON.encoder.encode(original)
        let decoded = try AgentJSON.decoder.decode(AgentRequest.self, from: data)
        XCTAssertEqual(decoded, original)
        XCTAssertLessThan(data.count, AgentLimits.maxRequestBytes)
        // 少了必填欄位就解不開 (App 會回報格式不對)
        let broken = Data(#"{"version":1,"command":"start"}"#.utf8)
        XCTAssertThrowsError(try AgentJSON.decoder.decode(AgentRequest.self, from: broken))
        // 多出不認得的欄位不影響
        let extra = Data(#"{"version":1,"id":"abcdefgh","command":"status","createdAt":"2027-01-15T08:00:00Z","disableEscape":true}"#.utf8)
        XCTAssertEqual(try AgentJSON.decoder.decode(AgentRequest.self, from: extra).command, "status")
    }

    func testEveryErrorHasAMessage() {
        let errors: [AgentValidationError] = [.unsupportedVersion(9), .invalidID, .unknownCommand("x"), .missingMode,
                                              .unknownMode("x"), .missingSeconds, .secondsOutOfRange(1), .secondsNotOnStep(1),
                                              .unexpectedField("x"), .expired, .fromTheFuture]
        for e in errors { XCTAssertFalse(e.message.isEmpty) }
    }
}
