#!/bin/ash
# ================================================================
# Cloudflare Tunnel + Xray (VLESS-ws-TLS) 完全版 (Alpine Linux)
# 自動：Tunnel 建立 / Xray 安裝 / OpenRC 服務化 / 生成 12 條節點連結
# 加強：xset 面板 - 支持粘貼整頁優選IP自動提取、換IP池即時輸出連結
# 加強：watchdog - 服務掉線自動拉起 / 記憶體超限自動重啟 / 日誌清理
# 執行方式: sh cf-tunnel-xray.sh
# ================================================================
set -e
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
BLUE='\033[0;34m'; CYAN='\033[0;36m'; NC='\033[0m'
log()   { echo -e "${GREEN}[INFO]${NC} $1"; }
warn()  { echo -e "${YELLOW}[WARN]${NC} $1"; }
error() { echo -e "${RED}[ERROR]${NC} $1"; exit 1; }
ask()   { printf "%b" "${BLUE}$1${NC}"; read ANSWER; }
[ "$(id -u)" -ne 0 ] && error "請以 root 執行此腳本"

# ---------- 架構偵測 ----------
ARCH=$(uname -m)
case "$ARCH" in
  x86_64)  CF_ARCH="amd64"; XARCH="64" ;;
  aarch64) CF_ARCH="arm64"; XARCH="arm64-v8a" ;;
  *) error "不支援的架構: $ARCH" ;;
esac

echo -e "${CYAN}========================================${NC}"
echo -e "${CYAN}  CF Tunnel + Xray 完全版 (Alpine)      ${NC}"
echo -e "${CYAN}  架構: $ARCH                            ${NC}"
echo -e "${CYAN}========================================${NC}"
echo ""

# ---------- 互動輸入 ----------
ask "請輸入 Tunnel 名稱 (預設 my-tunnel): "
TUNNEL_NAME=${ANSWER:-my-tunnel}
ask "請輸入對外網域 (例如 app.yourdomain.com): "
PUBLIC_HOSTNAME="$ANSWER"
[ -z "$PUBLIC_HOSTNAME" ] && error "網域不可為空"
ask "請輸入 VLESS 端口名稱/備註 (預設 CF-VLESS): "
REMARK=${ANSWER:-CF-VLESS}
ask "選擇 Tunnel 協議 (1=h2mux推薦 2=quic 3=auto): "
case "$ANSWER" in
  2) PROTOCOL="quic";;
  3) PROTOCOL="auto";;
  *) PROTOCOL="h2mux";;
esac

echo ""
log "設定摘要：Tunnel=$TUNNEL_NAME | 網域=$PUBLIC_HOSTNAME | 備註=$REMARK | 協議=$PROTOCOL"
ask "確認開始安裝？ (y/n): "
[ "$ANSWER" != "y" ] && [ "$ANSWER" != "Y" ] && error "已取消安裝"

# ================= 步驟 1：安裝依賴 =================
log "步驟 1/10：安裝依賴..."
apk add -q --no-cache curl unzip wget || error "apk 安裝失敗"

# ================= 步驟 2：安裝 cloudflared =================
log "步驟 2/10：下載 cloudflared..."
if [ ! -x /usr/bin/cloudflared ]; then
  wget -q "https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-linux-${CF_ARCH}" \
    -O /usr/bin/cloudflared || error "cloudflared 下載失敗"
  chmod +x /usr/bin/cloudflared
fi
cloudflared --version || error "cloudflared 執行失敗"

