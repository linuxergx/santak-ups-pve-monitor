# 山特（SANTAK）UPS+Proxmox VE标准化部署与监控方案

> 本文档基于生产/准生产Proxmox VE 8.4环境实测沉淀，面向**无SNMP扩展卡的USB HID接口山特UPS**（以**SANTAK TG-BOX 850**为基准型号），通过开源**NUT（Network UPS Tools）+PeaNUT实时看板+InfluxDB 2时序大屏+Apache CGI页面+PVE虚拟化优雅关机编排**，以零额外硬件成本实现媲美品牌服务器带外管理的断电监控、历史曲线追溯与多虚拟机按序优雅关机能力。

---

## 一、方案背景与核心价值

传统中小企业机房、边缘计算节点或自建虚拟化/Kubernetes环境中，实现断电自动保护通常面临两个痛点：
1. **硬件成本高**：品牌服务器专用管理方案或加装独立SNMP网络管理卡（动辄数百至数千元），远超入门级UPS本身价格。
2. **消费级UPS保护策略粗糙**：自带硬件低电量阈值偏低（通常10%~20%且不可写），虚拟机和数据库尚未完成优雅落盘，电池便已耗尽，极易引发etcd/文件系统损坏。

**本方案核心收益**：
- **零额外硬件投入**：仅需UPS自带USB数据线直连Linux/PVE宿主机。
- **软件级精准控电**：通过NUT的`ignorelb`+`override.battery.charge.low`接管低电阈值（如40%即触发），为多台VM留足安全关机窗口。
- **虚拟化按序优雅停机**：联动PVE `pve-guests.service`与`qemu-guest-agent`，实现**业务节点先关→控制面/数据库后关→宿主机下电**。
- **三层可视化+时序大屏**：PVE本机自带`nut-cgi`兜底监控（80端口），独立轻量LXC节点运行**PeaNUT（8080端口）**提供现代化实时Web UI，并每10秒推送至**InfluxDB 2（8086端口）**实现历史电量/电压/功耗大屏曲线持久化；同时开放标准NUT 3493端口供局域网多机共享或Prometheus采集。

---

## 二、实测基准环境与软件清单

### 2.1 硬件与系统基线

| 项目 | 实测基准配置 |
| :--- | :--- |
| **UPS型号** | SANTAK TG-BOX 850（850VA后备式，USB HID接口） |
| **USB设备标识** | `ID 0463:ffff MGE UPS Systems UPS`（固件`02.08.0010`，MGE HID 1.46协议） |
| **宿主机系统** | Proxmox VE 8.4（`pve-manager 8.4.20`，内核`6.8.12-33-pve`，Debian 12底座） |
| **独立监控节点** | PVE LXC容器（Ubuntu 22.04，2核1G内存，10G磁盘，开启`nesting=1`运行Docker） |
| **虚拟化负载** | 4台运行中Linux VM（含3节点Kubernetes集群）+1台LXC监控容器，日常UPS负载约18%~21%（约143W），满电续航约21~24分钟 |

### 2.2 软件包与容器镜像清单

| 组件/镜像 | 实测版本 | 运行位置 | 作用说明 |
| :--- | :--- | :--- | :--- |
| `nut` / `nut-server` / `nut-client` | `2.8.0-7` | PVE宿主机 | `usbhid-ups`硬件驱动、`upsd`守护进程（`3493`端口）、`upsmon`关机策略引擎 |
| `nut-cgi` + `apache2` | `2.8.0-7` | PVE宿主机 | 宿主机原生轻量兜底Web监控（`80`端口，不依赖Docker） |
| `brandawg93/peanut` | `latest` | LXC监控节点（Docker） | 现代化UPS实时Web UI面板（`8080`端口），并定时将指标写入InfluxDB |
| `influxdb:2` | `2.9.1` | LXC监控节点（Docker） | 时序数据库与历史监控大屏（`8086`端口），持久化电量、电压、功率曲线 |
| `qemu-guest-agent` | 各VM内置 | 各K8s/业务VM | 供PVE宿主机下发系统级优雅关机指令 |

---

## 三、端到端系统架构

![山特UPS+PVE端到端部署与监控架构图](screenshots/00_architecture.png)

