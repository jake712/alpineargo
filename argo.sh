#!/bin/ash
# Cloudflare Tunnel 一鍵安裝腳本（Alpine Linux）
# 支援互動輸入、自動設定檔生成、OpenRC 服務化
# 執行方式: sh cf-tunnel-setup.sh

set -e

# ========== 顏色輸出 ==========
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m' # No Color

log()   { echo -e "${GREEN}[INFO]${NC} $1"; }
warn()  { echo -e "${YELLOW}[WARN]${NC} $1"; }
error() { echo -e "${RED}[ERROR]${NC} $1"; exit 1; }

# ========== 互動輸入 ==========
echo -e "${BLUE}========================================${NC}"
echo -e "${BLUE}  Cloudflare Tunnel 一鍵安裝 (Alpine)   ${NC}"
echo -e "${BLUE}========================================${NC}"
echo ""

# Tunnel 名稱
read -p "請輸入 Tunnel 名稱 (預設 my-tunnel): " TUNNEL_NAME
TUNNEL_NAME=${TUNNEL_NAME:-my-tunnel}

# 對外網域
read -p "請輸入對外網域 (例如 app.yourdomain.com): " PUBLIC_HOSTNAME
[ -z "$PUBLIC_HOSTNAME" ] && error "網域不可為空"

# 本地服務地址
read -p "請輸入本地服務地址 (預設 http://localhost:8080): " LOCAL_SERVICE
LOCAL_SERVICE=${LOCAL_SERVICE:-http://localhost:8080}

echo ""
log "設定摘要："
echo "  Tunnel 名稱 : $TUNNEL_NAME"
echo "  對外網域   : $PUBLIC_HOSTNAME"
echo "  本地服務   : $LOCAL_SERVICE"
echo ""
read -p "確認以上設定並開始安裝？ (y/n): " CONFIRM
[ "$CONFIRM" != "y" ] && [ "$CONFIRM" != "Y" ] && error "已取消安裝"

# ========== 步驟 1：下載 cloudflared ==========
log "步驟 1/7：下載 cloudflared 二進位檔..."
if [ -x /usr/bin/cloudflared ]; then
    warn "cloudflared 已存在，跳過下載"
else
    wget -q https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-linux-amd64 -O /usr/bin/cloudflared \
        || error "下載失敗，請檢查網路連線"
    chmod +x /usr/bin/cloudflared
    log "cloudflared 已安裝至 /usr/bin/cloudflared"
fi
cloudflared --version || error "cloudflared 執行失敗"

# ========== 步驟 2：登入 Cloudflare ==========
log "步驟 2/7：登入 Cloudflare..."
log "終端會顯示一個網址，請複製到本機瀏覽器完成授權。"
echo ""
cloudflared tunnel login || error "登入失敗"
log "授權完成，憑證已儲存至 ~/.cloudflared/cert.pem"

# ========== 步驟 3：建立 Tunnel ==========
log "步驟 3/7：建立 Tunnel '$TUNNEL_NAME'..."
CREATE_OUTPUT=$(cloudflared tunnel create "$TUNNEL_NAME" 2>&1) || error "建立 Tunnel 失敗: $CREATE_OUTPUT"

# 從輸出提取 Tunnel UUID
TUNNEL_ID=$(echo "$CREATE_OUTPUT" | grep -oE '[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}' | head -n 1)
[ -z "$TUNNEL_ID" ] && error "無法取得 Tunnel UUID"

CREDENTIALS_FILE="/root/.cloudflared/${TUNNEL_ID}.json"
[ ! -f "$CREDENTIALS_FILE" ] && error "找不到憑證檔: $CREDENTIALS_FILE"

log "Tunnel UUID: $TUNNEL_ID"
log "憑證檔: $CREDENTIALS_FILE"

# ========== 步驟 4：設定 DNS 路由 ==========
log "步驟 4/7：設定 DNS 路由 $PUBLIC_HOSTNAME -> Tunnel..."
# 嘗試自動建立，若衝突則使用 --overwrite-dns
cloudflared tunnel route dns "$TUNNEL_NAME" "$PUBLIC_HOSTNAME" 2>/dev/null \
    || cloudflared tunnel route dns --overwrite-dns "$TUNNEL_NAME" "$PUBLIC_HOSTNAME" \
    || warn "DNS 路由設定可能有問題，請手動確認 Cloudflare Dashboard"
log "DNS 路由已完成"

# ========== 步驟 5：建立設定檔 ==========
log "步驟 5/7：建立設定檔 /etc/cloudflared/config.yml..."
mkdir -p /etc/cloudflared

# 複製憑證檔到全域目錄
cp "$CREDENTIALS_FILE" /etc/cloudflared/
CREDENTIALS_FILE_NEW="/etc/cloudflared/${TUNNEL_ID}.json"

# 生成 config.yml
cat > /etc/cloudflared/config.yml << EOF
tunnel: $TUNNEL_ID
credentials-file: $CREDENTIALS_FILE_NEW

ingress:
  - hostname: $PUBLIC_HOSTNAME
    service: $LOCAL_SERVICE

  - service: http_status:404
EOF

log "設定檔已生成："
echo "----------------------------------------"
cat /etc/cloudflared/config.yml
echo "----------------------------------------"

# ========== 步驟 6：建立 OpenRC 服務 ==========
log "步驟 6/7：建立 OpenRC 服務..."
cat > /etc/init.d/cloudflared << 'EOF'
#!/sbin/openrc-run

name="cloudflared"
description="Cloudflare Tunnel daemon"
command="/usr/bin/cloudflared"
command_args="tunnel --config /etc/cloudflared/config.yml run"
command_background="yes"
pidfile="/run/${RC_SVCNAME}.pid"

depend() {
    need net
    use logger dns
}
EOF
chmod +x /etc/init.d/cloudflared
log "OpenRC 服務腳本已建立"

# ========== 步驟 7：啟用並啟動服務 ==========
log "步驟 7/7：啟用並啟動服務..."
rc-update add cloudflared default
rc-service cloudflared start || error "服務啟動失敗，請檢查 /etc/cloudflared/config.yml"
rc-service cloudflared status

# ========== 完成 ==========
echo ""
echo -e "${GREEN}========================================${NC}"
echo -e "${GREEN}         🎉 安裝完成！                  ${NC}"
echo -e "${GREEN}========================================${NC}"
echo ""
echo -e "  📌 對外網址  : ${BLUE}https://$PUBLIC_HOSTNAME${NC}"
echo -e "  📁 設定檔    : /etc/cloudflared/config.yml"
echo -e "  📝 Tunnel ID : $TUNNEL_ID"
echo ""
echo -e "  🔧 管理指令："
echo -e "     狀態 : ${YELLOW}rc-service cloudflared status${NC}"
echo -e "     重啟 : ${YELLOW}rc-service cloudflared restart${NC}"
echo -e "     停止 : ${YELLOW}rc-service cloudflared stop${NC}"
echo ""
echo -e "  ⚠️  請確認本地服務正在執行於: ${YELLOW}$LOCAL_SERVICE${NC}"
echo ""