# ================= 步驟 3：安裝 Xray =================
log "步驟 3/10：下載 Xray-core..."
XRAY_DIR="/usr/local/bin/xray"
if [ ! -x "$XRAY_DIR/xray" ]; then
  wget -q "https://github.com/XTLS/Xray-core/releases/latest/download/Xray-linux-${XARCH}.zip" -O /tmp/xray.zip \
    || error "Xray 下載失敗"
  mkdir -p "$XRAY_DIR" /usr/local/share/xray
  unzip -oq /tmp/xray.zip -d "$XRAY_DIR"
  # geo 資料檔
  wget -q "https://github.com/Loyalsoldier/v2ray-rules-dat/releases/latest/download/geoip.dat" -O /usr/local/share/xray/geoip.dat || true
  wget -q "https://github.com/Loyalsoldier/v2ray-rules-dat/releases/latest/download/geosite.dat" -O /usr/local/share/xray/geosite.dat || true
  chmod +x "$XRAY_DIR/xray"
fi
"$XRAY_DIR/xray" version || error "Xray 執行失敗"

# ================= 步驟 4：生成參數 =================
log "步驟 4/10：生成 UUID 與 WS 路徑..."
UUID=$("$XRAY_DIR/xray" uuid)
WSPATH="/$(head -c 16 /dev/urandom | md5sum | head -c 10)"
XPORT=8080
log "UUID : $UUID"
log "Path : $WSPATH"

# ================= 步驟 5：Xray 配置 + 服務 =================
log "步驟 5/10：寫入 Xray 配置..."
cat > "$XRAY_DIR/config.json" << EOF
{
  "log": { "loglevel": "warning" },
  "inbounds": [{
    "port": $XPORT,
    "listen": "127.0.0.1",
    "protocol": "vless",
    "settings": { "clients": [{ "id": "$UUID", "level": 0 }], "decryption": "none" },
    "streamSettings": { "network": "ws", "wsSettings": { "path": "$WSPATH" } }
  }],
  "outbounds": [{ "protocol": "freedom" }]
}
EOF

cat > /etc/init.d/xray << 'EOF'
#!/sbin/openrc-run
name="xray"
command="/usr/local/bin/xray/xray"
command_args="run -c /usr/local/bin/xray/config.json"
command_background="yes"
pidfile="/run/${RC_SVCNAME}.pid"
output_log="/var/log/xray.log"
error_log="/var/log/xray.err"
depend() { need net; }
EOF
chmod +x /etc/init.d/xray
rc-update add xray default
rc-service xray start || error "Xray 啟動失敗，請查 /var/log/xray.err"

# ================= 步驟 6：Tunnel 登入 =================
log "步驟 6/10：登入 Cloudflare（複製網址到瀏覽器授權）..."
if [ ! -f "$HOME/.cloudflared/cert.pem" ]; then
  cloudflared tunnel login || error "登入失敗"
fi

# ================= 步驟 7：建立 Tunnel =================
log "步驟 7/10：建立 Tunnel..."
if cloudflared tunnel info "$TUNNEL_NAME" >/dev/null 2>&1; then
  warn "Tunnel 已存在，重用"
  TUNNEL_ID=$(cloudflared tunnel info "$TUNNEL_NAME" 2>/dev/null \
    | grep -oE '[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}' | head -n 1)
else
  CREATE_OUTPUT=$(cloudflared tunnel create "$TUNNEL_NAME" 2>&1) || error "建立失敗: $CREATE_OUTPUT"
  TUNNEL_ID=$(echo "$CREATE_OUTPUT" \
    | grep -oE '[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}' | head -n 1)
fi
[ -z "$TUNNEL_ID" ] && error "無法取得 Tunnel UUID"
log "Tunnel ID: $TUNNEL_ID"

log "設定 DNS 路由..."
cloudflared tunnel route dns --overwrite-dns "$TUNNEL_NAME" "$PUBLIC_HOSTNAME" \
  || warn "DNS 路由可能有問題，請手動到 Dashboard 確認 CNAME 記錄"

# ================= 步驟 8：cloudflared 配置 + 服務 =================
log "步驟 8/10：寫入 cloudflared 配置..."
mkdir -p /etc/cloudflared
cp "$HOME/.cloudflared/${TUNNEL_ID}.json" /etc/cloudflared/ 2>/dev/null || true
CRED="/etc/cloudflared/${TUNNEL_ID}.json"
[ ! -f "$CRED" ] && CRED="$HOME/.cloudflared/${TUNNEL_ID}.json"

