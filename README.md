# 混合 IT 环境运维监控平台（Hybrid IT Monitoring Platform）

面向**信创过渡期**「VMware 虚拟化存量 + 国产化服务器」的混合架构，提供采集、存储、可视化、告警的一体化监控方案。以 Telegraf + InfluxDB + Grafana 为主栈，在 VMware Workstation 上搭建多节点仿真环境完整复现。

> 毕业设计项目（计算机科学与技术，2027 届）的工程实现部分。仓库内 IP、用户名、凭据均已脱敏，可直接对照部署。

## 解决的问题

政企信创改造不会一次性替换全部存量资源，会长期处于“VMware 虚拟化 + 国产服务器”并存的过渡期。传统监控工具各自为政：虚拟化一套、硬件带外一套、操作系统一套，运维人员需要在多个系统间切换，故障定位效率低。

本项目将三类资源的指标统一写入**同一个时序库、同一套数据模型**，在一张大盘上呈现。

## 架构

```
┌───────────────┐
│  vCenter/ESXi │──┐  pyVmomi (SOAP)
└───────────────┘  │
┌───────────────┐  │
│  node1 / node2│──┼──▶ InfluxDB (monitor_db) ──▶ Grafana ──▶ 告警规则 ──▶ webhook 接收端
│  Telegraf 10s │  │         ▲                                        │
└───────────────┘  │         │                                        ▼
┌───────────────┐  │   保留策略/连续查询                         本地日志 / 处置回执
│ monitor 自身  │──┘
└───────────────┘
```

## 已实现能力

| 模块 | 内容 |
| --- | --- |
| 采集层 | Telegraf 10 秒采集，10 类指标（CPU / 内存 / 磁盘 / 磁盘IO / 网络 / 进程 / 负载 / swap / kernel / netstat），三节点同构 |
| 存储层 | InfluxDB 1.x，`monitor_db`，InfluxQL 查询集与保留策略 |
| 展示层 | Grafana 7.5.9，18 面板大盘（6 类指标 × 3 节点），通过 API 脚本化管理 |
| 告警层 | 12 条规则（CPU / 内存 / 磁盘阈值 + 采样点丢失兜底），自建 webhook 接收端，systemd 托管 |
| 虚拟化层 | pyVmomi 采集 vCenter 资源与性能（集群 / 主机 / 虚拟机 / 数据存储），vCenter 失联自动降级上报 |

## 几个值得一看的实现细节

**1. CPU 使用率不能直接取字段**
Telegraf 只上报 `usage_idle`，使用率需算 `100 - mean("usage_idle")`；`mean()` 内不能写算式，否则 InfluxQL 直接报错。

**2. “面板 No data”往往不是查询写错**
真实踩到的两个根因：一是 Grafana 默认数据源挂到了遗留库 `telegraf_db`，而采集写的是 `monitor_db`；二是虚拟机时钟漂移 5 天，Telegraf 一直在跑但时间戳落在过去，任何相对时间窗都查不到数据。排查 SOP 已写入文档。

**3. 用 API 克隆面板会被静默合并**
克隆出的面板带着原 `id`，保存后 Grafana 把多个面板合并成一个畸形面板（标题拼接、一个面板三个 target、告警取到错误序列）。改为按「指标 × 主机」显式构造、`id` 由计数器分配。

**4. 打包版 Grafana 缺路由**
该 7.5.9 发行版下 `POST /api/alerts`、`DELETE /api/alerts/:id`、`GET /api/dashboards/id/:id` 均返回 404，改用把 `alert` 对象写进面板 JSON 随大盘保存（与 UI 同一条路径）。

**5. vCenter 采集的双通道与降级**
vSphere 7.0 的 REST 接口不覆盖性能计数器，性能数据必须走 PerformanceManager（SOAP），因此采集器采用 REST（清单）+ SOAP（性能）双通道；vCenter 不可达连续 3 次写入 `vsphere_health offline=1` 进入降级态，进程不退出，恢复后自愈续采。

## 目录结构

```
deploy/
├── telegraf/   采集端配置与安装脚本
├── grafana/    通过 API 一键生成大盘
├── alerting/   告警接收端（Python 标准库，零依赖）+ 规则配置
├── vcenter/    vSphere 采集器（pyVmomi）+ vcsim 仿真服务
└── vmware/     虚拟机批量生成（vmx + kickstart 无人值守）
sql/            InfluxQL 查询集与库初始化
```

## 快速开始（单机仿真）

```bash
# 1. 三台虚拟机（10.0.0.10 monitor / .11 / .12），kickstart 无人值守
powershell -File deploy/vmware/build-vms.ps1

# 2. 采集端（node1 / node2）
sudo ./deploy/telegraf/install-telegraf.sh node1 "$(base64 -w0 telegraf-node.conf)"

# 3. 库初始化（monitor）
./sql/init-influxdb.sh

# 4. 大盘与告警
powershell -File deploy/grafana/build-grafana-overview.ps1 -GrafanaUrl http://10.0.0.10:3000
sudo bash deploy/alerting/install-receiver.sh

# 5. 虚拟化层（可选）
sudo cp deploy/vcenter/*.service /etc/systemd/system/ && systemctl enable --now vcsim vcenter-collector
```

## 技术栈

openEuler 24.03 LTS / CentOS 8 · Telegraf 1.36 · InfluxDB 1.x · Grafana 7.5.9 · Python 3 · pyVmomi · VMware Workstation · PowerShell · Bash
