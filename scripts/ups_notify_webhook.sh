#!/usr/bin/env bash
# ==============================================================================
# NUT断电/恢复事件Webhook告警脚本模板（支持企业微信/钉钉/飞书）
# 部署方式：
#   1. 复制至 /usr/local/bin/ups_notify_webhook.sh
#   2. chown root:nut /usr/local/bin/ups_notify_webhook.sh && chmod 755 /usr/local/bin/ups_notify_webhook.sh
#   3. 填写下方WEBHOOK_URL，并在/etc/nut/upsmon.conf中取消NOTIFYCMD相关注释后重启nut-monitor
# ==============================================================================
set -uo pipefail

WEBHOOK_URL="https://qyapi.weixin.qq.com/cgi-bin/webhook/send?key=<YOUR_WEBHOOK_KEY>"
UPS_NAME="santak"
HOST_NAME="$(hostname)"
EVENT_TYPE="${NOTIFYTYPE:-UNKNOWN}"
EVENT_MSG="${1:-UPS状态变更}"
NOW_TIME="$(date '+%Y-%m-%d %H:%M:%S')"

CHARGE="$(upsc "${UPS_NAME}" battery.charge 2>/dev/null || echo 'N/A')"
LOAD="$(upsc "${UPS_NAME}" ups.load 2>/dev/null || echo 'N/A')"
RUNTIME="$(upsc "${UPS_NAME}" battery.runtime 2>/dev/null || echo 'N/A')"
STATUS="$(upsc "${UPS_NAME}" ups.status 2>/dev/null || echo 'N/A')"

CONTENT="【山特UPS告警】\n主机：${HOST_NAME}\n时间：${NOW_TIME}\n事件：${EVENT_TYPE}\n详情：${EVENT_MSG}\n状态：${STATUS} | 电量：${CHARGE}% | 负载：${LOAD}% | 续航：${RUNTIME}s"

# 默认按企业微信/钉钉Markdown或Text格式发送（按实际平台调整JSON结构）
curl -sS -m 5 -X POST "${WEBHOOK_URL}" \
    -H 'Content-Type: application/json' \
    -d "{\"msgtype\":\"text\",\"text\":{\"content\":\"${CONTENT}\"}}" >/dev/null 2>&1 || true