cat > /etc/cloudflared/config.yml << EOF
tunnel: $TUNNEL_ID
credentials-file: $CRED
protocol: $PROTOCOL
ingress:
  - hostname: $PUBLIC_HOSTNAME
    service: http://localhost:$XPORT
  - service: http_status:404
EOF

cat > /etc/init.d/cloudflared << 'EOF'
#!/sbin/openrc-run
name="cloudflared"
command="/usr/bin/cloudflared"
command_args="tunnel --config /etc/cloudflared/config.yml run"
command_background="yes"
pidfile="/run/${RC_SVCNAME}.pid"
output_log="/var/log/cloudflared.log"
error_log="/var/log/cloudflared.err"
depend() { need net; use dns; }
EOF
chmod +x /etc/init.d/cloudflared
rc-update add cloudflared default
rc-service cloudflared start || error "cloudflared 啟動失敗，請查 /var/log/cloudflared.err"

# ================= 步驟 9：初始优选 IP 池 + xset 管理面板 =================
log "步驟 9/10：初始化優選 IP 池與 xset 管理面板..."

# 保存核心參數（供 xset 使用）
cat > /etc/xray-info.env << EOF
UUID=${UUID}
WSPATH=${WSPATH}
PUBLIC_HOSTNAME=${PUBLIC_HOSTNAME}
REMARK=${REMARK}
XPORT=${XPORT}
TUNNEL_ID=${TUNNEL_ID}
EOF
chmod 600 /etc/xray-info.env

# 初始优选 IP 池（每行一個 IP）
IPLIST=/etc/xray/cdn_ips.txt
mkdir -p /etc/xray
if [ ! -s "$IPLIST" ]; then
  cat > "$IPLIST" <<'EOF'
104.16.160.3
104.17.147.22
104.18.32.7
104.19.194.21
104.20.134.14
104.21.86.5
104.22.5.132
141.101.115.1
172.64.32.5
162.159.135.42
188.114.96.3
EOF
fi
chmod 600 "$IPLIST"

# ---------- xset：優選IP粘貼提取 + 節點連結生成面板 ----------
cat > /usr/local/bin/xset << 'XEOF'
#!/bin/sh
# ============================================================
# xset - CF Tunnel + Xray 優選IP 管理面板
# 直接運行 xset 進交互式選單; 子命令用法:
#   xset                 交互式選單
#   xset info            查看配置 + 輸出全部節點連結
#   xset reip            粘貼整頁優選IP頁面, 自動只提取IP (連續兩次回車結束)
#   xset reip <IP1> <IP2> ... 命令行直接替換IP池
#   xset reip -f <文件>  從文件讀取並提取IP
#   xset setips <IP>     追加單個IP
#   xset restart         重啟 cloudflared + xray
# ============================================================
INFO=/etc/xray-info.env
IPLIST=/etc/xray/cdn_ips.txt
GREEN='\033[0;32m'; YELLOW='\033[0;33m'; CYAN='\033[0;36m'; RED='\033[0;31m'; PLAIN='\033[0m'
[ "$(id -u)" = "0" ] || { echo "请用 root"; exit 1; }
[ -f "$INFO" ] || { echo "请先运行部署脚本 cf-tunnel-xray.sh"; exit 1; }
. "$INFO"

make_link() {  # $1=入口地址 $2=備註
  echo "vless://${UUID}@$1:443?encryption=none&security=tls&sni=${PUBLIC_HOSTNAME}&fp=chrome&type=ws&host=${PUBLIC_HOSTNAME}&path=${WSPATH}#$2"
}

