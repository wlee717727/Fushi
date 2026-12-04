#!/bin/bash
# 一鍵建置：產生 Xcode 專案 → 跑測試 → 用 Release 模式編譯兩個 App → 複製到專案根目錄。
# 用法：scripts/build.sh            (完整流程)
#       scripts/build.sh --no-test  (略過測試)
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
DERIVED="$ROOT/build/DerivedData"
RUN_TESTS=1
[ "${1:-}" = "--no-test" ] && RUN_TESTS=0

echo "▶︎ 1/4 產生 Fushi.xcodeproj"
xcodegen generate --quiet

if [ "$RUN_TESTS" = 1 ]; then
    echo "▶︎ 2/4 執行單元測試 (狀態機與計時器邏輯)"
    xcodebuild -project Fushi.xcodeproj -scheme Fushi -configuration Debug \
        -derivedDataPath "$DERIVED" -destination 'platform=macOS,arch=arm64' test -quiet
else
    echo "▶︎ 2/4 略過測試"
fi

release_build() {
    for scheme in Fushi FushiProbe; do
        xcodebuild -project Fushi.xcodeproj -scheme "$scheme" -configuration Release \
            -derivedDataPath "$DERIVED" -destination 'platform=macOS,arch=arm64' build -quiet
    done
}

echo "▶︎ 3/4 Release 編譯"
release_build
# 把介面字串同步到 String Catalog；有新字串就再編譯一次，讓 App 包含最新的字串目錄
set +e
python3 "$ROOT/scripts/sync-strings.py" Release
sync_status=$?
set -e
if [ "$sync_status" = 10 ]; then
    echo "  字串目錄有更新，重新編譯一次"
    release_build
elif [ "$sync_status" != 0 ]; then
    echo "  ⚠️ 字串同步失敗 (代碼 $sync_status)"
    exit "$sync_status"
fi

echo "▶︎ 4/4 檢查簽章並複製 App 到專案根目錄"

# 檢查一個 App 的簽章：有效、已開強化執行環境、沒有 get-task-allow。不合格就停下來。
check_signing() {
    local path="$1" name="$2" flags entitlements
    codesign --verify --deep --strict "$path"
    # 只看「flags=」那一段 (整段輸出含執行檔路徑，路徑裡剛好有 runtime 字樣會誤判)。
    # 先存成變數再比對：pipefail 下直接接 grep -q 會因為管線提早關閉而誤判。
    flags="$(codesign -dv "$path" 2>&1 | sed -n 's/.*flags=[^(]*(\([^)]*\)).*/\1/p')"
    case ",$flags," in *,runtime,*) ;; *)
        echo "  ⚠️ $name 沒有開啟強化執行環境 (Hardened Runtime)，簽章旗標：${flags:-讀不到}"; exit 1 ;;
    esac
    entitlements="$(codesign -d --entitlements - "$path" 2>/dev/null)"
    case "$entitlements" in *get-task-allow*)
        echo "  ⚠️ $name 帶有 get-task-allow (允許除錯器附加)，正式版不應該有"; exit 1 ;;
    esac
}

# 先檢查編譯出來的兩個 App (FushiProbe 平常不複製出來，也一樣要檢查)，全部合格才動根目錄的 App
for app in Fushi FushiProbe; do
    check_signing "$DERIVED/Build/Products/Release/$app.app" "$app"
done
# 包在 App 裡的指令工具 (給 AI agent 用) 一定要在，而且一樣要合格
cli="$DERIVED/Build/Products/Release/Fushi.app/Contents/Helpers/fushi-cli"
if [ ! -x "$cli" ]; then
    echo "  ⚠️ Fushi.app 裡沒有 Contents/Helpers/fushi-cli"; exit 1
fi
check_signing "$cli" "fushi-cli"

# 偵測工具 FushiProbe 是開發用的，平常只編譯 (確保程式碼沒壞)、不複製出來；
# 需要量測時執行：FUSHI_COPY_PROBE=1 scripts/build.sh
apps="Fushi"
[ "${FUSHI_COPY_PROBE:-0}" = 1 ] && apps="Fushi FushiProbe"
for app in $apps; do
    src="$DERIVED/Build/Products/Release/$app.app"
    dst="$ROOT/$app.app"
    # 直接覆蓋成和新版完全一樣 (新版沒有的舊檔一併移除，簽章才不會失效)。
    # 不把舊的 .app 丟進垃圾桶：AppCleaner 之類的工具看到 .app 進垃圾桶，會把 App 的設定一起帶走。
    mkdir -p "$dst"
    rsync -a --delete "$src/" "$dst/"
    # 複製後再確認一次，確定複製過程沒有弄壞
    check_signing "$dst" "$app"
    echo "  ✅ $dst"
done