### 关键机制说明
1. **为何必须配置`ignorelb`**：山特/伊顿部分USB HID机型内置的低电量标志（LB）触发偏晚。在`ups.conf`开启`ignorelb`并设置`override.battery.charge.low = 40`后，驱动将忽略UPS硬件LB信号，改由NUT在剩余电量≤40%（当前负载下约剩9~10分钟续航）时立即触发关机。
2. **PVE优雅关机倒序机制**：PVE节点关机时会自动调用`pve-guests.service`执行`pvesh create /nodes/localhost/stopall`。未配置`order`的VM最先关闭，随后按`order`数字**从大到小**依次通过`qemu-guest-agent`执行系统内关机，确保集群状态一致。

---

## 四、标准化部署步骤

> 目录下已提供脱敏配置模板（`configs/`）与一键部署脚本（`scripts/install_santak_nut_pve.sh`）。以下为手动分步部署与原理核对流程。

### 第一步：硬件接入与USB识别确认

将山特UPS通过USB线接入PVE宿主机，执行：

```bash
lsusb | grep -iE "0463|eaton|santak|mge"
```

预期输出：
```text
Bus 003 Device 002: ID 0463:ffff MGE UPS Systems UPS
```

![山特TG-BOX 850 USB接入服务器实拍](screenshots/01_hardware.jpg)



### 第二步：安装NUT核心组件与Web监控依赖

```bash
apt update
apt install -y nut nut-cgi apache2
```

### 第三步：下发NUT标准化配置

将本目录`configs/nut/`下的配置文件复制到`/etc/nut/`，并替换其中的`<YOUR_PASSWORD>`为强密码：

1. **`/etc/nut/nut.conf`**：运行模式设为`MODE=standalone`（如需同时管理局域网其他物理机/NAS，可改为`MODE=netserver`）。
2. **`/etc/nut/ups.conf`**：配置山特驱动、VID/PID与40%低电阈值覆盖：
   ```ini
   maxretry = 3
   [santak]
       driver = usbhid-ups
       port = auto
       desc = "SANTAK TG-BOX 850"
       vendorid = "0463"
       productid = "ffff"
       ignorelb
       override.battery.charge.low = 40
   ```
3. **`/etc/nut/upsd.conf`**：配置监听地址（仅本机使用建议`127.0.0.1 3493`；需局域网监控/共享则`0.0.0.0 3493`）。
4. **`/etc/nut/upsd.users`**：创建监控账号（注意权限须为`640`、`root:nut`）。
5. **`/etc/nut/upsmon.conf`**：绑定监控目标、关机命令`/sbin/shutdown -h +0`与轮询间隔（5秒）。
6. **`/etc/nut/hosts.conf`**与**`/etc/nut/upsset.conf`**：配置Web监控展示主机名。

配置权限规范：
```bash
chown -R root:nut /etc/nut
chmod 755 /etc/nut
chmod 644 /etc/nut/nut.conf /etc/nut/ups.conf /etc/nut/hosts.conf /etc/nut/upsset.conf
chmod 640 /etc/nut/upsd.conf /etc/nut/upsd.users /etc/nut/upsmon.conf
```

### 第四步：配置Apache2 + NUT CGI Web监控面板

将`configs/apache2/nut.conf`复制到`/etc/apache2/conf-available/nut.conf`（权限`644`），启用CGI模块与站点配置：

```bash
a2enmod cgid
a2enconf nut
systemctl enable --now apache2
systemctl reload apache2
```

浏览器访问以下地址即可查看实时电压、负载、电量与续航：
- `http://<PVE_IP>/nut/`
- `http://<PVE_IP>/cgi-bin/nut/upsstats.cgi`

![Apache2+NUT CGI宿主机兜底监控页面](screenshots/05_nut_cgi.png)



### 第五步：启动NUT服务并验证数据采集

```bash
systemctl enable --now nut-driver.target nut-server nut-monitor
upsc santak
```

确认输出包含核心字段：`ups.status: OL`、`battery.charge: 100`、`battery.charge.low: 40`、`ups.load`、`battery.runtime`。

### 第六步：配置PVE虚拟机按序优雅关机

1. **虚拟机内安装Guest Agent**（以Ubuntu/Debian为例）：
   ```bash
   apt update && apt install -y qemu-guest-agent
   systemctl enable --now qemu-guest-agent
   ```
2. **PVE侧启用Guest Agent并编排启停顺序**（以3节点K8s集群为例）：
   ```bash
   # 启用QEMU Guest Agent
   qm set 101 --agent 1
   qm set 102 --agent 1
   qm set 103 --agent 1

   # 编排启停顺序：Master(101)先起后关，Worker(102/103)后起先关
   qm set 101 --startup order=1,up=60,down=60
   qm set 102 --startup order=2,down=60
   qm set 103 --startup order=2,down=60

   # 如需来电自动拉起集群，按需开启自启动
   # qm set 101 --onboot 1 && qm set 102 --onboot 1 && qm set 103 --onboot 1
   ```