print_links() {
  echo ""
  echo -e "${GREEN}=== 當前配置 ===${PLAIN}"
  echo -e "  Tunnel ID : ${CYAN}${TUNNEL_ID}${PLAIN}"
  echo -e "  網域(SNI) : ${CYAN}${PUBLIC_HOSTNAME}${PLAIN}"
  echo -e "  UUID      : ${CYAN}${UUID}${PLAIN}"
  echo -e "  WS Path   : ${CYAN}${WSPATH}${PLAIN}"
  echo ""
  echo -e "${YELLOW}[0] 域名直連 (基準)${PLAIN}"
  echo -e "${CYAN}$(make_link "$PUBLIC_HOSTNAME" "${REMARK}-域名")${PLAIN}"
  echo ""
  if [ -s "$IPLIST" ]; then
    N=$(grep -c . "$IPLIST")
    echo -e "${YELLOW}[優選 IP 批量節點] 共 ${N} 條${PLAIN}"
    i=1
    while read -r ip; do
      [ -z "$ip" ] && continue
      case "$ip" in \#*) continue ;; esac
      echo -e "${CYAN}$(make_link "$ip" "${REMARK}-${i}-${ip}")${PLAIN}"
      i=$((i+1))
    done < "$IPLIST"
  else
    echo -e "${YELLOW}⚠ IP池為空, 用 xset reip 粘貼優選IP頁面${PLAIN}"
  fi
  echo ""
  echo -e "${YELLOW}提示: 所有節點 SNI/Host/Path 均為 ${PUBLIC_HOSTNAME}${WSPATH}, 僅入口IP不同${PLAIN}"
  echo -e "${YELLOW}提示: 換IP池無需重啟服務, 換完即用; 建議逐條測速選延遲最低的${PLAIN}"
  echo -e "${YELLOW}提示: xset reip 可直接粘貼整頁優選IP頁面, 連續兩次回車結束${PLAIN}"
  echo ""
}

clean_iplist() {
  TMP=$(mktemp)
  grep -Ev '^\s*(#|$)' "$IPLIST" 2>/dev/null | awk '!seen[$0]++' > "$TMP" && mv "$TMP" "$IPLIST"
  chmod 600 "$IPLIST"
}

read_multiline() {
  : > "$1"
  EMPTY=0
  while IFS= read -r line; do
    if [ -z "$line" ]; then
      EMPTY=$((EMPTY+1))
      [ "$EMPTY" -ge 2 ] && break
      continue
    fi
    EMPTY=0
    echo "$line" >> "$1"
  done
}

extract_ips() {
  {
    grep -oE '\b([0-9]{1,3}\.){3}[0-9]{1,3}\b' "$1" 2>/dev/null
    grep -oE '\b([0-9a-fA-F]{0,4}:){2,7}[0-9a-fA-F]{0,4}\b' "$1" 2>/dev/null \
      | grep -vE '^[0-9]{1,2}:[0-9]{2}$'
  } | grep -Ev '^(0\.0\.0\.0|127\.|255\.|8\.8\.8\.8$|1\.1\.1\.1$)' \
    | awk '!seen[$0]++'
}

apply_iplist() {  # $1=源文件: 提取IP -> 備份舊池 -> 原子替換 -> 輸出連結
  TMP=$(mktemp)
  extract_ips "$1" > "$TMP"
  [ -s "$TMP" ] || { echo -e "${RED}未提取到任何IP, 已保留原列表${PLAIN}"; rm -f "$TMP"; return 1; }
  BAK="${IPLIST}.bak"
  [ -s "$IPLIST" ] && cp "$IPLIST" "$BAK"
  mv "$TMP" "$IPLIST"; chmod 600 "$IPLIST"
  echo -e "${GREEN}✔ 已提取 $(grep -c . "$IPLIST") 條 IP (舊池備份: ${BAK})${PLAIN}"
}

