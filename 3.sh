#!/bin/ash
# Cloudflare Tunnel + VLESS+WS / XHTTP / NaiveProxy 一鍵安裝
# 需以 root 執行，且已成功安裝 cloudflared tunnel
# 支援自動讀取 /etc/cloudflared/tunnel.info 狀態檔

set -e

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; BLUE='\033[0;34m'; NC='\033[0m'
log()   { echo -e "${GREEN}[INFO]${NC} $1"; }
warn()  { echo -e "${YELLOW}[WARN]${NC} $1"; }
error() { echo -e "${RED}[ERROR]${NC} $1"; exit 1; }

echo -e "${BLUE}============================================${NC}"
echo -e "${BLUE}  VLESS+WS / XHTTP / NaiveProxy 一鍵安裝   ${NC}"
echo -e "${BLUE}============================================${NC}"

# ========== 0. 檢查前置條件 ==========
[ ! -x /usr/bin/cloudflared ] && error "cloudflared 未安裝，請先執行 argo.sh"
[ ! -f /etc/cloudflared/config.yml ] && error "找不到 /etc/cloudflared/config.yml，請先完成 Tunnel 安裝"

# ========== 1. 讀取 Tunnel 資訊（優先狀態檔，其次 config.yml）==========
INFO_FILE=/etc/cloudflared/tunnel.info
SAVED_DOMAIN=""
if [ -f "$INFO_FILE" ]; then
    . "$INFO_FILE"
    log "偵測到狀態檔，已載入安裝資訊"
    # 若狀態檔缺 TUNNEL_ID，從 config.yml 補抓
    [ -z "$TUNNEL_ID" ] && TUNNEL_ID=$(grep -E '^tunnel:' /etc/cloudflared/config.yml | awk '{print $2}' | head -1)
    [ -z "$CRED_FILE" ] && CRED_FILE=$(grep -E '^credentials-file:' /etc/cloudflared/config.yml | awk '{print $2}' | head -1)
    # 從 PUBLIC_HOSTNAME 推算主網域
    [ -z "$ROOT_DOMAIN" ] && [ -n "$PUBLIC_HOSTNAME" ] && ROOT_DOMAIN=${PUBLIC_HOSTNAME#*.}
    SAVED_DOMAIN="$ROOT_DOMAIN"
else
    log "未找到狀態檔，從 config.yml 讀取 Tunnel 資訊"
    TUNNEL_ID=$(grep -E '^tunnel:' /etc/cloudflared/config.yml | awk '{print $2}' | head -1)
    CRED_FILE=$(grep -E '^credentials-file:' /etc/cloudflared/config.yml | awk '{print $2}' | head -1)
    # 嘗試從 config.yml 現有 hostname 推算主網域
    EXIST_HOST=$(grep -E '^  - hostname:' /etc/cloudflared/config.yml | awk '{print $3}' | head -1)
    [ -n "$EXIST_HOST" ] && SAVED_DOMAIN=${EXIST_HOST#*.}
fi

[ -z "$TUNNEL_ID" ] && error "無法讀取 Tunnel UUID"
[ ! -f "$CRED_FILE" ] && error "憑證檔不存在: $CRED_FILE"

log "Tunnel UUID : $TUNNEL_ID"
[ -n "$SAVED_DOMAIN" ] && log "偵測到主網域: $SAVED_DOMAIN"

# ========== 2. 互動輸入（可留空自動沿用/生成）==========
echo ""
if [ -n "$SAVED_DOMAIN" ]; then
    read -p "請輸入主網域（直接回車沿用 $SAVED_DOMAIN）: " INPUT_DOMAIN
    ROOT_DOMAIN=${INPUT_DOMAIN:-$SAVED_DOMAIN}
else
    read -p "請輸入主網域（例如 yourdomain.com 或 jake712.eu.cc）: " ROOT_DOMAIN
fi
[ -z "$ROOT_DOMAIN" ] && error "主網域不可為空"

# 子網域前綴（可自訂）
read -p "VLESS 子網域前綴（預設 v）: " VLESS_PREFIX
VLESS_PREFIX=${VLESS_PREFIX:-v}
read -p "XHTTP 子網域前綴（預設 x）: " XHTTP_PREFIX
XHTTP_PREFIX=${XHTTP_PREFIX:-x}
read -p "Naive 子網域前綴（預設 n）: " NAIVE_PREFIX
NAIVE_PREFIX=${NAIVE_PREFIX:-n}

VLESS_HOST="${VLESS_PREFIX}.${ROOT_DOMAIN}"
XHTTP_HOST="${XHTTP_PREFIX}.${ROOT_DOMAIN}"
NAIVE_HOST="${NAIVE_PREFIX}.${ROOT_DOMAIN}"

# VLESS UUID（留空自動生成）
read -p "請輸入 VLESS UUID（直接回車自動生成）: " VLESS_UUID
if [ -z "$VLESS_UUID" ]; then
    VLESS_UUID=$(cat /proc/sys/kernel/random/uuid)
    log "已自動生成 UUID: $VLESS_UUID"
fi

read -p "請輸入 WS 路徑（預設 /ws）: " WS_PATH
WS_PATH=${WS_PATH:-/ws}
read -p "請輸入 XHTTP 路徑（預設 /xhttp）: " XHTTP_PATH
XHTTP_PATH=${XHTTP_PATH:-/xhttp}

# NaiveProxy 帳密（自動生成）
NAIVE_USER="admin"
NAIVE_PASS=$(head -c 12 /dev/urandom | base64 | tr -d '/+=')
log "NaiveProxy 帳密自動生成 → 帳號: $NAIVE_USER / 密碼: $NAIVE_PASS"

VLESS_PORT=8081
XHTTP_PORT=8082
NAIVE_PORT=8083

echo ""
log "設定摘要："
echo "  VLESS+WS  : https://$VLESS_HOST (本地埠 $VLESS_PORT, 路徑 $WS_PATH)"
echo "  XHTTP     : https://$XHTTP_HOST (本地埠 $XHTTP_PORT, 路徑 $XHTTP_PATH)"
echo "  NaiveProxy: https://$NAIVE_HOST (本地埠 $NAIVE_PORT)"
echo "  VLESS UUID: $VLESS_UUID"
echo ""
read -p "確認並開始安裝？(y/n): " CONFIRM
[ "$CONFIRM" != "y" ] && [ "$CONFIRM" != "Y" ] && error "已取消安裝"

# ========== 3. 設定 DNS 路由 ==========
log "設定 DNS 路由（自動覆蓋衝突記錄）..."
for HOST in "$VLESS_HOST" "$XHTTP_HOST" "$NAIVE_HOST"; do
    cloudflared tunnel route dns --overwrite-dns "$TUNNEL_ID" "$HOST" >/dev/null 2>&1 \
        || cloudflared tunnel route dns "$TUNNEL_ID" "$HOST" \
        || warn "$HOST DNS 路由失敗，請到 Dashboard 手動建立 CNAME → $TUNNEL_ID.cfargotunnel.com（開啟 Proxied）"
done
log "DNS 路由完成"

# ========== 4. 安裝 Xray ==========
log "步驟 4/9：安裝 Xray-core..."
ARCH=$(uname -m)
case "$ARCH" in
    x86_64)  XRAY_ARCH="64" ; CADDY_ARCH="linux-amd64" ;;
    aarch64) XRAY_ARCH="arm64-v8a" ; CADDY_ARCH="linux-arm64" ;;
    *) error "不支援的架構: $ARCH" ;;
