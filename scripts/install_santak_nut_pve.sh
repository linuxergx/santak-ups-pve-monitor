#!/usr/bin/env bash
# ==============================================================================
# 山特（SANTAK）USB HID UPS + Proxmox VE 一键标准化部署脚本
# 适用环境：Proxmox VE 8.x / Debian 12 + SANTAK TG-BOX 850 (VID:0463 PID:ffff)
# 功能：自动安装NUT核心组件与Apache2 Web看板、生成标准配置、启动服务并验证
# ==============================================================================
set -euo pipefail

# -------------------- 可自定义参数（支持通过环境变量覆盖） --------------------
UPS_NAME="${UPS_NAME:-santak}"
UPS_DESC="${UPS_DESC:-SANTAK TG-BOX 850}"
UPS_VENDORID="${UPS_VENDORID:-0463}"
UPS_PRODUCTID="${UPS_PRODUCTID:-ffff}"
LOW_BATT_PCT="${LOW_BATT_PCT:-40}"
NUT_MODE="${NUT_MODE:-standalone}"          # standalone 或 netserver
NUT_LISTEN="${NUT_LISTEN:-0.0.0.0}"         # 仅本机可改为 127.0.0.1
NUT_PORT="${NUT_PORT:-3493}"
NUT_USER="${NUT_USER:-monuser}"
NUT_PASS="${NUT_PASS:-$(tr -dc 'A-Za-z0-9' </dev/urandom | head -c 16)}"
ENABLE_WEB_CGI="${ENABLE_WEB_CGI:-true}"
# ------------------------------------------------------------------------------

if [[ $EUID -ne 0 ]]; then
    echo "[ERROR] 请使用root权限运行本脚本。" >&2
    exit 1
fi

echo "[1/6] 检查山特UPS USB设备接入状态..."
if ! lsusb | grep -qi "${UPS_VENDORID}:${UPS_PRODUCTID}"; then
    echo "[WARN] 未检测到VID:PID=${UPS_VENDORID}:${UPS_PRODUCTID}的USB设备，请确认USB线已插紧。"
    echo "       如需适配其他山特型号，可通过 UPS_VENDORID/UPS_PRODUCTID 环境变量指定。"
    read -r -p "是否仍继续安装配置？(y/N): " confirm
    [[ "${confirm,,}" == "y" ]] || exit 1
else
    lsusb | grep -i "${UPS_VENDORID}:${UPS_PRODUCTID}"
fi

echo "[2/6] 安装NUT核心组件与Web监控依赖..."
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
if [[ "${ENABLE_WEB_CGI}" == "true" ]]; then
    apt-get install -y nut nut-cgi apache2
else
    apt-get install -y nut
fi

echo "[3/6] 备份原有/etc/nut配置并写入标准配置..."
BACKUP_DIR="/etc/nut.bak.$(date +%Y%m%d_%H%M%S)"
if [[ -d /etc/nut ]]; then
    cp -a /etc/nut "${BACKUP_DIR}"
    echo "       旧配置已备份至：${BACKUP_DIR}"
fi

mkdir -p /etc/nut

cat >/etc/nut/nut.conf <<EOF
MODE=${NUT_MODE}
EOF

cat >/etc/nut/ups.conf <<EOF
maxretry = 3

[${UPS_NAME}]
    driver = usbhid-ups
    port = auto
    desc = "${UPS_DESC}"
    vendorid = "${UPS_VENDORID}"
    productid = "${UPS_PRODUCTID}"
    ignorelb
    override.battery.charge.low = ${LOW_BATT_PCT}
EOF

cat >/etc/nut/upsd.conf <<EOF
LISTEN ${NUT_LISTEN} ${NUT_PORT}
EOF

cat >/etc/nut/upsd.users <<EOF
[${NUT_USER}]
    password = ${NUT_PASS}
    upsmon master
EOF

cat >/etc/nut/upsmon.conf <<EOF
MINSUPPLIES 1
SHUTDOWNCMD "/sbin/shutdown -h +0"
POLLFREQ 5
POLLFREQALERT 5
HOSTSYNC 15
DEADTIME 15
POWERDOWNFLAG /etc/killpower
RBWARNTIME 43200
NOCOMMWARNTIME 300
FINALDELAY 5
MONITOR ${UPS_NAME}@localhost 1 ${NUT_USER} ${NUT_PASS} primary
EOF

if [[ "${ENABLE_WEB_CGI}" == "true" ]]; then
    cat >/etc/nut/hosts.conf <<EOF
MONITOR ${UPS_NAME}@localhost "${UPS_DESC}"
EOF
fi

echo "[4/6] 设置目录与文件权限..."
chown -R root:nut /etc/nut
chmod 755 /etc/nut
chmod 644 /etc/nut/nut.conf /etc/nut/ups.conf
[[ -f /etc/nut/hosts.conf ]] && chmod 644 /etc/nut/hosts.conf
# 包含监控密码的文件按NUT安全基线设为640(root:nut)
chmod 640 /etc/nut/upsd.conf /etc/nut/upsd.users /etc/nut/upsmon.conf

if [[ "${ENABLE_WEB_CGI}" == "true" ]]; then
    echo "[5/6] 配置Apache2 + NUT CGI Web监控面板..."
    cat >/etc/apache2/conf-available/nut.conf <<'EOF'
# 映射NUT静态资源
Alias /nut /usr/share/nut/www

<Directory "/usr/share/nut/www">
    Options Indexes FollowSymLinks
    AllowOverride None
    Require all granted
</Directory>

# 映射NUT CGI监控目录
<Directory "/usr/lib/cgi-bin/nut">
    AllowOverride None
    Options +ExecCGI
    AddHandler cgi-script .cgi
    Require all granted
</Directory>
EOF
    chmod 644 /etc/apache2/conf-available/nut.conf
    a2enmod cgid >/dev/null
    a2enconf nut >/dev/null
    systemctl enable --now apache2
    systemctl reload apache2
else
    echo "[5/6] 已跳过Web CGI配置。"
fi

echo "[6/6] 启动NUT守护进程并验证..."
systemctl daemon-reload
systemctl enable --now nut-driver.target nut-server nut-monitor
systemctl restart nut-driver@"${UPS_NAME}".service nut-server nut-monitor || true
sleep 2

echo ""
echo "==================== 部署完成，当前UPS关键指标 ===================="
upsc "${UPS_NAME}" 2>/dev/null | grep -E "^(device\.model|ups\.status|battery\.charge|battery\.runtime|ups\.load|ups\.realpower|output\.voltage):" || echo "[WARN] 暂时无法读取upsc数据，请检查USB连接或查看journalctl -u nut-driver@${UPS_NAME}"
echo "=================================================================="
echo "NUT监控账号：${NUT_USER}"
echo "NUT监控密码：${NUT_PASS}（已写入/etc/nut/upsd.users与upsmon.conf）"
if [[ "${ENABLE_WEB_CGI}" == "true" ]]; then
    HOST_IP="$(hostname -I | awk '{print $1}')"
    echo "Web监控地址：http://${HOST_IP}/nut/"
    echo "CGI状态页面：http://${HOST_IP}/cgi-bin/nut/upsstats.cgi"
fi