show_menu() {
  echo ""
  echo -e "${GREEN}========================================${PLAIN}"
  echo -e "${GREEN}  CF Tunnel + Xray 優選IP管理選單 (xset)${PLAIN}"
  echo -e "${GREEN}========================================${PLAIN}"
  echo -e "  網域: ${CYAN}${PUBLIC_HOSTNAME}${PLAIN}   IP池: ${CYAN}$( [ -s "$IPLIST" ] && grep -c . "$IPLIST" || echo 0 ) 條${PLAIN}"
  echo -e "${GREEN}----------------------------------------${PLAIN}"
  echo -e "  ${CYAN}1${PLAIN}) 查看全部節點連結 (info)"
  echo -e "  ${CYAN}2${PLAIN}) 粘貼整頁優選IP換IP池 (reip)"
  echo -e "  ${CYAN}3${PLAIN}) 手動輸入IP替換IP池 (reip <IP>)"
  echo -e "  ${CYAN}4${PLAIN}) 追加單個IP (setips)"
  echo -e "  ${CYAN}5${PLAIN}) 從文件導入IP (reip -f <路徑>)"
  echo -e "  ${CYAN}6${PLAIN}) 重啟服務 (cloudflared + xray)"
  echo -e "  ${CYAN}7${PLAIN}) 查看服務狀態"
  echo -e "  ${CYAN}8${PLAIN}) 查看日誌"
  echo -e "  ${CYAN}0${PLAIN}) 退出"
  echo -e "${GREEN}----------------------------------------${PLAIN}"
  printf "請選擇 [0-8]: "
}

menu_reip() {
  echo ""
  echo -e "${YELLOW}[1] 粘貼整頁優選IP頁面 (自動抽取IP)${PLAIN}"
  echo -e "${YELLOW}[2] 手動輸入IP (每行一個)${PLAIN}"
  echo -e "${YELLOW}[3] 從文件導入 (輸入文件路徑)${PLAIN}"
  printf "請選擇 [1-3]: "
  read -r m
  case "$m" in
    2) echo "輸入IP (每行一個, 連續按兩次回車結束):"
       read_multiline /tmp/reip_raw.txt
       SRC="/tmp/reip_raw.txt" ;;
    3) printf "文件路徑: "; read -r fp
       [ -s "$fp" ] || { echo -e "${RED}文件不存在或為空${PLAIN}"; return 1; }
       SRC="$fp" ;;
    *) echo "粘貼頁面內容 (整頁複製即可, 腳本自動只留IP, 連續按兩次回車結束):"
       read_multiline /tmp/reip_raw.txt
       SRC="/tmp/reip_raw.txt" ;;
  esac
  apply_iplist "$SRC" && print_links
  rm -f /tmp/reip_raw.txt
}

