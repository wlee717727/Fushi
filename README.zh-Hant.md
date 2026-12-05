<p align="center">
  <img src="Design/AppIcon-1024.png" width="128" alt="拂拭 App 圖示">
</p>

<h1 align="center">拂拭 (Fushi) — 觸控螢幕 MacBook Pro 的清潔鎖</h1>

<p align="center">
  <b>擦螢幕、擦鍵盤、擦觸控板時，不會按到任何東西。</b><br>
  專為 <b>2026 年 PROLED XDR Display 觸控螢幕 MacBook Pro (M5 Pro / M5 Max)</b> 設計 —— 第一款可以觸控的 MacBook Pro。<br>
  也支援沒有觸控螢幕的 Mac (macOS 14 Sonoma 以上)。
</p>

<p align="center">
  <a href="https://github.com/wlee717727/Fushi/actions/workflows/ci.yml"><img src="https://github.com/wlee717727/Fushi/actions/workflows/ci.yml/badge.svg" alt="CI"></a>
</p>

<p align="center">
  <a href="README.md">English</a> · 繁體中文
</p>

<p align="center">
  <img src="docs/images/main-window.png" width="560" alt="拂拭主視窗">
</p>

## 為什麼需要

觸控螢幕 MacBook Pro 擦 PROLED XDR Display 時會點到按鈕，擦鍵盤時會打字進前景的 App。拂拭會在清潔期間暫時鎖住你正在擦的部位，時間到自動解鎖。

## 四種模式

| 模式 | 會鎖住 | 怎麼結束 |
|---|---|---|
| **螢幕清潔** | 螢幕全黑，觸控螢幕點了沒反應；所有按鍵與快速鍵 (含 ⌘Tab) 也鎖住 | 長按 <kbd>Esc</kbd> 3 秒，或等時間到 |
| **鍵盤清潔** | 所有按鍵 (含亮度、音量、播放鍵)；「同時鎖住觸控板」預設打開 | 用觸控螢幕或滑鼠按住紅色按鈕 2 秒 |
| **觸控板清潔** | 內建觸控板＋所有按鍵，外接滑鼠照常 | 用觸控螢幕或外接滑鼠按住紅色按鈕 |
| **全部鎖定** | 螢幕全黑＋鍵盤＋觸控板＋觸控螢幕，只留外接滑鼠 | 動一下滑鼠按住紅色按鈕；**拔掉滑鼠立刻解鎖** |

## 設計上一定解得開

- **長按 <kbd>Esc</kbd> 3 秒**：任何模式都能結束，鍵盤鎖住時也有效，畫面會出現 3、2、1 倒數圓環。
- **時間到自動解鎖**：30 秒～10 分鐘 (預設 5 分鐘)，有不經過主程式的獨立保險計時器。
- **全部鎖定時拔掉外接滑鼠**：立刻全部解鎖。
- 拂拭當掉或被強制結束時，鎖定會一起消失；拂拭不修改任何系統設定。
- 清潔中關掉「輔助使用」權限，約 2 秒內自動解除。

全黑時碰到鍵盤或觸控板，螢幕四周的金光會緩慢呼吸，提示電腦還開著、怎麼結束；擦觸控螢幕不會觸發。

## 安裝

1. 到 [Releases](../../releases) 下載最新的 `Fushi-…-macOS-Universal.zip` 並解壓縮。
2. 把 **Fushi.app** 移到「應用程式」資料夾並打開。
   拂拭是免費開源 App，沒有經過 Apple 公證。如果 macOS 擋下來，請到 **系統設定 › 隱私權與安全性**，按 **強制打開**。
3. 所有模式都需要 **輔助使用** 權限 (系統設定 › 隱私權與安全性 › 輔助使用)：清潔時整個鍵盤 (含所有組合鍵) 都沒有作用，只有長按 <kbd>Esc</kbd> 3 秒能解鎖。

需求：macOS 14 Sonoma 以上。Apple 晶片與 Intel 通用版；實測環境為 Apple 晶片。

已知限制：游標停在密碼欄位時 (macOS 的「安全輸入」)，任何 App 都無法鎖鍵盤，拂拭會請你先離開欄位。電源鍵與 Touch ID 由硬體處理、無法鎖定，清潔時請避開。

