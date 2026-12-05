# 进阶监控扩展指南：对接Prometheus与Grafana

> 本章为**可选扩展**，基准环境未部署，内容未在现网实测。

当前基准方案已通过`upsd`在`3493`端口暴露标准NUT协议。如果已有**Prometheus+Grafana**体系，可通过开源**`druggeri/nut_exporter`**零侵入采集。

---

## 一、运行nut_exporter

```bash
docker run -d \
  --name nut-exporter \
  --restart unless-stopped \
  -p 9199:9199 \
  ghcr.io/druggeri/nut_exporter:latest \
  --nut.server=<PVE_IP> \
  --nut.vars_enable="battery.charge,battery.charge.low,battery.runtime,ups.load,ups.realpower,ups.status,output.voltage"
```

验证：
```bash
curl -s "http://127.0.0.1:9199/ups_metrics?ups=santak" | grep "^network_ups_tools_"
```

---

## 二、Prometheus抓取配置

```yaml
scrape_configs:
  - job_name: 'santak-ups-nut'
    scrape_interval: 15s
    metrics_path: /ups_metrics
    params:
      ups: ['santak']
    static_configs:
      - targets: ['<EXPORTER_IP>:9199']
        labels:
          ups_model: 'SANTAK-TG-BOX-850'
          host: 'pve'
```

---

## 三、推荐告警规则

```yaml
groups:
  - name: santak-ups-alerts
    rules:
      - alert: UPSOnBattery
        expr: network_ups_tools_ups_status{flag="OB"} == 1
        for: 15s
        labels:
          severity: warning
        annotations:
          summary: "山特UPS切换至电池供电（市电中断）"

      - alert: UPSBatteryLow
        expr: network_ups_tools_battery_charge <= 50
        for: 30s
        labels:
          severity: critical
        annotations:
          summary: "山特UPS剩余电量低于50%，接近40%自动关机阈值"

      - alert: UPSLoadHigh
        expr: network_ups_tools_ups_load > 80
        for: 2m
        labels:
          severity: warning
        annotations:
          summary: "山特UPS负载超过80%"

      - alert: UPSExporterDown
        expr: up{job="santak-ups-nut"} == 0
        for: 1m
        labels:
          severity: critical
        annotations:
          summary: "无法从nut_exporter采集UPS数据"
```

---

## 四、Grafana看板

`druggeri/nut_exporter`仓库自带配套Grafana Dashboard JSON，也可在grafana.com搜索“NUT”选择社区模板导入。导入前确认模板使用的指标前缀为`network_ups_tools_`。