esac

mkdir -p /tmp/xray /usr/local/bin/xray /usr/local/etc/xray
XRAY_URL="https://github.com/XTLS/Xray-core/releases/latest/download/Xray-linux-${XRAY_ARCH}.zip"
wget -qO /tmp/xray/xray.zip "$XRAY_URL" || error "Xray 下載失敗: $XRAY_URL"
command -v unzip >/dev/null || apk add unzip >/dev/null
unzip -o /tmp/xray/xray.zip xray -d /tmp/xray >/dev/null || unzip -o /tmp/xray/xray.zip -d /tmp/xray >/dev/null
mv /tmp/xray/xray /usr/local/bin/xray/xray
chmod +x /usr/local/bin/xray/xray
rm -rf /tmp/xray
log "Xray 已安裝: $(/usr/local/bin/xray/xray version | head -1)"

# ========== 5. 生成 Xray 設定 ==========
log "步驟 5/9：生成 Xray 設定..."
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
log "步驟 6/9：安裝 Caddy（含 forwardproxy 外掛）..."
CADDY_URL="https://caddyserver.com/api/download?os=linux&arch=amd64&p=github.com%2Fcaddyserver%2Fforwardproxy"
[ "$ARCH" = "aarch64" ] && CADDY_URL="https://caddyserver.com/api/download?os=linux&arch=arm64&p=github.com%2Fcaddyserver%2Fforwardproxy"
wget -qO /usr/bin/caddy "$CADDY_URL" || error "Caddy 下載失敗"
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