3. **验证链路**：在PVE Web界面查看各VM`概要`页，只要`IPs`栏正确显示VM内部IP，即证明Guest Agent双向通信正常。

![PVE虚拟机选项配置（启停顺序与QEMU Guest Agent已启用）](screenshots/06_pve_vm_options.png)

![PVE虚拟机概要页显示IPs（验证Guest Agent双向通信生效）](screenshots/07_pve_vm_summary_ip.jpg)

### 第七步：部署独立LXC监控大屏（PeaNUT+InfluxDB 2）

为避免在PVE宿主机直接运行Docker破坏虚拟化底座纯净度，推荐创建一个轻量级Ubuntu 22.04 LXC容器（2核1G内存、10G磁盘，开启`features: nesting=1`、`onboot: 1`、`startup: order=1,down=20`）专门承载大屏监控：

1. **在LXC容器内安装Docker后，使用`scripts/deploy_monitoring_lxc.sh`一键部署**（`docker run`方式，不依赖compose插件），或参考`configs/monitoring/docker-compose.yml`（需compose插件）与`configs/monitoring/peanut_settings.yml`手动启动。
2. **核心数据流**：
   - **PeaNUT（`:8080`）**连接PVE宿主机的`3493`端口读取山特UPS实时状态，并按`INFLUX_INTERVAL: 10`（每10秒）将数据写入InfluxDB 2的`home/ups_data`存储桶。
   - **InfluxDB 2（`:8086`）**持久保存全部历史时序数据，支持在Web端直接构建电压、功耗、负载、电池放电曲线大屏与告警任务。

> [!WARNING]
> **镜像拉取（实测2026-12）**：监控节点直连Docker Hub（`registry-1.docker.io`）超时，`docker pull influxdb:2`/`brandawg93/peanut:latest`默认无法拉取。实测可用加速地址：
> - `docker.m.daocloud.io/library/influxdb:2`（`docker.1ms.run`拉influxdb失败）
> - `docker.1ms.run/brandawg93/peanut:latest`（`docker.m.daocloud.io`拉peanut失败）
>
> 部署时通过`INFLUX_IMAGE=... PEANUT_IMAGE=... bash deploy_monitoring_lxc.sh`指定。公共加速源可用性随时变化，正式交付前建议同步到自建Harbor或离线`docker save`打包。

#### 8086大屏实际数据结构

PeaNUT写入InfluxDB的数据格式（实测）：

| 项 | 值 |
| :--- | :--- |
| Bucket | `ups_data`（保留策略：永久） |
| Measurement | `santak`（即NUT中的UPS名） |
| Tags | `server=ups`、`description=SANTAK TG-BOX 850` |
| Fields | 与`upsc santak`输出一一对应，字段名保留点号，例如`battery.charge`、`battery.runtime`、`ups.load`、`ups.realpower`、`output.voltage`；数值型为`double` |

#### 8086大屏面板构成与导入

现网共2个Dashboard：

| Dashboard | 面板（网格坐标x,y / 宽×高） | 对应字段 |
| :--- | :--- | :--- |
| **实时功率** | 实时功率（0,0 / 6×4） | `ups.realpower` |
| | 实时负载（6,0 / 6×4） | `ups.load` |
| | 电池电量（0,4 / 3×4） | `battery.charge` |
| | 关机电量-设置值（3,4 / 3×4） | `battery.charge.low` |
| | 电池可用时间/s（6,4 / 6×4） | `battery.runtime` |
| **UPS 负载百分比** | UPS 负载百分比（0,0 / 4×4） | `ups.load` |

已从现网直接导出完整Dashboard模板`configs/monitoring/influxdb_dashboard_ups.json`（100%还原现网5个面板的图表类型、配色与Flux查询）。新环境导入方式二选一：
- **Web界面导入（推荐）**：登录`http://<MONITOR_IP>:8086`→`Dashboards`→`Create Dashboard`→`Import Dashboard`，拖入`influxdb_dashboard_ups.json`即可。
- **命令行导入**：
```bash
docker cp influxdb_dashboard_ups.json influxdb:/tmp/
docker exec -e INFLUX_TOKEN=<YOUR_INFLUXDB_TOKEN> influxdb \
  influx apply --org home -f /tmp/influxdb_dashboard_ups.json --force yes
```