## 給 AI agent 與腳本使用 (`fushi-cli`)

拂拭把一個小小的指令工具**包在 App 裡面**，AI agent 或腳本不用點畫面就能操作：

```bash
/Applications/Fushi.app/Contents/Helpers/fushi-cli help
```

| 指令 | 作用 |
|---|---|
| `status` | 查看拂拭現在在做什麼 (待命、倒數、清潔中；剩餘時間；權限)。只讀狀態檔，不會卡住。 |
| `start <模式> [--seconds N]` | 照常倒數 3 秒後開始 `screen` (螢幕)、`keyboard` (鍵盤＋觸控板)、`keyboard-only` (只鎖鍵盤)、`trackpad` (觸控板)、`all` (全部鎖定)。 |
| `stop` | 取消倒數，或結束清潔並解鎖。 |
| `set-duration <秒數>` | 修改預設的自動解鎖時間 (30～600，10 的倍數)。 |
| `selftest [--escape]` | 清潔中使用：確認各道鎖真的在運作 (鍵盤鎖生效時，送出無害的假按鍵 F19 確認有被擋下)；加 `--escape` 會再確認長按 Esc 3 秒能結束清潔。 |
| `wait <階段>` | 等到狀態變成 `idle`、`countdown` 或 `cleaning`。 |
| `launch` | 拂拭沒開時把它打開 (不會開始清潔)。 |

`start`、`stop`、`set-duration` 加上 `--dry-run` 就只檢查、不執行。輸出一律是 JSON；結束代碼 0 成功、1 被退回、2 等不到回覆、3 拂拭沒有在執行、64 用法錯誤。

**運作方式與安全設計**

- `fushi-cli` 不直接碰任何鎖。它只把一張 JSON 申請單放進 `~/Library/Application Support/Fushi/inbox/`；由 App 自己驗證、執行 (和按按鈕走同一條路：3 秒倒數、權限檢查、安全輸入檢查、自動解鎖)，再把結果寫到 `results/`、狀態寫到 `status.json`。
- 申請單不能削弱任何一道保險。沒有任何指令能關掉長按 Esc、略過倒數或超過 10 分鐘上限；有一項不對就整張退回並說明原因。有兩件事比按鈕多一點，但都無害：`--seconds` 可以只改這一次的自動解鎖時間 (仍是 30～600、每格 10 秒)；`selftest` 會讓拂拭自己送出假按鍵 (F19，加 `--escape` 時還有 Esc)，而且只在確定會被拂拭自己吃掉時才送 (鍵盤鎖生效，或全黑畫面在最前面)，否則回報「這一項要親手測」，不送任何按鍵。
- 超過 60 秒的申請單一律作廢，所以舊申請單不會在下次打開 App 時突然把鍵盤鎖住。只讀 4 KB 以內的一般檔案 (不跟著捷徑走)，同一張最多執行一次。
- 資料夾只有你自己的帳號能讀寫。已經用你的身分在執行的程式也能放申請單。它可以要求開始清潔，但每次都有 3 秒倒數、長按 Esc 3 秒就解開；你親手結束之後 60 秒內，申請單不能再開始，而且 10 分鐘內最多只能開始 10 次。要整個關掉：`defaults write com.wlee717727.Fushi agent.enabled -bool NO`。
- `selftest` 無法驗證實體的內建觸控板、觸控螢幕與滑鼠 (裝置來源的訊號假造不出來)，這幾項要親手測試。

**`fushi-cli` 一執行就被 macOS 停止 (用瀏覽器下載的)**

拂拭沒有經過 Apple 公證。用瀏覽器下載的 ZIP，裡面每個檔案都會被 macOS 加上「隔離標記」，從終端機執行 `fushi-cli` 會立刻被停止 (結束代碼 137，終端機只顯示 `killed`)。App 本身照樣可以用「強制打開」開啟，但這樣不一定能讓 `fushi-cli` 也能用 (尚未驗證)。自己編譯、或用 `gh release download` 下載的不受影響 (已驗證)。透過 iCloud 或隨身碟複製的如果遇到同樣情況，用同一個方法處理。