# ========== 7. 更新 Tunnel config.yml ==========
log "步驟 7/9：更新 /etc/cloudflared/config.yml..."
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

# ========== 8. 建立 OpenRC 服務 ==========
log "步驟 8/9：建立 OpenRC 服務..."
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

# ========== 9. 啟動服務 ==========
log "步驟 9/9：啟動服務..."
rc-service xray start || error "Xray 啟動失敗，檢查 /usr/local/etc/xray/config.json"
rc-service caddy start || warn "Caddy 啟動失敗，NaiveProxy 可能不可用（VLESS 不受影響）"
rc-service cloudflared restart || error "cloudflared 重啟失敗"

# ========== 保存狀態檔 ==========
cat > $INFO_FILE << EOF
TUNNEL_ID=$TUNNEL_ID
CRED_FILE=$CRED_FILE
PUBLIC_HOSTNAME=$VLESS_HOST
ROOT_DOMAIN=$ROOT_DOMAIN
EOF

# ========== 生成分享連結 ==========
VLESS_WS_LINK="vless://${VLESS_UUID}@${VLESS_HOST}:443?encryption=none&security=tls&type=ws&host=${VLESS_HOST}&path=${WS_PATH}#VLESS-WS-${VLESS_HOST}"
VLESS_XHTTP_LINK="vless://${VLESS_UUID}@${XHTTP_HOST}:443?encryption=none&security=tls&type=xhttp&host=${XHTTP_HOST}&path=${XHTTP_PATH}&mode=split#XHTTP-${XHTTP_HOST}"
NAIVE_LINK="https://${NAIVE_USER}:${NAIVE_PASS}@${NAIVE_HOST}:443#NaiveProxy-${NAIVE_HOST}"

# ========== 完成 ==========
echo ""
echo -e "${GREEN}============================================${NC}"
echo -e "${GREEN}           🎉 安裝完成！                   ${NC}"
echo -e "${GREEN}============================================${NC}"
echo ""
echo -e "  📌 ${BLUE}VLESS + WS + TLS${NC}"
echo -e "     地址: $VLESS_HOST   埠: 443"
echo -e "     UUID: $VLESS_UUID   路徑: $WS_PATH   傳輸: ws   TLS: 開啟"
echo ""
echo -e "  📌 ${BLUE}VLESS + XHTTP${NC}"
echo -e "     地址: $XHTTP_HOST   埠: 443"
echo -e "     UUID: $VLESS_UUID   路徑: $XHTTP_PATH   模式: split"
echo ""
echo -e "  📌 ${BLUE}NaiveProxy${NC}"
echo -e "     地址: $NAIVE_HOST   埠: 443"
echo -e "     帳號: $NAIVE_USER   密碼: $NAIVE_PASS"
echo ""
echo -e "  🔗 ${GREEN}分享連結（可直接匯入 v2rayNG / NekoBox / Clash）:${NC}"
echo ""
echo -e "     $VLESS_WS_LINK"
echo ""
echo -e "     $VLESS_XHTTP_LINK"
echo ""
echo -e "     $NAIVE_LINK"
echo ""
echo -e "  📁 設定檔:"
echo -e "     Xray  : /usr/local/etc/xray/config.json"
echo -e "     Caddy : /etc/caddy/Caddyfile"
echo -e "     Tunnel: /etc/cloudflared/config.yml"
echo -e "     狀態檔 : $INFO_FILE"
echo ""
echo -e "  🔧 管理指令: rc-service {xray|caddy|cloudflared} {start|stop|restart|status}"
echo ""
echo -e "  ⚠️  請確認 Cloudflare Dashboard 已開啟:"
echo -e "     Network → WebSockets: ON   Network → gRPC: ON"
echo ""
