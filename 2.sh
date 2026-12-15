#!/bin/ash
# ================================================================
# Cloudflare Tunnel + Xray (VLESS-ws-TLS) 完全版 (Alpine Linux)
# 自動：Tunnel 建立 / Xray 安裝 / OpenRC 服務化 / 生成 12 條節點連結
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
echo -e "${CYAN} CF Tunnel + Xray 完全版 (Alpine)       ${NC}"
echo -e "${CYAN} 架構: $ARCH                            ${NC}"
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
case "$ANSWER" in 2) PROTOCOL="quic";; 3) PROTOCOL="auto";; *) PROTOCOL="h2mux";; esac

echo ""
log "設定摘要：Tunnel=$TUNNEL_NAME | 網域=$PUBLIC_HOSTNAME | 備註=$REMARK | 協議=$PROTOCOL"
ask "確認開始安裝？ (y/n): "
[ "$ANSWER" != "y" ] && [ "$ANSWER" != "Y" ] && error "已取消安裝"

# ================= 步驟 1：安裝依賴 =================
log "步驟 1/9：安裝依賴..."
apk add -q --no-cache curl unzip wget || error "apk 安裝失敗"

# ================= 步驟 2：安裝 cloudflared =================
log "步驟 2/9：下載 cloudflared..."
if [ ! -x /usr/bin/cloudflared ]; then
    wget -q "https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-linux-${CF_ARCH}" \
        -O /usr/bin/cloudflared || error "cloudflared 下載失敗"
    chmod +x /usr/bin/cloudflared
fi
cloudflared --version || error "cloudflared 執行失敗"

# ================= 步驟 3：安裝 Xray =================
log "步驟 3/9：下載 Xray-core..."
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
log "步驟 4/9：生成 UUID 與 WS 路徑..."
UUID=$("$XRAY_DIR/xray" uuid)
WSPATH="/$(head -c 16 /dev/urandom | md5sum | head -c 10)"
XPORT=8080
log "UUID : $UUID"
log "Path : $WSPATH"

# ================= 步驟 5：Xray 配置 + 服務 =================
log "步驟 5/9：寫入 Xray 配置..."
cat > "$XRAY_DIR/config.json" << EOF
{
  "log": { "loglevel": "warning" },
  "inbounds": [{
    "port": $XPORT,
    "listen": "127.0.0.1",
    "protocol": "vless",
    "settings": {
      "clients": [{ "id": "$UUID", "level": 0 }],
      "decryption": "none"
    },
    "streamSettings": {
      "network": "ws",
      "wsSettings": { "path": "$WSPATH" }
    }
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
log "步驟 6/9：登入 Cloudflare（複製網址到瀏覽器授權）..."
if [ ! -f "$HOME/.cloudflared/cert.pem" ]; then
    cloudflared tunnel login || error "登入失敗"
fi

# ================= 步驟 7：建立 Tunnel =================
log "步驟 7/9：建立 Tunnel..."
if cloudflared tunnel info "$TUNNEL_NAME" >/dev/null 2>&1; then
    warn "Tunnel 已存在，重用"
    TUNNEL_ID=$(cloudflared tunnel info "$TUNNEL_NAME" 2>/dev/null | grep -oE '[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}' | head -n 1)
else
    CREATE_OUTPUT=$(cloudflared tunnel create "$TUNNEL_NAME" 2>&1) || error "建立失敗: $CREATE_OUTPUT"
    TUNNEL_ID=$(echo "$CREATE_OUTPUT" | grep -oE '[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}' | head -n 1)
fi
[ -z "$TUNNEL_ID" ] && error "無法取得 Tunnel UUID"
log "Tunnel ID: $TUNNEL_ID"

log "設定 DNS 路由..."
cloudflared tunnel route dns --overwrite-dns "$TUNNEL_NAME" "$PUBLIC_HOSTNAME" \
    || warn "DNS 路由可能有問題，請手動到 Dashboard 確認 CNAME 記錄"

# ================= 步驟 8：cloudflared 配置 + 服務 =================
log "步驟 8/9：寫入 cloudflared 配置..."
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

# ================= 步驟 9：生成 12 條節點連結 =================
log "步驟 9/9：生成節點連結..."
sleep 2

# 常用 Cloudflare 优选 IP 候選（覆蓋不同地區邊緣節點）
CF_IPS="104.16.160.3 104.17.147.22 104.18.32.7 104.19.194.21 \
104.20.134.14 104.21.86.5 104.22.5.132 141.101.115.1 \
172.64.32.5 162.159.135.42 188.114.96.3"

mklink() { # $1=地址 $2=備註
    echo "vless://$UUID@$1:443?encryption=none&security=tls&sni=$PUBLIC_HOSTNAME&fp=chrome&type=ws&host=$PUBLIC_HOSTNAME&path=$WSPATH#$2"
}

RESULT_FILE="/root/vless-links.txt"
{
echo "=========================================="
echo " VLESS-ws-TLS 節點連結（共 12 條）"
echo " 生成時間: $(date)"
echo " 建議逐條導入測速，選延遲最低的使用"
echo "=========================================="
echo ""
echo "# [0] 域名直連（基準）"
mklink "$PUBLIC_HOSTNAME" "$REMARK-域名"
echo ""
i=1
for ip in $CF_IPS; do
    echo "# [$i] 优选 IP: $ip"
    mklink "$ip" "$REMARK-$i-$ip"
    echo ""
    i=$((i+1))
done
echo "=========================================="
echo " 純連結列表（無註釋，方便批量導入）"
echo "=========================================="
mklink "$PUBLIC_HOSTNAME" "$REMARK-域名"
for ip in $CF_IPS; do mklink "$ip" "$REMARK-$ip"; done
} | tee "$RESULT_FILE" > /dev/null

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
echo -e "${GREEN} 🎉 安裝完成！共生成 12 條節點連結                        ${NC}"
echo -e "${GREEN}========================================================${NC}"
echo ""
echo -e " 📁 連結檔案 : ${CYAN}$RESULT_FILE${NC}"
echo -e " 📡 測試網址 : ${CYAN}https://$PUBLIC_HOSTNAME$WSPATH${NC}"
echo ""
echo -e " ${YELLOW}── 關鍵參數（手動配置用）──${NC}"
echo -e " UUID  : $UUID"
echo -e " Path  : $WSPATH"
echo -e " SNI   : $PUBLIC_HOSTNAME"
echo -e " TLS   : 開啟 | 傳輸: ws | 埠: 443"
echo ""
echo -e " 🔧 管理指令："
echo -e "  Xray        : rc-service xray restart | 日誌 /var/log/xray.err"
echo -e "  Tunnel      : rc-service cloudflared restart | 日誌 /var/log/cloudflared.err"
echo -e "  重新列印連結: cat $RESULT_FILE"
echo ""
echo -e " ${YELLOW}💡 使用方法：用 v2rayN / V2Box / Shadowrocket 掃描或導入連結，${NC}"
echo -e " ${YELLOW}   逐條測延遲，選最快的 优选 IP 那條日常使用${NC}"
echo ""
