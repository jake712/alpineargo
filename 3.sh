#!/bin/ash
# Cloudflare Tunnel + VLESS/XHTTP/NaiveProxy 一鍵安裝
# 需以 root 執行，且已成功安裝 cloudflared tunnel

set -e

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; BLUE='\033[0;34m'; NC='\033[0m'
log()   { echo -e "${GREEN}[INFO]${NC} $1"; }
warn()  { echo -e "${YELLOW}[WARN]${NC} $1"; }
error() { echo -e "${RED}[ERROR]${NC} $1"; exit 1; }

echo -e "${BLUE}============================================${NC}"
echo -e "${BLUE}  VLESS+WS / XHTTP / NaiveProxy 一鍵安裝   ${NC}"
echo -e "${BLUE}============================================${NC}"

# ========== 0. 檢查前置條件 ==========
[ ! -f /etc/cloudflared/config.yml ] && error "找不到 /etc/cloudflared/config.yml，請先完成 Tunnel 安裝"
[ ! -x /usr/bin/cloudflared ] && error "cloudflared 未安裝"
CLOUDFLARED_PID=$(rc-service cloudflared status 2>/dev/null | grep -c "started") || true
[ "$CLOUDFLARED_PID" -eq 0 ] && warn "cloudflared 服務未啟動，將嘗試繼續（稍後重啟）"

# ========== 1. 讀取現有 Tunnel 資訊 ==========
TUNNEL_ID=$(grep -E '^tunnel:' /etc/cloudflared/config.yml | awk '{print $2}' | head -1)
CRED_FILE=$(grep -E '^credentials-file:' /etc/cloudflared/config.yml | awk '{print $2}' | head -1)
[ -z "$TUNNEL_ID" ] && error "無法從 config.yml 讀取 Tunnel UUID"
[ ! -f "$CRED_FILE" ] && error "憑證檔不存在: $CRED_FILE"

log "偵測到 Tunnel UUID: $TUNNEL_ID"

# ========== 2. 互動輸入 ==========
read -p "請輸入你的主網域（例如 yourdomain.com）: " ROOT_DOMAIN
[ -z "$ROOT_DOMAIN" ] && error "主網域不可為空"

VLESS_HOST="v.${ROOT_DOMAIN}"
XHTTP_HOST="x.${ROOT_DOMAIN}"
NAIVE_HOST="n.${ROOT_DOMAIN}"

read -p "請輸入 VLESS UUID（留空自動生成）: " VLESS_UUID
[ -z "$VLESS_UUID" ] && VLESS_UUID=$(/usr/bin/cloudflared tunnel token --cred "$CRED_FILE" >/dev/null 2>&1; uuidgen 2>/dev/null || cat /proc/sys/kernel/random/uuid)
read -p "請輸入 WS 路徑（預設 /ws）: " WS_PATH
WS_PATH=${WS_PATH:-/ws}
read -p "請輸入 XHTTP 路徑（預設 /xhttp）: " XHTTP_PATH
XHTTP_PATH=${XHTTP_PATH:-/xhttp}

NAIVE_USER="admin"
NAIVE_PASS=$(head -c 12 /dev/urandom | base64 | tr -d '/+=')
echo -e "${YELLOW}NaiveProxy 自動生成帳密 → 帳號: $NAIVE_USER / 密碼: $NAIVE_PASS${NC}"

VLESS_PORT=8081
XHTTP_PORT=8082
NAIVE_PORT=8083

echo ""
log "設定摘要："
echo "  VLESS+WS : https://$VLESS_HOST (port $VLESS_PORT, path $WS_PATH)"
echo "  XHTTP    : https://$XHTTP_HOST (port $XHTTP_PORT, path $XHTTP_PATH)"
echo "  NaiveProxy: https://$NAIVE_HOST (port $NAIVE_PORT)"
echo "  UUID     : $VLESS_UUID"
echo ""
read -p "確認並開始安裝？(y/n): " CONFIRM
[ "$CONFIRM" != "y" ] && [ "$CONFIRM" != "Y" ] && error "已取消"

# ========== 3. 設定 DNS 路由 ==========
log "設定 DNS 路由（自動覆蓋衝突記錄）..."
for HOST in "$VLESS_HOST" "$XHTTP_HOST" "$NAIVE_HOST"; do
    cloudflared tunnel route dns --overwrite-dns "$TUNNEL_ID" "$HOST" >/dev/null 2>&1 \
        || warn "$HOST DNS 路由失敗，請手動確認"
done
log "DNS 路由完成"

# ========== 4. 安裝 Xray（VLESS+WS & XHTTP）==========
log "安裝 Xray-core..."
ARCH=$(uname -m)
case "$ARCH" in
    x86_64) XRAY_ARCH="64" ;;
    aarch64) XRAY_ARCH="arm64-v8a" ;;
    *) error "不支援的架構: $ARCH" ;;
esac
mkdir -p /tmp/xray /usr/local/bin/xray /usr/local/etc/xray
wget -qO /tmp/xray/xray.zip "https://github.com/XTLS/Xray-core/releases/latest/download/Xray-linux-${XRAY_ARCH}.zip"
unzip -o /tmp/xray/xray.zip -d /tmp/xray >/dev/null
mv /tmp/xray/xray /usr/local/bin/xray/xray
chmod +x /usr/local/bin/xray/xray
rm -rf /tmp/xray

