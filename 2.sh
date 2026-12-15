#!/bin/ash
# ================================================================
# Cloudflare Tunnel + Xray (VLESS-ws-TLS) 完全版 v2 (Alpine Linux)
# 自動：Tunnel / Xray / OpenRC / 生成 12 條節點連結並列印
# 執行方式: sh cf-tunnel-xray.sh
# ================================================================

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
BLUE='\033[0;34m'; CYAN='\033[0;36m'; NC='\033[0m'
log()   { echo -e "${GREEN}[INFO]${NC} $1"; }
warn()  { echo -e "${YELLOW}[WARN]${NC} $1"; }
error() { echo -e "${RED}[ERROR]${NC} $1"; }
ask()   { printf "%b" "${BLUE}$1${NC}"; read ANSWER; }

[ "$(id -u)" -ne 0 ] && { error "請以 root 執行此腳本"; exit 1; }

# ---------- 架構偵測 ----------
ARCH=$(uname -m)
case "$ARCH" in
    x86_64)  CF_ARCH="amd64"; XARCH="64" ;;
    aarch64) CF_ARCH="arm64"; XARCH="arm64-v8a" ;;
    *) error "不支援的架構: $ARCH"; exit 1 ;;
esac

echo -e "${CYAN}========================================${NC}"
echo -e "${CYAN} CF Tunnel + Xray 完全版 v2 (Alpine)    ${NC}"
echo -e "${CYAN} 架構: $ARCH                            ${NC}"
echo -e "${CYAN}========================================${NC}"
echo ""

# ---------- 互動輸入 ----------
ask "請輸入 Tunnel 名稱 (預設 my-tunnel): "
TUNNEL_NAME=${ANSWER:-my-tunnel}

ask "請輸入對外網域 (例如 app.yourdomain.com): "
PUBLIC_HOSTNAME="$ANSWER"
[ -z "$PUBLIC_HOSTNAME" ] && { error "網域不可為空"; exit 1; }

ask "請輸入 VLESS 節點備註 (預設 CF-VLESS): "
REMARK=${ANSWER:-CF-VLESS}

ask "選擇 Tunnel 協議 (1=h2mux推薦 2=quic 3=auto): "
case "$ANSWER" in 2) PROTOCOL="quic";; 3) PROTOCOL="auto";; *) PROTOCOL="h2mux";; esac

echo ""
log "設定摘要：Tunnel=$TUNNEL_NAME | 網域=$PUBLIC_HOSTNAME | 備註=$REMARK | 協議=$PROTOCOL"
ask "確認開始安裝？ (y/n): "
[ "$ANSWER" != "y" ] && [ "$ANSWER" != "Y" ] && { error "已取消安裝"; exit 1; }

# ================= 步驟 1：依賴 =================
log "步驟 1/9：安裝依賴..."
apk add --no-cache curl unzip wget || error "apk 安裝失敗（繼續嘗試）"

# ================= 步驟 2：cloudflared =================
log "步驟 2/9：安裝 cloudflared..."
if [ ! -x /usr/bin/cloudflared ]; then
    wget -q "https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-linux-${CF_ARCH}" \
        -O /usr/bin/cloudflared || { error "cloudflared 下載失敗"; exit 1; }
    chmod +x /usr/bin/cloudflared
fi
cloudflared --version || { error "cloudflared 執行失敗"; exit 1; }

# ================= 步驟 3：Xray =================
log "步驟 3/9：安裝 Xray-core..."
XRAY_DIR="/usr/local/bin/xray"
if [ ! -x "$XRAY_DIR/xray" ]; then
    wget -q "https://github.com/XTLS/Xray-core/releases/latest/download/Xray-linux-${XARCH}.zip" -O /tmp/xray.zip \
        || { error "Xray 下載失敗"; exit 1; }
    mkdir -p "$XRAY_DIR" /usr/local/share/xray
    unzip -oq /tmp/xray.zip -d "$XRAY_DIR" || { error "解壓失敗"; exit 1; }
    wget -q "https://github.com/Loyalsoldier/v2ray-rules-dat/releases/latest/download/geoip.dat" -O /usr/local/share/xray/geoip.dat || true
    wget -q "https://github.com/Loyalsoldier/v2ray-rules-dat/releases/latest/download/geosite.dat" -O /usr/local/share/xray/geosite.dat || true
    chmod +x "$XRAY_DIR/xray"
fi
"$XRAY_DIR/xray" version | head -n 1

# ================= 步驟 4：參數（支援重跑重用） =================
log "步驟 4/9：生成/讀取 UUID 與 WS 路徑..."
PARAM_FILE="/etc/cloudflared/vless-params.txt"
if [ -f "$PARAM_FILE" ]; then
    . "$PARAM_FILE"
    warn "偵測到已有參數，重用: UUID=$UUID Path=$WSPATH"
else
    UUID=$("$XRAY_DIR/xray" uuid)
    WSPATH="/$(head -c 16 /dev/urandom | md5sum | head -c 10)"
    XPORT=8080
    mkdir -p /etc/cloudflared
    echo "UUID=$UUID" > "$PARAM_FILE"
    echo "WSPATH=$WSPATH" >> "$PARAM_FILE"
    echo "XPORT=$XPORT" >> "$PARAM_FILE"
fi
log "UUID : $UUID"
log "Path : $WSPATH"

# ================= 步驟 5：Xray 配置 + 服務 =================
log "步驟 5/9：配置 Xray..."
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
rc-update add xray default >/dev/null
rc-service xray restart >/dev/null 2>&1 || rc-service xray start || error "Xray 啟動失敗，查 /var/log/xray.err"