1. 先確認下載的 ZIP 檔 (不是解壓後的 App) 和 Release 說明裡的 SHA-256 一樣：
   ```bash
   shasum -a 256 ~/Downloads/Fushi-v0.5.1-macOS-Universal.zip
   ```
2. 移除整個 App 的隔離標記 (只移除 `fushi-cli` 自己的沒有用)：
   ```bash
   xattr -dr com.apple.quarantine /Applications/Fushi.app
   ```
   如果 Fushi.app 不在「應用程式」資料夾，先打好指令和一個空白，再從 Finder 把 Fushi.app 拖進終端機視窗，路徑會自動填好。

移除之後，macOS 打開這一份 App 時不會再跳出確認，所以只對從本專案 Release 頁面下載、校驗碼確認過的那一份這樣做。

## 隱私

- 只在清潔期間攔截輸入，**不記錄你按了什麼**，**不連網**。
- 診斷紀錄只存在你的 Mac 上，只有你按「拷貝診斷資訊」才會複製出來。
- 發現安全問題請私下回報，見 [SECURITY.md](SECURITY.md)。

## 語言

英文、繁體中文、簡體中文、日文、韓文、西班牙文，依系統語言自動切換 (其他語言顯示英文)，也可以在 **拂拭 › 設定 › 語言** 自己選。想幫忙加入你的語言，請看 [docs/TRANSLATING.md](docs/TRANSLATING.md)。

## 原理

- 螢幕清潔：用全黑視窗蓋住所有螢幕 (高於選單列與 Dock)。
- 鎖鍵盤：主動式 `CGEventTap` 擋下按鍵與媒體鍵事件。
- 鎖觸控板：逐一查出**每個指標事件是哪個實體裝置送的**，只擋內建觸控板，外接滑鼠與觸控螢幕照常可用。這用到 IOKit 的未公開函式；如果未來 macOS 移除它，拂拭會改成全部放行，不會把你鎖住。
- 每一種鎖都有自己的保險計時器、長按 Esc 計時與權限檢查，全部不依賴畫面執行緒。

## 從原始碼建置

需要 Xcode 與 [XcodeGen](https://github.com/yonaskolb/XcodeGen)。

```bash
scripts/build.sh
```

會產生專案、跑單元測試、建置 Release 版，並把 `Fushi.app` 複製到專案資料夾。想用 Xcode 開啟：`xcodegen generate && open Fushi.xcodeproj`。

開發者注意：
- 使用 ad-hoc 簽章；`signing/Fushi.req` 把 Release 版的簽章身分固定成 Bundle ID，重新建置後「輔助使用」權限不會失效。Release 版開啟強化執行環境 (Hardened Runtime)、不帶 `get-task-allow`，其他程式無法把程式碼塞進拂拭借用權限。
- 開發版是另一個 App (「Fushi Dev」，Bundle ID `…Fushi.debug`)，自動解鎖上限 30 秒，程式有 bug 也不會把你鎖太久。
- 開發版工具：`-FushiSnapshot <資料夾>` 可以把鎖定面板直接畫成 PNG，不必真的鎖定。

專案裡另有開發用的 **FushiProbe 偵測工具** (只監聽、不攔截)，用來量測觸控螢幕、觸控板、滑鼠在 macOS 裡的樣子，說明見 `docs/PROBE-GUIDE.md`；要產生它請執行 `FUSHI_COPY_PROBE=1 scripts/build.sh`。

## 授權

原始碼採用 [Apache License 2.0](LICENSE)：可以自由使用、修改、再發佈。

App 圖示與插畫 (`Design/` 與 `Assets.xcassets` 的圖片) **不在** Apache 授權範圍內，保留所有權利。「拂拭／Fushi」名稱代表官方版本；衍生版本請使用自己的名稱、圖示與插畫 (見 [NOTICE](NOTICE))。

拂拭是獨立專案，與 Apple Inc. 無關，也未獲得 Apple 認可或贊助。Apple、Mac、MacBook Pro、macOS、Touch ID 是 Apple Inc. 的商標。

參考了 LinearMouse (分辨事件來源裝置)、Mac Pause、KeepClean 的概念，沒有複製程式碼。

名稱出自「時時勤拂拭，勿使惹塵埃」。