# ========== 5. 生成 Xray 設定 ==========
log "生成 Xray 設定..."
cat > /usr/local/etc/xray/config.json << EOF
{
  "inbounds": [
    {
      "tag": "vless-ws",
      "port": $VLESS_PORT,
      "listen": "127.0.0.1",
      "protocol": "vless",
      "settings": {
        "clients": [{ "id": "$VLESS_UUID", "flow": "" }],
        "decryption": "none"
      },
      "streamSettings": {
        "network": "ws",
        "wsSettings": { "path": "$WS_PATH" }
      }
    },
    {
      "tag": "vless-xhttp",
      "port": $XHTTP_PORT,
      "listen": "127.0.0.1",
      "protocol": "vless",
      "settings": {
        "clients": [{ "id": "$VLESS_UUID", "flow": "" }],
        "decryption": "none"
      },
      "streamSettings": {
        "network": "xhttp",
        "xhttpSettings": {
          "path": "$XHTTP_PATH",
          "mode": "split"
        }
      }
    }
  ],
  "outbounds": [{ "protocol": "freedom" }]
}
EOF

# ========== 6. 安裝 Caddy + NaiveProxy ==========
log "安裝 Caddy（含 forwardproxy 外掛）..."
CADDY_ARCH="linux-amd64"
[ "$ARCH" = "aarch64" ] && CADDY_ARCH="linux-arm64"
wget -qO /usr/bin/caddy "https://github.com/caddyserver/caddy/releases/latest/download/caddy_${CADDY_ARCH}"
chmod +x /usr/bin/caddy

mkdir -p /etc/caddy
cat > /etc/caddy/Caddyfile << EOF
:$NAIVE_PORT
{
  route {
    forwardproxy {
      basicauth $NAIVE_USER $NAIVE_PASS
      hide_ip
      hide_version
      probe_resistance
    }
  }
}
EOF

# ========== 7. 建立 OpenRC 服務 ==========
log "建立 OpenRC 服務..."
cat > /etc/init.d/xray << 'EOF'
#!/sbin/openrc-run
name="xray"
description="Xray proxy (VLESS+WS/XHTTP)"
command="/usr/local/bin/xray/xray"
command_args="run -c /usr/local/etc/xray/config.json"
command_background="yes"
pidfile="/run/${RC_SVCNAME}.pid"
depend() { need net; }
EOF

cat > /etc/init.d/caddy << 'EOF'
#!/sbin/openrc-run
name="caddy"
description="Caddy (NaiveProxy)"
command="/usr/bin/caddy"
command_args="run --config /etc/caddy/Caddyfile"
command_background="yes"
pidfile="/run/${RC_SVCNAME}.pid"
depend() { need net; }
EOF

chmod +x /etc/init.d/xray /etc/init.d/caddy
rc-update add xray default
rc-update add caddy default

# ========== 8. 更新 Tunnel config.yml ==========
log "更新 /etc/cloudflared/config.yml..."
cp /etc/cloudflared/config.yml /etc/cloudflared/config.yml.bak.$(date +%s)

cat > /etc/cloudflared/config.yml << EOF
tunnel: $TUNNEL_ID
credentials-file: $CRED_FILE

ingress:
  - hostname: $VLESS_HOST
    service: http://localhost:$VLESS_PORT
  - hostname: $XHTTP_HOST
    service: http://localhost:$XHTTP_PORT
  - hostname: $NAIVE_HOST
    service: http://localhost:$NAIVE_PORT
  - service: http_status:404
EOF

# ========== 9. 啟動所有服務 ==========
log "啟動服務..."
rc-service xray start || error "Xray 啟動失敗，檢查 /usr/local/etc/xray/config.json"
rc-service caddy start || error "Caddy 啟動失敗，檢查 /etc/caddy/Caddyfile"
rc-service cloudflared restart || error "cloudflared 重啟失敗"

# ========== 10. 完成 ==========
echo ""
echo -e "${GREEN}============================================${NC}"
echo -e "${GREEN}           🎉 安裝完成！                   ${NC}"
echo -e "${GREEN}============================================${NC}"
echo ""
echo -e "  📌 ${BLUE}VLESS + WS + TLS${NC}"
echo -e "     地址: $VLESS_HOST  埠: 443  UUID: $VLESS_UUID"
echo -e "     傳輸: ws  路徑: $WS_PATH  TLS: 開啟"
echo ""
echo -e "  📌 ${BLUE}VLESS + XHTTP${NC}"
echo -e "     地址: $XHTTP_HOST  埠: 443  UUID: $VLESS_UUID"
echo -e "     傳輸: xhttp  路徑: $XHTTP_PATH  模式: split"
echo ""
echo -e "  📌 ${BLUE}NaiveProxy${NC}"
echo -e "     地址: $NAIVE_HOST  埠: 443"
echo -e "     帳號: $NAIVE_USER  密碼: $NAIVE_PASS"
echo ""
echo -e "  📁 設定檔:"
echo -e "     Xray  : /usr/local/etc/xray/config.json"
echo -e "     Caddy : /etc/caddy/Caddyfile"
echo -e "     Tunnel: /etc/cloudflared/config.yml"
echo ""
echo -e "  🔧 管理指令: rc-service {xray|caddy|cloudflared} {start|stop|restart|status}"
echo ""