case "$1" in
  "")
    while true; do
      show_menu
      read -r choice
      case "$choice" in
        1) print_links ;;
        2) menu_reip ;;
        3) printf "輸入IP (空格分隔多個): "; read -r ips
           [ -n "$ips" ] && xset reip $ips || echo -e "${RED}未輸入IP${PLAIN}" ;;
        4) printf "要追加的IP: "; read -r ip
           [ -n "$ip" ] && xset setips "$ip" || echo -e "${RED}未輸入IP${PLAIN}" ;;
        5) printf "文件路徑: "; read -r fp
           [ -n "$fp" ] && xset reip -f "$fp" ;;
        6) rc-service cloudflared restart; rc-service xray restart
           echo -e "${GREEN}✔ 服務已重啟${PLAIN}" ;;
        7) rc-service cloudflared status; rc-service xray status ;;
        8) echo "--- cloudflared 日誌 ---"; tail -n 20 /var/log/cloudflared.err 2>/dev/null
           echo "--- xray 日誌 ---"; tail -n 20 /var/log/xray.err 2>/dev/null ;;
        0) echo "再見!"; exit 0 ;;
        *) echo -e "${RED}無效選擇${PLAIN}" ;;
      esac
      echo ""
      printf "按回車返回選單 (q退出): "
      read -r again
      [ "$again" = "q" ] && { echo "再見!"; exit 0; }
    done
    ;;
  info) print_links ;;
  reip|replips)
    if [ "$2" = "-f" ] && [ -s "$3" ]; then
      apply_iplist "$3" && print_links
    elif [ -n "$2" ]; then
      printf '%s\n' "$@" > /tmp/reip_raw.txt
      if [ -z "$(extract_ips /tmp/reip_raw.txt | head -n1)" ]; then
        echo -e "${YELLOW}⚠ 參數中未檢測到IP (可能整頁誤粘到命令行), 自動切換為粘貼模式${PLAIN}"
        echo "粘貼頁面內容 (整頁複製即可, 連續按兩次回車結束):"
        read_multiline /tmp/reip_raw.txt
      fi
      apply_iplist /tmp/reip_raw.txt && print_links
      rm -f /tmp/reip_raw.txt
    else
      echo "粘貼頁面內容 (整頁複製即可, 腳本自動只留IP, 連續按兩次回車結束):"
      read_multiline /tmp/reip_raw.txt
      apply_iplist /tmp/reip_raw.txt && print_links
      rm -f /tmp/reip_raw.txt
    fi
    ;;
  setips)
    if [ -n "$2" ]; then
      echo "$2" >> "$IPLIST"; clean_iplist
      echo -e "${GREEN}✔ 已追加 $2, 當前列表 ($(grep -c . "$IPLIST") 條)${PLAIN}"
    else
      echo "追加 IP (每行一個, 連續按兩次回車結束):"
      read_multiline /tmp/setips_raw.txt
      cat /tmp/setips_raw.txt >> "$IPLIST"; rm -f /tmp/setips_raw.txt
      clean_iplist
      echo -e "${GREEN}✔ 已保存, 當前列表 ($(grep -c . "$IPLIST") 條)${PLAIN}"
    fi
    print_links
    ;;
  restart) rc-service cloudflared restart; rc-service xray restart ;;
  status)  rc-service cloudflared status; rc-service xray status ;;
  log)     echo "--- cloudflared ---"; tail -n 30 /var/log/cloudflared.err 2>/dev/null
           echo "--- xray ---"; tail -n 30 /var/log/xray.err 2>/dev/null ;;
  *)
    echo "用法: xset                 交互式選單"
    echo "      xset info            查看配置 + 全部節點連結"
    echo "      xset reip            粘貼整頁優選IP頁面 (連續兩次回車結束)"
    echo "      xset reip <IP1> <IP2> 命令行直接替換IP池"
    echo "      xset reip -f <文件>  從文件讀取並提取IP"
    echo "      xset setips <IP>     追加單個IP"
    echo "      xset restart|status|log"
    ;;
esac
XEOF
sed -i 's/\r$//' /usr/local/bin/xset
chmod 755 /usr/local/bin/xset

# ================= 步驟 10：watchdog 自動重啟 + 記憶體兜底 + 日誌清理 =================
log "步驟 10/10：部署 watchdog（服務掉線自動拉起 / 記憶體超限重啟 / 日誌清理）..."

cat > /usr/local/bin/xwatch << 'WEOF'
#!/bin/sh
# xwatch - 服務掉線自動拉起 + 記憶體超限自動重啟 (由 cron 每2分鐘調用)
MAXMEM_KB=300000   # 單進程 RSS 超過 300MB 就重啟

restart_svc() {
    rc-service "$1" restart
    logger -t xwatch "$1 restarted"
}

rc-service cloudflared status >/dev/null 2>&1 || restart_svc cloudflared
rc-service xray status >/dev/null 2>&1 || restart_svc xray

for p in cloudflared xray; do
    PID=$(pgrep -f "$p" | head -n1)
    [ -n "$PID" ] || continue
    RSS=$(awk '/VmRSS/{print $2}' /proc/$PID/status 2>/dev/null)
    [ -n "$RSS" ] && [ "$RSS" -gt "$MAXMEM_KB" ] && restart_svc "$p"
done
WEOF
chmod +x /usr/local/bin/xwatch