# ================= 步驟 6：登入 Cloudflare =================
log "步驟 6/9：登入 Cloudflare..."
if [ ! -f "$HOME/.cloudflared/cert.pem" ]; then
    log "請複製下方網址到本機瀏覽器完成授權："
    cloudflared tunnel login || { error "登入失敗"; exit 1; }
else
    log "已有授權憑證，跳過登入"
fi

# ================= 步驟 7：建立 Tunnel =================
log "步驟 7/9：建立 Tunnel..."
TUNNEL_ID=$(cloudflared tunnel list 2>/dev/null | grep "$TUNNEL_NAME" | grep -oE '[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}' | head -n 1)
if [ -z "$TUNNEL_ID" ]; then
    CREATE_OUTPUT=$(cloudflared tunnel create "$TUNNEL_NAME" 2>&1) || { error "建立失敗: $CREATE_OUTPUT"; exit 1; }
    TUNNEL_ID=$(echo "$CREATE_OUTPUT" | grep -oE '[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}' | head -n 1)
else
    warn "Tunnel 已存在，重用"
fi
[ -z "$TUNNEL_ID" ] && { error "無法取得 Tunnel UUID"; exit 1; }
log "Tunnel ID: $TUNNEL_ID"

log "設定 DNS 路由..."
cloudflared tunnel route dns --overwrite-dns "$TUNNEL_NAME" "$PUBLIC_HOSTNAME" \
    || warn "DNS 路由可能有問題，請到 Dashboard 確認 CNAME 記錄"

# ================= 步驟 8：cloudflared 配置 + 服務 =================
log "步驟 8/9：配置 cloudflared..."
mkdir -p /etc/cloudflared
CRED="/etc/cloudflared/${TUNNEL_ID}.json"
if [ ! -f "$CRED" ]; then
    cp "$HOME/.cloudflared/${TUNNEL_ID}.json" "$CRED" 2>/dev/null \
        || CRED="$HOME/.cloudflared/${TUNNEL_ID}.json"
fi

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
rc-update add cloudflared default >/dev/null
rc-service cloudflared restart >/dev/null 2>&1 || rc-service cloudflared start || error "cloudflared 啟動失敗，查 /var/log/cloudflared.err"

# ================= 步驟 9：生成並列印 12 條連結 =================
log "步驟 9/9：生成節點連結..."
sleep 2

CF_IPS="104.16.160.3 104.17.147.22 104.18.32.7 104.19.194.21 \
104.20.134.14 104.21.86.5 104.22.5.132 141.101.115.1 \
172.64.32.5 162.159.135.42 188.114.96.3"

mklink() {
    echo "vless://$UUID@$1:443?encryption=none&security=tls&sni=$PUBLIC_HOSTNAME&fp=chrome&type=ws&host=$PUBLIC_HOSTNAME&path=$WSPATH#$2"
}

RESULT_FILE="/root/vless-links.txt"
{
echo ""
echo -e "${GREEN}========================================================${NC}"
echo -e "${GREEN} 📋 VLESS-ws-TLS 節點連結（共 12 條，全部複製導入即可）   ${NC}"
echo -e "${GREEN}========================================================${NC}"
echo ""
echo "# [0] 域名直連（基準）"
mklink "$PUBLIC_HOSTNAME" "$REMARK-域名"
echo ""
i=1
for ip in $CF_IPS; do
    echo "# [$i] 优选 IP: $ip"
    mklink "$ip" "$REMARK-$i"
    echo ""
    i=$((i+1))
done

# --- 純連結列表（方便批量導入） ---
echo ""
echo -e "${GREEN}=== 純連結列表（從下一行開始全選複製）===${NC}"
mklink "$PUBLIC_HOSTNAME" "$REMARK-域名"
for ip in $CF_IPS; do mklink "$ip" "$REMARK-$ip"; done
echo -e "${GREEN}=== 列表結束 ===${NC}"
} | tee "$RESULT_FILE"

# ================= 測通檢查 =================
echo ""
log "測試鏈路..."
HTTP_CODE=$(curl -s -o /dev/null -w "%{http_code}" --max-time 10 \
    "https://$PUBLIC_HOSTNAME$WSPATH" 2>/dev/null || echo "000")
case "$HTTP_CODE" in
    400|426) log "✅ 全鏈路測通 (HTTP $HTTP_CODE)，可以正常使用！" ;;
    *) warn "測試返回 HTTP $HTTP_CODE（400/426 才是正常）"
       warn "檢查: CF Dashboard → Network→WebSockets=On、SSL/TLS=Full"
       warn "日誌: tail -f /var/log/cloudflared.err" ;;
esac

# ================= 完成 =================
echo ""
echo -e "${GREEN}========================================================${NC}"
echo -e "${GREEN} 🎉 安裝完成！                                            ${NC}"
echo -e "${GREEN}========================================================${NC}"
echo ""
echo -e " 📁 連結已存檔 : ${CYAN}$RESULT_FILE${NC} (cat $RESULT_FILE 可再次查看)"
echo -e " 📡 測試網址   : ${CYAN}https://$PUBLIC_HOSTNAME$WSPATH${NC}"
echo ""
echo -e " ${YELLOW}── 關鍵參數 ──${NC}"
echo -e " UUID : $UUID"
echo -e " Path : $WSPATH"
echo -e " SNI  : $PUBLIC_HOSTNAME | 埠: 443 | TLS: 開 | 傳輸: ws"
echo ""
echo -e " 🔧 管理指令："
echo -e "  Xray   : rc-service xray restart   | 日誌 /var/log/xray.err"
echo -e "  Tunnel : rc-service cloudflared restart | 日誌 /var/log/cloudflared.err"
echo ""
echo -e " ${YELLOW}💡 客戶端「從剪貼簿導入」純連結列表的 12 條 → 測延遲 → 留最快那條${NC}"
echo ""
