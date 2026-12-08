# InfluxQL 查询集

以下查询均在 Telegraf 1.36 + InfluxDB 1.x 实测通过。`host` 取值即 Telegraf 的 `hostname` 配置。

## 基础自检

```sql
SHOW MEASUREMENTS ON monitor_db
SHOW TAG VALUES FROM cpu WITH KEY = "host"
SELECT last(usage_idle) FROM cpu
```

## CPU

Telegraf 只上报空闲比例，使用率需自行相减；`mean()` 内不能写算式。

```sql
SELECT 100 - mean("usage_idle") AS cpu_used
FROM cpu
WHERE host='node1' AND "cpu"='cpu-total' AND $timeFilter
GROUP BY time(10s)
```

按使用类型拆分堆叠：

```sql
SELECT mean("usage_user") FROM cpu WHERE host='node1' AND "cpu"='cpu-total' AND $timeFilter GROUP BY time($__interval)
SELECT mean("usage_system") FROM cpu WHERE host='node1' AND "cpu"='cpu-total' AND $timeFilter GROUP BY time($__interval)
SELECT mean("usage_iowait") FROM cpu WHERE host='node1' AND "cpu"='cpu-total' AND $timeFilter GROUP BY time($__interval)
```

## 内存与磁盘

```sql
SELECT mean("used_percent") FROM mem WHERE host='node1' AND $timeFilter GROUP BY time($__interval)
SELECT mean("used_percent") FROM disk WHERE host='node1' AND path='/' AND $timeFilter GROUP BY time($__interval)
SELECT mean("used"), mean("cached"), mean("free") FROM mem WHERE host='node1' AND $timeFilter GROUP BY time($__interval)
```

## 网络与磁盘 IO

注意：`interface='all'` 在 Telegraf 1.36 取不到数据，必须按真实网卡名或正则过滤（实测为 `ens160`）。

```sql
SELECT non_negative_derivative(mean("bytes_recv"),1s)*8 FROM net
WHERE host='node1' AND "interface" =~ /^ens|^eth/ AND $timeFilter
GROUP BY time($__interval), "interface"
```

```sql
SELECT non_negative_derivative(mean("reads"),1s)  FROM diskio WHERE host='node1' AND $timeFilter GROUP BY time($__interval)
SELECT non_negative_derivative(mean("writes"),1s) FROM diskio WHERE host='node1' AND $timeFilter GROUP BY time($__interval)
```

## 存活性（告警用）

采样点数量低于阈值即判定采集中断；用于发现「Telegraf 停了但没人知道」。

```sql
SELECT count("usage_idle") FROM cpu
WHERE host='node2' AND $timeFilter
GROUP BY time(5m)
```

## vSphere 虚拟化层

```sql
SELECT mean("cpu_pct") FROM "vsphere_host" WHERE $timeFilter GROUP BY time(10s), host
SELECT mean("mem_pct") FROM "vsphere_host" WHERE $timeFilter GROUP BY time(10s), host
SELECT mean("used_pct") FROM "vsphere_datastore" WHERE $timeFilter GROUP BY time(10s), ds
SELECT last("powered"), last("cpu_count"), last("mem_size_mb") FROM "vsphere_vm" WHERE $timeFilter GROUP BY vm
SELECT last("offline") FROM "vsphere_health" WHERE $timeFilter
```

`vsphere_health` 中 `offline=1` 表示采集器与 vCenter 失联超过 3 个周期（降级态）。

## 常用排查

```sql
-- 看库里到底有哪些库和表，先确认写进了哪个库
SHOW DATABASES
SHOW MEASUREMENTS ON monitor_db

-- 看最新一条数据的时间戳，判断是否时钟漂移
SELECT * FROM cpu ORDER BY time DESC LIMIT 1

-- 看某个 tag 的真实取值，不要猜
SHOW TAG VALUES FROM net WITH KEY = "interface"
```