# 寫入 crontab（追加去重式: 重複執行腳本不會覆蓋已有任務、不會堆積重複行）
CRON_TMP=$(mktemp)
{
  crontab -l 2>/dev/null | grep -v -e xwatch -e 'xray\.log' -e 'cloudflared\.\(err\|log\)' || true
  echo "*/2 * * * * /usr/local/bin/xwatch"
  echo "3 4 * * * : > /var/log/xray.log"
  echo "3 4 * * * : > /var/log/cloudflared.err"
  echo "3 4 * * * : > /var/log/cloudflared.log"
} > "$CRON_TMP"
crontab "$CRON_TMP" && rm -f "$CRON_TMP"

# 確保 crond 開機自啟並運行（busybox crond）
rc-update add crond default || true
rc-service crond status >/dev/null 2>&1 || rc-service crond start

log "✔ watchdog 已部署: 每2分鐘檢查服務狀態與記憶體, 每天4:03清理日誌"

# ================= 生成初始 12 條節點連結 =================
log "生成初始節點連結..."
sleep 2
xset info | tee /root/vless-links.txt

# ================= 測通檢查 =================
echo ""
log "測試鏈路..."
HTTP_CODE=$(curl -s -o /dev/null -w "%{http_code}" --max-time 10 \
  -H "Connection: Upgrade" -H "Upgrade: websocket" \
  "https://$PUBLIC_HOSTNAME$WSPATH" 2>/dev/null || echo "000")
if [ "$HTTP_CODE" = "400" ] || [ "$HTTP_CODE" = "426" ]; then
  log "✅ 全鏈路測通 (HTTP $HTTP_CODE)，可以正常使用！"
else
  warn "鏈路測試返回 HTTP $HTTP_CODE（400/426=正常）"
  warn "若持續失敗請檢查：tail -f /var/log/cloudflared.err"
  warn "並確認 CF Dashboard：Network→WebSockets=On、SSL/TLS=Full"
fi

# ================= 完成輸出 =================
echo ""
echo -e "${GREEN}========================================================${NC}"
echo -e "${GREEN} 🎉 安裝完成！CF Tunnel + Xray + xset 優選IP面板        ${NC}"
echo -e "${GREEN}========================================================${NC}"
echo ""
echo -e "  📁 連結檔案  : ${CYAN}/root/vless-links.txt${NC}"
echo -e "  📡 測試網址  : ${CYAN}https://$PUBLIC_HOSTNAME$WSPATH${NC}"
echo -e "  🛠  管理面板  : ${CYAN}輸入 xset 進交互式選單${NC}"
echo -e "  🛡  自動守護  : ${CYAN}/usr/local/bin/xwatch (cron 每2分鐘, 日誌 grep xwatch /var/log/messages)${NC}"
echo ""
echo -e "  ${YELLOW}── 關鍵參數 ──${NC}"
echo -e "  UUID : $UUID"
echo -e "  Path : $WSPATH"
echo -e "  SNI  : $PUBLIC_HOSTNAME"
echo ""
echo -e "  ${YELLOW}── 優選IP用法 ──${NC}"
echo -e "  ① 直接輸入 ${CYAN}xset${NC} → 選 ${CYAN}2${NC} 粘貼整頁優選IP頁面"
echo -e "  ② 或命令行: ${CYAN}xset reip${NC} → 整頁粘貼 → 連續兩次回車"
echo -e "  ③ 自動只留IP、備份舊池、即時輸出全部新節點連結"
echo -e "  ④ 換IP池${CYAN}無需重啟服務${NC}，換完即用"
echo ""
echo -e "  🔧 管理指令："
echo -e "  Xray     : rc-service xray restart | 日誌 /var/log/xray.err"
echo -e "  Tunnel   : rc-service cloudflared restart | 日誌 /var/log/cloudflared.err"
echo -e "  重新列印連結 : xset info"
echo ""
echo -e "  ${YELLOW}💡 用 v2rayN / V2Box / Shadowrocket 導入連結，${NC}"
echo -e "  ${YELLOW}   逐條測延遲，選最快的優選IP那條日常使用${NC}"
echo ""
