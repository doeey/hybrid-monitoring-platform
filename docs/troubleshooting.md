# 故障排查记录

这里记录搭建过程中真实遇到、且不适于“看文档就能解决”的问题。每一条都包含现象、根因和定位方法，按照排查时实际行走的顺序写。

## 1. Grafana 面板一直是 No data

**现象**：InfluxDB 里 `SHOW MEASUREMENTS` 有数据，`influx` shell 手动查也能出结果，但 Grafana 图表面板恒为 No data，改 SQL 无效。

**根因一：数据源挂错库**。Grafana 数据源指向了遗留库 `telegraf_db`，而 Telegraf 实际写入 `monitor_db`。两个库名只差前缀，面板不会报错，只会安静地没数据。

**根因二：节点时钟漂移**。node2 虚拟机时钟慢了约 5 天（`chrony` 无可用同步源，宿主机不提供 NTP），Telegraf 一直在采集，但上报的时间戳全部落在“过去”。面板的 `now-6h` 窗口永远覆盖不到这些点。

**定位方法**：

```sql
SHOW DATABASES
SELECT last(usage_idle) FROM cpu
```

看返回时间戳与 `date` 的差异，是排查时序数据“无数据”的第一动作。

## 2. 克隆面板导致面板被静默合并

**现象**：用 API 克隆已有面板后，大盘上出现标题被拼接、一个面板挂三个 target、告警取错序列的“畸形面板”。

**根因**：克隆出来的 JSON 带着原面板的 `id`。保存时 Grafana 按 `id` 匹配，把两个面板当成同一个覆盖合并。

**解法**：不克隆，按「指标 × 主机」显式构造面板；`id` 统一由自增计数器分配（注意 PowerShell 中 `$pid` 是只读内置变量，换个名字）。

## 3. `POST /api/dashboards/db` 报 `Dashboard Required`

**现象**：body 看起来完全正确，接口却回 400 `RequiredError: Dashboard Required`。

**根因**：`Invoke-RestMethod` 未声明 `-ContentType 'application/json'`，body 以表单形式发出，服务端拿不到 `dashboard` 字段。

## 4. 打包版 Grafana 的告警路由缺失

**现象**：`POST /api/alerts` 404、`DELETE /api/alerts/:id` 404、`GET /api/dashboards/id/:id` 404，但 UI 上可以正常建告警。

**解法**：走 UI 的同一条路径——把 `alert` 对象写进面板 JSON，随大盘一起 `POST /api/dashboards/db` 保存；删除多余告警时直接操作 `grafana.db`：

```bash
sqlite3 /var/lib/grafana/grafana.db "select id, panelId, name from alert"
sqlite3 /var/lib/grafana/grafana.db "delete from alert where id in (…)"
```

另：建通知渠道时如果带 `sendReminder` / `disableResolveMessage` 字段会返 500，去掉即可。

## 5. 网卡指标查不到数据

**现象**：`net` 表只有部分网卡有值，`WHERE "interface"='all'` 恒为空。

**根因**：Telegraf 1.36 的 `inputs.net` 只按真实网卡名打标签，不存在聚合标签 `all`。

**解法**：先看真实值，再写过滤：

```sql
SHOW TAG VALUES FROM net WITH KEY = "interface"
-- 实测 ens160，查询用 "interface" =~ /^ens|^eth/
```

同类坑：面板别名若用中文（如 `AS 入站`），InfluxQL 会报语法错误，改用 ASCII 别名后通过。

## 6. vCenter 采集器的四个坑

（1）**REST 不覆盖性能数据**。vSphere 7.0 的 REST API 只做清单与管理操作，性能计数器必须走 PerformanceManager（SOAP）；仿真工具 vcsim 甚至未实现 `/api/vcenter/host` 等接口（全 404，仅 `/rest/com/vmware/cis/session` 可用）。最终采用 REST（清单）+ SOAP（性能）双通道。

（2）**pyVmomi 反序列化失败**。直接读 `VirtualMachine.summary` 报 `parse error at line:2 col:710`，改为用 `PropertyCollector.RetrieveProperties` 按属性精确读取；`ObjectSpec` 必须带 `TraversalSpec(path="view", type=vim.view.ContainerView)`，否则返回 0 台虚拟机。

（3）**计数器命名不统一**。`perfCounter` 没有 `.name`，需拼 `groupInfo.key + nameInfo.key + statsType`；真机叫 `net.usage.average`，仿真环境叫 `net.usage.rate`，因此加了一层按前缀匹配、优先 average/rate/absolute 的选择器。

（4）**仿真环境没有性能采样点**。vcsim 不产生 `QueryPerf` 采样（间隔 20/300 均 0 点，`intervalId=1` 会使 vcsim 崩溃），因此虚拟机的 CPU/内存使用率在仿真下必然为空，只有宿主机 `quickStats` 有真实数值。性能通道代码保留，接真机即生效。

## 7. 降级容错验证

停掉 vCenter 仿真服务后，采集器第 3 次连不上时写入 `vsphere_health offline=1`，进入降级态并继续轮询；恢复后自动转入 `offline=0`，全程进程不退出。systemd 的 `Restart=always` 在此处反而会掩盖降级行为，因此降级必须写在代码里，不能只依赖重启。
