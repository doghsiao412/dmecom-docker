#!/bin/bash
# Install the DMECOM transcript helper on this Mac.
# Usage: ./install.sh http://NAS-ADDRESS:8766 TOKEN [--build]
# Running it again updates an existing install.
set -euo pipefail
cd "$(dirname "$0")"

URL="${1:-}"; TOKEN="${2:-}"
if [[ -z "$URL" || -z "$TOKEN" ]]; then
  echo "用法：./install.sh http://NAS位址:8766 連線金鑰"
  echo "完整指令可在管理台「逐字稿」頁的「顯示安裝指令」複製。"
  exit 1
fi
if [[ "$(uname -m)" != "arm64" ]]; then echo "需要 Apple 晶片的 Mac。"; exit 1; fi
MAJOR="$(sw_vers -productVersion | cut -d. -f1)"
if (( MAJOR < 26 )); then echo "需要 macOS 26 以上，這台是 $(sw_vers -productVersion)。"; exit 1; fi

APP="$HOME/Library/Application Support/dmecom-transcriber"
PLIST="$HOME/Library/LaunchAgents/com.dmecom.transcriber.plist"
LOG="$HOME/Library/Logs/dmecom-transcriber.log"
mkdir -p "$APP" "$HOME/Library/LaunchAgents" "$HOME/Library/Logs"
launchctl bootout "gui/$(id -u)/com.dmecom.transcriber" 2>/dev/null || true

# Use the bundled or released binary; pass --build to compile from source instead
# (needs Xcode or the Command Line Tools, and downloads the FluidAudio package).
if [[ "${3:-}" == "--build" ]]; then
  echo "從原始碼編譯小幫手…"
  swift build -c release
  cp .build/release/dmecom-transcriber "$APP/dmecom-transcriber"
elif [[ -x ./dmecom-transcriber ]]; then
  cp ./dmecom-transcriber "$APP/dmecom-transcriber"
else
  echo "下載編譯好的小幫手…"
  curl -fsSL -o "$APP/dmecom-transcriber.new" "https://github.com/doghsiao412/dmecom-docker/releases/latest/download/dmecom-transcriber"
  chmod 755 "$APP/dmecom-transcriber.new" && mv "$APP/dmecom-transcriber.new" "$APP/dmecom-transcriber"
fi
xattr -c "$APP/dmecom-transcriber" 2>/dev/null || true
codesign --force --sign - "$APP/dmecom-transcriber" >/dev/null 2>&1 || true

# The token is URL-safe base64, so plain printf gives valid JSON (no Python needed).
printf '{"url": "%s", "token": "%s"}\n' "$URL" "$TOKEN" > "$APP/config.json"
chmod 600 "$APP/config.json"

echo "檢查 NAS 連線、中文語音模型和說話者模型（第一次會下載模型，請稍候）…"
"$APP/dmecom-transcriber" --check

cat > "$PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>com.dmecom.transcriber</string>
  <key>ProgramArguments</key><array><string>$APP/dmecom-transcriber</string></array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>ThrottleInterval</key><integer>30</integer>
  <key>ProcessType</key><string>Background</string>
  <key>StandardOutPath</key><string>$LOG</string>
  <key>StandardErrorPath</key><string>$LOG</string>
</dict></plist>
EOF
launchctl bootout "gui/$(id -u)/com.dmecom.transcriber" 2>/dev/null || true
launchctl bootstrap "gui/$(id -u)" "$PLIST"
echo "完成。小幫手已在背景執行，登入後會自動啟動。"
echo "執行記錄：$LOG"
echo "解除安裝：./uninstall.sh"
