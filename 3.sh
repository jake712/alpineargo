#!/bin/ash
# ================================================
# Cloudflare Tunnel + Xray (VLESS+WS+TLS) 一鍵安裝
# Alpine Linux / OpenRC
# 執行方式: sh cf-xray-setup.sh
# ================================================
set -e

# ========== 顏色輸出 ==========
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
CYAN='\033[0;36m'
NC='\033[0m'

log()   { echo -e "${GREEN}[INFO]${NC} $1"; }
warn()  { echo -e "${YELLOW}[WARN]${NC} $1"; }
error() { echo -e "${RED}[ERROR]${NC} $1"; exit 1; }

# ========== 互動輸入 ==========
echo -e "${BLUE}============================================${NC}"
echo -e "${BLUE}  CF Tunnel + Xray VLESS+WS+TLS 安裝 (Alpine) ${NC}"
echo -e "${BLUE}============================================${NC}"
echo ""

read -p "請輸入 Tunnel 名稱 (預設 my-tunnel): " TUNNEL_NAME
TUNNEL_NAME=${TUNNEL_NAME:-my-tunnel}

read -p "請輸入對外網域 (例如 vps.yourdomain.com): " PUBLIC_HOSTNAME
[ -z "$PUBLIC_HOSTNAME" ] && error "網域不可為空"

read -p "請輸入 Xray 本地端口 (預設 8080): " XRAY_PORT
XRAY_PORT=${XRAY_PORT:-8080}

# 自動生成 UUID 與 WS path
XRAY_UUID=$(/usr/bin/cloudflared --version >/dev/null 2>&1; \
  [ -x /usr/bin/xray ] && /usr/bin/xray uuid || cat /proc/sys/kernel/random/uuid)
WS_PATH="/$(head -c 8 /dev/urandom | od -An -tx1 | tr -d ' \n')"

echo ""
log "設定摘要："
echo "  Tunnel 名稱   : $TUNNEL_NAME"
echo "  對外網域      : $PUBLIC_HOSTNAME"
echo "  Xray 端口     : $XRAY_PORT"
echo "  VLESS UUID    : $XRAY_UUID"
echo "  WS Path       : $WS_PATH"
echo ""
read -p "確認以上設定並開始安裝？ (y/n): " CONFIRM
[ "$CONFIRM" != "y" ] && [ "$CONFIRM" != "Y" ] && error "已取消安裝"

# ========== 步驟 1/8：下載 cloudflared ==========
log "步驟 1/8：下載 cloudflared..."
if [ -x /usr/bin/cloudflared ]; then
    warn "cloudflared 已存在，跳過"
else
    wget -q https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-linux-amd64 -O /usr/bin/cloudflared \
        || error "cloudflared 下載失敗"
    chmod +x /usr/bin/cloudflared
fi
cloudflared --version || error "cloudflared 執行失敗"

# ========== 步驟 2/8：下載安裝 Xray ==========
log "步驟 2/8：安裝 Xray-core..."
if [ -x /usr/bin/xray ]; then
    warn "xray 已存在，跳過"
