#!/bin/bash
# Set up dmecom-docker on a NAS. Asks a few questions, writes config.json and .env,
# then builds and starts the container. Run it again any time to change the answers.
#
#   ./setup.sh             ask, save and start
#   ./setup.sh --no-start  ask and save only
set -euo pipefail
cd "$(dirname "$0")"
START=1
[[ "${1:-}" == "--no-start" ]] && START=0
IMAGE=dmecom-nas:local
PORT=8766

say(){ printf '\n\033[1m%s\033[0m\n' "$*"; }
die(){ printf '\n錯誤：%s\n' "$*" >&2; exit 1; }
ask(){ # ask "question" "default" -> REPLY
  if [[ -n "${2:-}" ]]; then read -r -p "$1 [$2]：" REPLY; REPLY="${REPLY:-$2}"
  else read -r -p "$1：" REPLY; fi
}
yes_no(){ # yes_no "question" Y|N
  local hint='Y/n'; [[ "$2" == N ]] && hint='y/N'
  read -r -p "$1 ($hint)：" REPLY; REPLY="${REPLY:-$2}"; [[ "$REPLY" =~ ^[Yy] ]]
}

# --- Docker -------------------------------------------------------------
DOCKER=docker
command -v docker >/dev/null 2>&1 || DOCKER=/usr/local/bin/docker
[[ -x "$(command -v "$DOCKER" 2>/dev/null)" ]] || die "找不到 Docker。Synology 請先在套件中心安裝 Container Manager。"
SUDO=()
if ! "$DOCKER" info >/dev/null 2>&1; then
  [[ $(id -u) -eq 0 ]] && die "Docker 沒有回應，請確認 Container Manager 已啟動。"
  SUDO=(sudo); echo "需要管理員權限來執行 Docker，可能會詢問你的 NAS 密碼。"
  sudo "$DOCKER" info >/dev/null 2>&1 || die "無法以 sudo 執行 Docker。"
fi
dk(){ "${SUDO[@]}" "$DOCKER" "$@"; }
dk compose version >/dev/null 2>&1 || die "找不到 docker compose。"

say "建立程式映像（第一次需要幾分鐘）…"
dk compose build -q
# JSON is read and written with the image's Python, so the NAS needs nothing else.
py(){ dk run --rm -i --network none --entrypoint python3 "$IMAGE" -c "$@"; }

# --- Existing answers -----------------------------------------------------
env_get(){ [[ -f .env ]] && sed -n "s/^$1=//p" .env | tail -1 || true; }
# config.json is private to the container user, so read it with sudo when needed.
cfg_text(){ cat config.json 2>/dev/null || "${SUDO[@]}" cat config.json; }
CFG='{}'; [[ -f config.json ]] && CFG="$(cfg_text)"
cfg_get(){ printf '%s' "$CFG" | py 'import json,sys;print(json.load(sys.stdin).get(sys.argv[1],""))' "$1" || true; }
OLD_DATA="$(env_get DMECOM_DATA_DIR)"
OLD_MAC="$(cfg_get device_mac)"; OLD_HOST="$(cfg_get host)"
OLD_USER="$(cfg_get username)"; OLD_PASS="$(cfg_get password)"; OLD_LISTEN="$(cfg_get listen_host)"
[[ "$OLD_MAC" == 02:00:00:00:00:01 ]] && OLD_MAC=''
[[ "$OLD_USER" == YOUR_RECORDER_ACCOUNT ]] && OLD_USER='' && OLD_PASS=''
[[ -f config.json ]] && echo "已有設定，直接按 Enter 會保留括號裡的目前值。"

