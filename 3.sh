#!/bin/ash
# ============================================================
# Cloudflare Tunnel 一鍵安裝腳本（Alpine Linux）- 優化版
# 支援：互動輸入 / h2mux / region 選擇 / 架構偵測 / OpenRC
# 執行方式: sh cf-tunnel-setup.sh
# ============================================================
set -e

# ========== 顏色輸出 ==========
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
BLUE='\033[0;34m'; CYAN='\033[0;36m'; NC='\033[0m'

log()   { echo -e "${GREEN}[INFO]${NC} $1"; }
warn()  { echo -e "${YELLOW}[WARN]${NC} $1"; }
error() { echo -e "${RED}[ERROR]${NC} $1"; exit 1; }
ask()   { printf "%b" "${BLUE}$1${NC}"; read ANSWER; }

# ========== 需 root 權限 ==========
[ "$(id -u)" -ne 0 ] && error "請以 root 執行此腳本"

# ========== 偵測架構 ==========
ARCH=$(uname -m)
case "$ARCH" in
    x86_64)  CF_ARCH="amd64" ;;
    aarch64) CF_ARCH="arm64" ;;
    *) error "不支援的架構: $ARCH" ;;
esac

# ========== 互動輸入 ==========
echo -e "${CYAN}========================================${NC}"
echo -e "${CYAN} Cloudflare Tunnel 一鍵安裝 (Alpine)    ${NC}"
echo -e "${CYAN} 架構偵測 : $ARCH -> $CF_ARCH           ${NC}"
echo -e "${CYAN}========================================${NC}"
echo ""

ask "請輸入 Tunnel 名稱 (預設 my-tunnel): "
TUNNEL_NAME=${ANSWER:-my-tunnel}

ask "請輸入對外網域 (例如 app.yourdomain.com): "
PUBLIC_HOSTNAME="$ANSWER"
[ -z "$PUBLIC_HOSTNAME" ] && error "網域不可為空"

ask "請輸入本地服務地址 (預設 http://localhost:8080): "
LOCAL_SERVICE=${ANSWER:-http://localhost:8080}

echo ""
echo -e "${BLUE}選擇 Tunnel 傳輸協議：${NC}"
echo "  1) h2mux  - HTTP/2 多工，延遲穩定，適合 NAT/UDP 被 QoS 的機器 (推薦)"
echo "  2) quic   - 預設，UDP 傳輸，UDP 暢通時略快"
echo "  3) auto   - 由 cloudflared 自動嘗試"
ask "請選擇 (預設 1): "
case "$ANSWER" in
    2) PROTOCOL="quic" ;;
    3) PROTOCOL="auto" ;;
    *) PROTOCOL="h2mux" ;;
esac

echo ""
echo -e "${BLUE}選擇強制區域 (可降低繞路延遲)：${NC}"
echo "  1) 不指定 - 自動就近 (推薦亞太 VPS)"
echo "  2) us     - 美國區域"
ask "請選擇 (預設 1): "
case "$ANSWER" in
    2) REGION_ARG="--region us" ;;
    *) REGION_ARG="" ;;
esac

echo ""
log "設定摘要："
echo "  Tunnel 名稱 : $TUNNEL_NAME"
echo "  對外網域    : $PUBLIC_HOSTNAME"
echo "  本地服務    : $LOCAL_SERVICE"
echo "  傳輸協議    : $PROTOCOL"
echo "  強制區域    : ${REGION_ARG:--自動-}"
echo ""
ask "確認以上設定並開始安裝？ (y/n): "
[ "$ANSWER" != "y" ] && [ "$ANSWER" != "Y" ] && error "已取消安裝"

# ========== 步驟 1：下載 cloudflared ==========
log "步驟 1/7：下載 cloudflared ($CF_ARCH)..."
if [ -x /usr/bin/cloudflared ]; then
    warn "cloudflared 已存在，跳過下載"
else
    wget -q "https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-linux-${CF_ARCH}" \
        -O /usr/bin/cloudflared \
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

CERT_FILE="$HOME/.cloudflared/cert.pem"
[ ! -f "$CERT_FILE" ] && error "找不到授權憑證: $CERT_FILE"
log "授權完成，憑證已儲存至 $CERT_FILE"

# ========== 步驟 3：建立 Tunnel ==========
log "步驟 3/7：建立 Tunnel '$TUNNEL_NAME'..."
CREATE_OUTPUT=$(cloudflared tunnel create "$TUNNEL_NAME" 2>&1) \
    || error "建立 Tunnel 失敗: $CREATE_OUTPUT"

TUNNEL_ID=$(echo "$CREATE_OUTPUT" | grep -oE '[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}' | head -n 1)
[ -z "$TUNNEL_ID" ] && error "無法取得 Tunnel UUID"