else
    XRAY_VER=$(wget -qO- https://api.github.com/repos/XTLS/Xray-core/releases/latest | grep -oE '"tag_name": *"[^"]+"' | cut -d'"' -f4)
    wget -q https://github.com/XTLS/Xray-core/releases/download/${XRAY_VER}/Xray-linux-64.zip -O /tmp/xray.zip \
        || error "Xray 下載失敗"
    apk add --no-cache unzip >/dev/null 2>&1 || true
    unzip -o /tmp/xray.zip -d /tmp/xray >/dev/null
    mv /tmp/xray/xray /usr/bin/xray
    chmod +x /usr/bin/xray
    mkdir -p /usr/local/share/xray /etc/xray
    mv /tmp/xray/geoip.dat /tmp/xray/geosite.dat /usr/local/share/xray/ 2>/dev/null || true
fi
/usr/bin/xray version || error "xray 執行失敗"

# ========== 步驟 3/8：登入 Cloudflare ==========
log "步驟 3/8：登入 Cloudflare..."
log "請將終端顯示的網址複製到本機瀏覽器完成授權。"
cloudflared tunnel login || error "登入失敗"

# ========== 步驟 4/8：建立 Tunnel ==========
log "步驟 4/8：建立 Tunnel '$TUNNEL_NAME'..."
CREATE_OUTPUT=$(cloudflared tunnel create "$TUNNEL_NAME" 2>&1) || error "建立 Tunnel 失敗: $CREATE_OUTPUT"
TUNNEL_ID=$(echo "$CREATE_OUTPUT" | grep -oE '[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}' | head -n 1)
[ -z "$TUNNEL_ID" ] && error "無法取得 Tunnel UUID"
CREDENTIALS_FILE="/root/.cloudflared/${TUNNEL_ID}.json"
[ ! -f "$CREDENTIALS_FILE" ] && error "找不到憑證檔"
log "Tunnel ID: $TUNNEL_ID"

# ========== 步驟 5/8：設定 DNS ==========
log "步驟 5/8：設定 DNS 路由 $PUBLIC_HOSTNAME..."
cloudflared tunnel route dns "$TUNNEL_NAME" "$PUBLIC_HOSTNAME" 2>/dev/null \
    || cloudflared tunnel route dns --overwrite-dns "$TUNNEL_NAME" "$PUBLIC_HOSTNAME" \
    || warn "DNS 可能有衝突，請到 Cloudflare Dashboard 手動確認"

# ========== 步驟 6/8：生成 Xray 配置 (VLESS+WS) ==========
log "步驟 6/8：生成 Xray 配置..."
cat > /etc/xray/config.json << EOF
{
  "log": { "loglevel": "warning" },
  "inbounds": [{
    "listen": "127.0.0.1",
    "port": $XRAY_PORT,
    "protocol": "vless",
    "settings": {
      "clients": [{ "id": "$XRAY_UUID", "level": 0 }],
      "decryption": "none"
    },
    "streamSettings": {
      "network": "ws",
      "wsSettings": { "path": "$WS_PATH" }
    }
  }],
  "outbounds": [
    { "protocol": "freedom" },
    { "protocol": "blackhole", "tag": "block" }
  ],
  "routing": {
    "rules": [{ "type": "field", "ip": ["geoip:private"], "outboundTag": "block" }]
  }
}
EOF
log "Xray 配置已寫入 /etc/xray/config.json"

# ========== 步驟 7/8：生成 cloudflared 配置 + 服務 ==========
log "步驟 7/8：配置 cloudflared..."
mkdir -p /etc/cloudflared
cp "$CREDENTIALS_FILE" /etc/cloudflared/

cat > /etc/cloudflared/config.yml << EOF
tunnel: $TUNNEL_ID
credentials-file: /etc/cloudflared/${TUNNEL_ID}.json
ingress:
  - hostname: $PUBLIC_HOSTNAME
    service: http://127.0.0.1:$XRAY_PORT
  - service: http_status:404
EOF

cat > /etc/init.d/cloudflared << 'EOF'
#!/sbin/openrc-run
name="cloudflared"
description="Cloudflare Tunnel daemon"
command="/usr/bin/cloudflared"
command_args="tunnel --config /etc/cloudflared/config.yml run"
command_background="yes"
pidfile="/run/${RC_SVCNAME}.pid"
depend() { need net; use logger dns; }
EOF
chmod +x /etc/init.d/cloudflared

cat > /etc/init.d/xray << 'EOF'
#!/sbin/openrc-run
name="xray"
description="Xray VLESS+WS daemon"
command="/usr/bin/xray"
command_args="run -config /etc/xray/config.json"
command_background="yes"
pidfile="/run/${RC_SVCNAME}.pid"
depend() { need net; }
EOF
chmod +x /etc/init.d/xray

# ========== 步驟 8/8：啟動服務 ==========
log "步驟 8/8：啟動服務..."
rc-update add xray default
rc-update add cloudflared default
rc-service xray start    || error "xray 啟動失敗"
rc-service cloudflared start || error "cloudflared 啟動失敗"
rc-service xray status
rc-service cloudflared status

# ========== 完成輸出 ==========
echo ""
echo -e "${GREEN}============================================${NC}"
echo -e "${GREEN}  🎉 安裝完成！VLESS+WS+TLS 已就緒 ${NC}"
echo -e "${GREEN}============================================${NC}"
echo ""
echo -e "${CYAN}📋 客戶端連線資訊（複製到 V2rayN / Clash / Streisand）:${NC}"
echo -e "────────────────────────────────────────"
echo -e "  協議     : VLESS"
echo -e "  地址     : ${BLUE}$PUBLIC_HOSTNAME${NC}"
echo -e "  端口     : ${BLUE}443${NC}"
echo -e "  UUID     : ${BLUE}$XRAY_UUID${NC}"
echo -e "  傳輸     : WebSocket"
echo -e "  TLS      : 開啟 (Cloudflare 自動憑證)"
echo -e "  WS Path  : ${BLUE}$WS_PATH${NC}"
echo -e "────────────────────────────────────────"
echo ""
echo -e "🔗 VLESS 分享連結:"
echo -e "${CYAN}vless://$XRAY_UUID@$PUBLIC_HOSTNAME:443?encryption=none&security=tls&type=ws&path=$WS_PATH#CF-Tunnel-Xray${NC}"
echo ""
echo -e "🔧 管理指令:"
echo -e "  xray         : ${YELLOW}rc-service xray restart${NC}"
echo -e "  cloudflared  : ${YELLOW}rc-service cloudflared restart${NC}"
echo -e "  查看日誌     : ${YELLOW}tail -f /var/log/messages | grep -E 'xray|cloudflared'${NC}"
echo ""
echo -e "⚠️  若無法連線，請檢查:"
echo -e "  1. Cloudflare SSL 模式設為 ${YELLOW}Full${NC}（Dashboard → SSL/TLS）"
echo -e "  2. 域名已正確代理（橘色雲朵開啟）"
echo -e "  3. 防火牆沒擋 443（Cloudflare Tunnel 不需開本地端口）"
