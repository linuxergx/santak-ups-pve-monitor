#!/usr/bin/env bash
# ==============================================================================
# 山特UPS + PVE优雅关机链路一键巡检脚本（纯只读，无任何配置修改）
# 用法：chmod 755 check_ups_health.sh && ./check_ups_health.sh [ups_name]
# ==============================================================================
set -uo pipefail

UPS_NAME="${1:-santak}"

echo "================================================================"
echo "  山特UPS + PVE优雅关机链路巡检报告 ($(date '+%Y-%m-%d %H:%M:%S'))"
echo "================================================================"

echo ""
echo "[1] USB设备识别"
if lsusb | grep -qiE "0463:|eaton|santak|mge"; then
    lsusb | grep -iE "0463:|eaton|santak|mge"
else
    echo "  [FAIL] 未识别到山特/伊顿USB UPS设备！"
fi

echo ""
echo "[2] 核心服务状态"
for svc in "nut-driver@${UPS_NAME}.service" "nut-server.service" "nut-monitor.service" "apache2.service" "pve-guests.service"; do
    state="$(systemctl is-active "${svc}" 2>/dev/null || echo 'unknown')"
    enabled="$(systemctl is-enabled "${svc}" 2>/dev/null || echo 'unknown')"
    printf "  %-32s active=%-10s enabled=%s\n" "${svc}" "${state}" "${enabled}"
done

echo ""
echo "[3] UPS实时运行指标 (upsc ${UPS_NAME})"
if upsc "${UPS_NAME}" >/dev/null 2>&1; then
    upsc "${UPS_NAME}" 2>/dev/null | grep -E "^(device\.model|ups\.firmware|ups\.status|battery\.charge|battery\.charge\.low|battery\.runtime|ups\.load|ups\.realpower|output\.voltage|driver\.flag\.ignorelb):" | sed 's/^/  /'
    RT="$(upsc "${UPS_NAME}" battery.runtime 2>/dev/null || echo 0)"
    CH="$(upsc "${UPS_NAME}" battery.charge 2>/dev/null || echo 0)"
    LOW="$(upsc "${UPS_NAME}" battery.charge.low 2>/dev/null || echo 0)"
    echo "  ------------------------------------------------------------"
    echo "  预估满电/当前续航：约 $((RT / 60)) 分钟 (${RT}秒)，触发关机阈值：${LOW}%"
    if [[ "${CH}" -le "${LOW}" ]]; then
        echo "  [WARN] 当前电量(${CH}%)已低于或等于关机阈值(${LOW}%)！"
    fi
else
    echo "  [FAIL] 无法从upsd获取${UPS_NAME}数据，请检查驱动与upsd服务。"
fi

echo ""
echo "[4] PVE运行中虚拟机优雅关机就绪度检查"
if command -v qm >/dev/null 2>&1; then
    while read -r vmid name status _; do
        [[ "${vmid}" == "VMID" || -z "${vmid}" ]] && continue
        [[ "${status}" != "running" ]] && continue
        cfg="$(qm config "${vmid}" 2>/dev/null)"
        agent="$(echo "${cfg}" | awk -F': ' '/^agent:/{print $2}')"
        startup="$(echo "${cfg}" | awk -F': ' '/^startup:/{print $2}')"
        onboot="$(echo "${cfg}" | awk -F': ' '/^onboot:/{print $2}')"
        flag="OK"
        [[ -z "${agent}" || "${agent}" == "0" ]] && flag="WARN:未启用GuestAgent"
        printf "  VM %-4s %-22s agent=%-4s onboot=%-3s startup=%-22s [%s]\n" \
            "${vmid}" "${name}" "${agent:-0}" "${onboot:-0}" "${startup:-order=any}" "${flag}"
    done < <(qm list)
else
    echo "  [INFO] 当前主机非PVE环境，跳过VM检查。"
fi

echo ""
echo "[5] LXC大屏监控容器状态（PeaNUT + InfluxDB 2）"
if command -v pct >/dev/null 2>&1; then
    MON_CT="$(pct list | awk '$2=="running" {print $1}' | head -n 5)"
    found_mon=0
    for ctid in ${MON_CT}; do
        if pct exec "${ctid}" -- docker ps --format '{{.Names}} {{.Status}}' 2>/dev/null | grep -qiE "peanut|influxdb"; then
            found_mon=1
            echo "  LXC ${ctid} 监控容器："
            pct exec "${ctid}" -- docker ps --format '    {{.Names}}\t{{.Image}}\t{{.Status}}' 2>/dev/null | grep -iE "peanut|influxdb"
        fi
    done
    [[ "${found_mon}" -eq 0 ]] && echo "  [INFO] 未在运行中LXC检测到PeaNUT/InfluxDB容器。"
fi

echo ""
echo "[6] 宿主机监听端口确认"
ss -tlnp 2>/dev/null | grep -E ":(3493|80|8006)[[:space:]]" | awk '{print "  "$4" -> "$6}'
echo "================================================================"