手工创建方式（Web界面）：`Dashboards`→`Create Dashboard`→`Add Cell`→`Query Builder`里依次选`ups_data`→`_measurement=santak`→`_field=<字段>`→右上角选图表类型（Graph/Gauge/Single Stat）→`Save`。

![PeaNUT现代化实时监控看板](screenshots/04_peanut.png)

![InfluxDB 2实时功率与历史趋势监控大屏](screenshots/02_influxdb_dashboard.png)

![InfluxDB 2面板Query Builder查询配置示例](screenshots/03_influxdb_cell_query.png)

#### 三套监控入口定位对照

| 监控入口 | 访问地址示例 | 核心定位 |
| :--- | :--- | :--- |
| **InfluxDB 2历史大屏** | `http://<MONITOR_IP>:8086` | 长期时序数据落盘、历史放电/负载/电压波动大屏可视化 |
| **PeaNUT实时看板** | `http://<MONITOR_IP>:8080` | 现代化UI实时监控面板，并作为NUT→InfluxDB采集桥接器 |
| **Apache2+nut-cgi** | `http://<PVE_IP>/nut/` | 宿主机原生兜底页面，即便LXC/Docker未启动也能查看UPS状态 |

---

## 五、联调验证与日常巡检

将`scripts/check_ups_health.sh`上传至PVE宿主机（`chmod 755`）执行，可一键校验：
- USB设备识别状态
- NUT三大服务与Apache2服务状态
- 实时市电状态、电量、负载、预估续航及40%阈值生效状态
- `pve-guests.service`与各运行中VM的`agent`/`startup`配置

**安全干跑测试建议（不中断业务）**：
- 拔掉UPS市电插头模拟断电，观察`upsc santak`中`ups.status`由`OL`变为`OB DISCHRG`，Web页面同步刷新后插回市电恢复`OL`。
- **切勿在生产时段直接执行`upsmon -c fsd`**，该命令会立即触发真实强制关机流程。

![UPS与PVE优雅关机链路巡检脚本输出](screenshots/08_check_health.jpg)



---

## 六、生产安全加固建议

1. **网络访问控制**：若`upsd.conf`监听`0.0.0.0:3493`，建议通过PVE防火墙或`iptables`仅放行内网监控网段访问`3493`端口。
2. **Web面板防护**：`upsset.conf`开启`I_HAVE_SECURED_MY_CGI_DIRECTORY`后允许通过Web执行管理操作，生产环境务必在Apache的`/etc/apache2/conf-available/nut.conf`中为`/usr/lib/cgi-bin/nut`配置Basic Auth认证或限制内网源IP访问；若仅需只读展示，建议注释掉`upsset.conf`内容。
3. **进阶监控与告警**：如需接入企业级Prometheus+Grafana与钉钉/企微/飞书告警，参见[docs/prometheus_monitoring_guide.md](docs/prometheus_monitoring_guide.md)与[scripts/ups_notify_webhook.sh](scripts/ups_notify_webhook.sh)。

---

## 七、目录文件清单

```text
山特UPS_PVE部署与监控方案/
├── README.md                              # 本方案总文档
├── configs/
│   ├── nut/                               # NUT标准配置模板（已脱敏）
│   │   ├── nut.conf
│   │   ├── ups.conf
│   │   ├── upsd.conf
│   │   ├── upsd.users
│   │   ├── upsmon.conf
│   │   ├── hosts.conf
│   │   └── upsset.conf
│   ├── apache2/
│   │   └── nut.conf                       # Apache2 NUT CGI映射配置
│   └── monitoring/
│       ├── docker-compose.yml             # PeaNUT + InfluxDB 2容器编排模板（需compose插件）
│       ├── peanut_settings.yml            # PeaNUT采集与InfluxDB写入配置模板
│       └── influxdb_dashboard_ups.json    # 8086大屏现网导出模板（Web直接Import或influx apply导入）
├── screenshots/                           # 架构图与正文嵌入的实测截图
├── scripts/
│   ├── install_santak_nut_pve.sh          # PVE宿主机NUT+CGI一键部署脚本
│   ├── deploy_monitoring_lxc.sh           # LXC监控节点PeaNUT+InfluxDB 2一键部署脚本
│   ├── check_ups_health.sh                # UPS与PVE关机链路巡检脚本
│   └── ups_notify_webhook.sh              # 断电/恢复Webhook告警脚本模板
└── docs/
    └── prometheus_monitoring_guide.md     # Prometheus + Grafana进阶监控指南
```
