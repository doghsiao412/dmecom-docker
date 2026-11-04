#!/bin/bash
# Stop and remove the DMECOM transcript helper. Transcripts already on the NAS are kept.
launchctl bootout "gui/$(id -u)/com.dmecom.transcriber" 2>/dev/null || true
rm -f "$HOME/Library/LaunchAgents/com.dmecom.transcriber.plist"
rm -rf "$HOME/Library/Application Support/dmecom-transcriber"
echo "小幫手已移除。NAS 上的逐字稿不受影響；執行記錄留在 ~/Library/Logs/dmecom-transcriber.log。"