# --- Recording folder -----------------------------------------------------
say "1/4 錄音存放位置"
echo "錄音、索引和逐字稿都存在這個資料夾。Synology 建議先在 File Station 建一個共用資料夾。"
while true; do
  ask "資料夾完整路徑" "${OLD_DATA:-/volume1/電話錄音}"; DATA="$REPLY"
  [[ "$DATA" == /* ]] || { echo "請輸入以 / 開頭的完整路徑。"; continue; }
  [[ "$DATA" =~ [\"\'\$\`\\] ]] && { echo "路徑不能含引號、\$、\` 或反斜線。"; continue; }
  if [[ ! -d "$DATA" ]]; then
    yes_no "資料夾不存在，要建立嗎" Y || continue
    "${SUDO[@]}" mkdir -p "$DATA" || continue
  fi
  break
done
OWNER_UID="$(stat -c %u "$DATA")"; OWNER_GID="$(stat -c %g "$DATA")"
if [[ "$OWNER_UID" == 0 ]]; then OWNER_UID="$(env_get DMECOM_UID)"; OWNER_UID="${OWNER_UID:-$(id -u)}"; OWNER_GID="$(env_get DMECOM_GID)"; OWNER_GID="${OWNER_GID:-$(id -g)}"; fi
echo "容器會以 UID $OWNER_UID、GID $OWNER_GID 執行（取自資料夾擁有者）。"

# --- Recorder -------------------------------------------------------------
say "2/4 答錄機位置"
echo "輸入答錄機的 IP（可在答錄機面板或路由器的連線清單查到），或直接輸入它的 MAC。"
echo "之後答錄機換 IP 也沒關係，程式會用 MAC 在區網裡找它。"
while true; do
  ask "答錄機 IP 或 MAC" "${OLD_HOST:-$OLD_MAC}"; TARGET="${REPLY//-/:}"
  if [[ "$TARGET" =~ ^([0-9A-Fa-f]{2}:){5}[0-9A-Fa-f]{2}$ ]]; then
    MAC="${TARGET,,}"; HOST="$([[ -n "$OLD_HOST" && "$MAC" == "${OLD_MAC,,}" ]] && echo "$OLD_HOST" || true)"; break
  elif [[ "$TARGET" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]]; then
    HOST="$TARGET"
    ping -c 1 -W 2 "$HOST" >/dev/null 2>&1 || true
    MAC="$(ip neigh show "$HOST" 2>/dev/null | awk '{for(i=1;i<NF;i++) if($i=="lladdr") print $(i+1)}' | head -1)"
    if [[ -z "$MAC" ]]; then echo "找不到 $HOST。請確認答錄機已開機，而且和 NAS 在同一個區網。"; continue; fi
    echo "找到答錄機，MAC 是 $MAC。"
    if timeout 3 bash -c "exec 3<>/dev/tcp/$HOST/6066" 2>/dev/null; then echo "連接埠 6066 可以連線。"
    else echo "注意：連不到 $HOST 的 6066 連接埠，請確認這台是 DAR-A4100LS。"; yes_no "仍要使用這台嗎" N || continue; fi
    break
  else echo "格式不對，例如 192.168.1.50 或 00:11:22:33:44:55。"; fi
done

# --- Account --------------------------------------------------------------
say "3/4 答錄機帳號"
echo "和 Windows 管理程式登入答錄機用的帳號密碼相同。"
while true; do ask "帳號" "$OLD_USER"; USER_NAME="$REPLY"; [[ -n "$USER_NAME" ]] && break; done
while true; do
  if [[ -n "$OLD_PASS" && "$USER_NAME" == "$OLD_USER" ]]; then read -r -s -p "密碼（按 Enter 保留目前密碼）：" PASS; echo; PASS="${PASS:-$OLD_PASS}"
  else read -r -s -p "密碼：" PASS; echo; fi
  [[ -n "$PASS" ]] && break
done
(( ${#USER_NAME} <= 31 && ${#PASS} <= 31 )) || die "答錄機帳號和密碼最多 31 個字元。"

# --- Access ---------------------------------------------------------------
say "4/4 管理台開放範圍"
echo "管理台沒有登入畫面，能連到的人都能操作。"
echo "建議只開在 NAS 本機，再用 Tailscale Serve 或反向代理控管誰能進來。"
DEFAULT_ACCESS=Y; [[ "$OLD_LISTEN" == 0.0.0.0 ]] && DEFAULT_ACCESS=N
if yes_no "只開在 NAS 本機（127.0.0.1）" "$DEFAULT_ACCESS"; then LISTEN=127.0.0.1
else LISTEN=0.0.0.0; echo "同一區網的任何人都能開啟管理台，請確認 NAS 防火牆有限制。"; fi

# --- Save -----------------------------------------------------------------
say "儲存設定…"
mkdir -p state
NEW_JSON="$(printf '%s\n%s\n' "$PASS" "$CFG" | py '
import json,sys
password=sys.stdin.readline().rstrip("\n");old=json.loads(sys.stdin.read() or "{}")
mac,host,user,listen=sys.argv[1:5]
cfg=dict(old,device_mac=mac,port=old.get("port",6066),username=user,password=password,listen_host=listen,discovery_cache="/state/device-address.json")
if host:cfg["host"]=host
else:cfg.pop("host",None)
print(json.dumps(cfg,ensure_ascii=False,indent=2))' "$MAC" "${HOST:-}" "$USER_NAME" "$LISTEN")"
umask 077
[[ -f config.json ]] && "${SUDO[@]}" cp -p config.json config.json.bak
printf '%s\n' "$NEW_JSON" > config.json.new
printf 'DMECOM_UID=%s\nDMECOM_GID=%s\nDMECOM_DATA_DIR=%s\n' "$OWNER_UID" "$OWNER_GID" "$DATA" > .env.new
"${SUDO[@]}" chown "$OWNER_UID:$OWNER_GID" config.json.new state
chmod 600 config.json.new 2>/dev/null || "${SUDO[@]}" chmod 600 config.json.new
"${SUDO[@]}" mv config.json.new config.json; mv .env.new .env; chmod 644 .env
echo "已寫入 config.json（權限 600）與 .env。"
[[ -f config.json.bak ]] && echo "舊設定備份在 config.json.bak。"

if (( ! START )); then echo; echo "已儲存，沒有啟動。要啟動時執行：${SUDO[*]} $DOCKER compose up -d"; exit 0; fi

# --- Start ----------------------------------------------------------------
say "啟動…"
dk compose up -d
STATE=''
for _ in $(seq 1 40); do
  STATE="$(dk inspect -f '{{.State.Health.Status}}' dmecom-recorder 2>/dev/null || true)"
  [[ "$STATE" == healthy || "$STATE" == unhealthy ]] && break; sleep 3
done
[[ "$STATE" == healthy ]] || die "容器沒有正常啟動（$STATE）。用「${SUDO[*]} $DOCKER compose logs --tail 50」查看原因。"
echo "容器已啟動，正在連線答錄機…"
CONN=''
for _ in $(seq 1 20); do
  CONN="$(curl -s -m 5 "http://127.0.0.1:$PORT/api/connection" | py '
import json,sys
c=json.load(sys.stdin).get("connection",{})
print(c.get("status",""),c.get("address") or "",c.get("error") or "")' 2>/dev/null || true)"
  [[ "$CONN" == online* || "$CONN" == unavailable* ]] && break; sleep 3
done
if [[ "$CONN" == online* ]]; then echo "已連上答錄機（${CONN#online }）。第一次備份會從最新的錄音往回抓，可在管理台看進度。"
else echo "還沒連上答錄機：${CONN:-沒有回應}"; echo "請到管理台的連線狀態查看原因；帳號密碼錯了就重新執行 ./setup.sh。"; fi

say "完成"
if [[ "$LISTEN" == 127.0.0.1 ]]; then
  echo "管理台只開在 NAS 本機：http://127.0.0.1:$PORT"
  if command -v tailscale >/dev/null 2>&1; then
    echo "用 Tailscale 開放給自己的裝置："
    echo "  sudo tailscale serve --bg --tcp $PORT tcp://127.0.0.1:$PORT"
    TS_IP="$(tailscale ip -4 2>/dev/null | head -1 || true)"; [[ -n "$TS_IP" ]] && echo "之後用 http://$TS_IP:$PORT 開啟。"
  else echo "請設定 Tailscale Serve 或反向代理，把 $PORT 轉到 127.0.0.1:$PORT。"; fi
else
  for ip in $(ip -4 -o addr show scope global 2>/dev/null | awk '{split($4,a,"/");print a[1]}'); do echo "管理台：http://$ip:$PORT"; done
fi
echo "要修改設定，重新執行 ./setup.sh 即可。"