CREDENTIALS_FILE="$HOME/.cloudflared/${TUNNEL_ID}.json"
[ ! -f "$CREDENTIALS_FILE" ] && error "找不到憑證檔: $CREDENTIALS_FILE"
log "Tunnel UUID : $TUNNEL_ID"
log "憑證檔      : $CREDENTIALS_FILE"

# ========== 步驟 4：設定 DNS 路由 ==========
log "步驟 4/7：設定 DNS 路由 $PUBLIC_HOSTNAME -> Tunnel..."
cloudflared tunnel route dns --overwrite-dns "$TUNNEL_NAME" "$PUBLIC_HOSTNAME" \
    || warn "DNS 路由設定可能有問題，請手動確認 Cloudflare Dashboard"
log "DNS 路由已完成"

# ========== 步驟 5：建立設定檔 ==========
log "步驟 5/7：建立設定檔 /etc/cloudflared/config.yml..."
mkdir -p /etc/cloudflared
cp "$CREDENTIALS_FILE" /etc/cloudflared/
CREDENTIALS_FILE_NEW="/etc/cloudflared/${TUNNEL_ID}.json"

cat > /etc/cloudflared/config.yml << EOF
tunnel: $TUNNEL_ID
credentials-file: $CREDENTIALS_FILE_NEW
protocol: $PROTOCOL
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
cat > /etc/init.d/cloudflared << EOF
#!/sbin/openrc-run
name="cloudflared"
description="Cloudflare Tunnel daemon"
command="/usr/bin/cloudflared"
command_args="tunnel --config /etc/cloudflared/config.yml $REGION_ARG run"
command_background="yes"
pidfile="/run/\${RC_SVCNAME}.pid"
output_log="/var/log/cloudflared.log"
error_log="/var/log/cloudflared.err"
depend() {
    need net
    use logger dns
}
EOF
chmod +x /etc/init.d/cloudflared
log "OpenRC 服務腳本已建立（日誌輸出至 /var/log/cloudflared.log）"

# ========== 步驟 7：啟用並啟動服務 ==========
log "步驟 7/7：啟用並啟動服務..."
rc-update add cloudflared default
rc-service cloudflared start || error "服務啟動失敗，請檢查 /var/log/cloudflared.err"
sleep 2
rc-service cloudflared status
tail -n 5 /var/log/cloudflared.log 2>/dev/null

# ========== 完成 ==========
echo ""
echo -e "${GREEN}========================================${NC}"
echo -e "${GREEN} 🎉 安裝完成！                            ${NC}"
echo -e "${GREEN}========================================${NC}"
echo ""
echo -e " 📌 對外網址   : ${CYAN}https://$PUBLIC_HOSTNAME${NC}"
echo -e " 📁 設定檔     : /etc/cloudflared/config.yml"
echo -e " 📝 Tunnel ID  : $TUNNEL_ID"
echo -e " 🚀 傳輸協議   : $PROTOCOL"
echo ""
echo -e " ${YELLOW}── 後續必做檢查（Cloudflare Dashboard）──${NC}"
echo -e " 1. Network → WebSockets : ${GREEN}On${NC}"
echo -e " 2. SSL/TLS → 模式       : ${GREEN}Full${NC} (不必 Full strict)"
echo -e " 3. 確認 DNS 記錄為橙色雲朵 ☁️ (Proxied)"
echo ""
echo -e " ${YELLOW}── VLESS-ws 客戶端配置範本 ──${NC}"
echo -e " 地址   : ${CYAN}先填 $PUBLIC_HOSTNAME 測通${NC}"
echo -e "          ${GREEN}之後換成 CF 优选 IP 可大幅降低延遲${NC}"
echo -e " 埠     : 443"
echo -e " 傳輸   : ws  (path 需與你 VLESS 服務端一致)"
echo -e " TLS    : 開啟 (CF 邊緣自動提供證書)"
echo -e " SNI/Host: $PUBLIC_HOSTNAME"
echo ""
echo -e " 🔧 管理指令："
echo -e "  狀態 : ${YELLOW}rc-service cloudflared status${NC}"
echo -e "  重啟 : ${YELLOW}rc-service cloudflared restart${NC}"
echo -e "  停止 : ${YELLOW}rc-service cloudflared stop${NC}"
echo -e "  日誌 : ${YELLOW}tail -f /var/log/cloudflared.log${NC}"
echo ""
echo -e " ⚠️ 請確認本地服務 (如 Xray) 正在執行於: ${YELLOW}$LOCAL_SERVICE${NC}"
echo -e " ${YELLOW}💡 延遲優化提示：客戶端地址用 CloudflareSpeedTest 优选 IP，${NC}"
echo -e " ${YELLOW}   SNI 填 $PUBLIC_HOSTNAME，可降低 50%+ 延遲${NC}"
echo ""
