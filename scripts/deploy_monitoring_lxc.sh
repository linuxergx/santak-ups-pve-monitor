#!/usr/bin/env bash
# ==============================================================================
# 独立监控节点（PVE LXC / Ubuntu 22.04）一键部署 PeaNUT + InfluxDB 2
# 用法：PVE_IP=192.168.1.5 MONITOR_IP=192.168.1.200 bash deploy_monitoring_lxc.sh
#
# 说明：
#   1. 基准环境Docker 29.x未安装compose插件，本脚本统一使用docker run，不依赖docker compose。
#   2. 国内网络直连Docker Hub经常不通（实测registry-1.docker.io超时），可通过
#      INFLUX_IMAGE / PEANUT_IMAGE 指定镜像加速地址，实测可用组合（2026-12）：
#        INFLUX_IMAGE=docker.m.daocloud.io/library/influxdb:2
#        PEANUT_IMAGE=docker.1ms.run/brandawg93/peanut:latest
#      公共加速源可用性会变化，部署前请先docker pull验证。
# ==============================================================================
set -euo pipefail

PVE_IP="${PVE_IP:-192.168.1.5}"
MONITOR_IP="${MONITOR_IP:-$(hostname -I | awk '{print $1}')}"
INFLUX_IMAGE="${INFLUX_IMAGE:-influxdb:2}"
PEANUT_IMAGE="${PEANUT_IMAGE:-brandawg93/peanut:latest}"
INFLUX_ORG="${INFLUX_ORG:-home}"
INFLUX_BUCKET="${INFLUX_BUCKET:-ups_data}"
INFLUX_USER="${INFLUX_USER:-admin}"
INFLUX_PASS="${INFLUX_PASS:-$(tr -dc 'A-Za-z0-9' </dev/urandom | head -c 16 || true)}"
INFLUX_TOKEN="${INFLUX_TOKEN:-$(tr -dc 'A-Za-z0-9' </dev/urandom | head -c 48 || true)}"

if [[ $EUID -ne 0 ]]; then
    echo "[ERROR] 请使用root权限运行本脚本。" >&2
    exit 1
fi

if ! command -v docker >/dev/null 2>&1; then
    echo "[ERROR] 未检测到Docker，请先安装Docker（LXC需开启features: nesting=1）。" >&2
    exit 1
fi

for name in influxdb peanut; do
    if docker ps -a --format '{{.Names}}' | grep -qx "${name}"; then
        echo "[ERROR] 已存在名为${name}的容器，为避免覆盖现有数据，请先确认后手动删除。" >&2
        exit 1
    fi
done

echo "[1/5] 拉取镜像..."
docker pull "${INFLUX_IMAGE}"
docker pull "${PEANUT_IMAGE}"

echo "[2/5] 创建持久化目录并设置权限..."
mkdir -p /opt/peanut/config /opt/influxdb/config /opt/influxdb/data
chmod 755 /opt/peanut /opt/peanut/config /opt/influxdb /opt/influxdb/config /opt/influxdb/data
# PeaNUT容器以UID 1000运行，需要/opt/peanut/config写权限
chown -R 1000:1000 /opt/peanut/config

echo "[3/5] 启动InfluxDB 2并自动初始化组织/Bucket/Token..."
docker run -d \
    --name influxdb \
    --restart unless-stopped \
    -p 8086:8086 \
    -v /opt/influxdb/config:/etc/influxdb2 \
    -v /opt/influxdb/data:/var/lib/influxdb2 \
    -e DOCKER_INFLUXDB_INIT_MODE=setup \
    -e DOCKER_INFLUXDB_INIT_USERNAME="${INFLUX_USER}" \
    -e DOCKER_INFLUXDB_INIT_PASSWORD="${INFLUX_PASS}" \
    -e DOCKER_INFLUXDB_INIT_ORG="${INFLUX_ORG}" \
    -e DOCKER_INFLUXDB_INIT_BUCKET="${INFLUX_BUCKET}" \
    -e DOCKER_INFLUXDB_INIT_ADMIN_TOKEN="${INFLUX_TOKEN}" \
    "${INFLUX_IMAGE}"

echo "       等待InfluxDB就绪..."
for _ in $(seq 1 30); do
    if curl -sf "http://127.0.0.1:8086/health" >/dev/null 2>&1; then
        break
    fi
    sleep 2
done

echo "[4/5] 生成PeaNUT配置并启动..."
cat >/opt/peanut/config/settings.yml <<EOF
NUT_SERVERS:
  - NAME: ups
    HOST: ${PVE_IP}
    PORT: 3493
    USERNAME: ''
    PASSWORD: ''
    DISABLED: false
INFLUX_HOST: http://${MONITOR_IP}:8086
INFLUX_TOKEN: ${INFLUX_TOKEN}
INFLUX_ORG: ${INFLUX_ORG}
INFLUX_BUCKET: ${INFLUX_BUCKET}
INFLUX_INTERVAL: 10
DATE_FORMAT: YYYY/MM/DD
TIME_FORMAT: 24-hour
DASHBOARD_SECTIONS:
  - key: KPIS
    enabled: true
  - key: CHARTS
    enabled: true
  - key: VARIABLES
    enabled: true
DISABLE_VERSION_CHECK: false
TEMPERATURE_UNIT: celsius
EOF
chown 1000:1000 /opt/peanut/config/settings.yml
chmod 600 /opt/peanut/config/settings.yml

docker run -d \
    --name peanut \
    --restart unless-stopped \
    -p 8080:8080 \
    -e WEB_PORT=8080 \
    -e AUTH_DISABLED=true \
    -v /opt/peanut/config:/config \
    "${PEANUT_IMAGE}"

echo "[5/5] 验证..."
sleep 5
docker ps --format 'table {{.Names}}\t{{.Image}}\t{{.Status}}' | grep -E "NAMES|influxdb|peanut"

echo ""
echo "==================== 部署完成 ===================="
echo "PeaNUT实时看板：http://${MONITOR_IP}:8080"
echo "InfluxDB 2大屏：http://${MONITOR_IP}:8086"
echo "InfluxDB管理员：${INFLUX_USER} / ${INFLUX_PASS}"
echo "InfluxDB Token：${INFLUX_TOKEN}"
echo "下一步：登录8086，Dashboards -> Import Dashboard，导入configs/monitoring/influxdb_dashboard_ups.json"
echo "================================================="
