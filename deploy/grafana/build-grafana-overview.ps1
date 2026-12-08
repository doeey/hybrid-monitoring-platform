param(
  [string]$GrafanaUrl = 'http://10.0.0.10:3000',
  [string]$User = 'admin',
  [string]$Pass = $env:GRAFANA_PASS
)
$ErrorActionPreference = 'Stop'
if (-not $Pass) { throw '请设置环境变量 GRAFANA_PASS，或通过 -Pass 传入' }
$b64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes("$User`:$Pass"))
$hdr = @{ Authorization = "Basic $b64"; 'Content-Type' = 'application/json' }

# ---------- 1. 给官方 Telegraf 面板设置默认主机 ----------
try {
  $cur = Invoke-RestMethod -Uri "$GrafanaUrl/api/dashboards/uid/000000127" -Headers $hdr -TimeoutSec 20
  $dash = $cur.dashboard
  foreach ($v in $dash.templating.list) {
    if ($v.name -eq 'server') {
      $v.current = [pscustomobject]@{ text = 'node1'; value = 'node1'; selected = $true }
      $v.options = @([pscustomobject]@{ text = 'node1'; value = 'node1'; selected = $true })
    }
  }
  $body = @{ dashboard = $dash; overwrite = $true; folderId = 0 } | ConvertTo-Json -Depth 40
  $r1 = Invoke-RestMethod -Uri "$GrafanaUrl/api/dashboards/db" -Headers $hdr -Method Post -Body $body -TimeoutSec 30
  "官方面板默认主机已设为 node1 -> $($r1.status)"
} catch { "官方面板更新失败: $($_.Exception.Message)" }

# ---------- 2. 新建双节点总览大屏 ----------
function Q([string]$sql) {
  return @{ refId = 'A'; rawQuery = $true; query = $sql; resultFormat = 'time_series' }
}
function Stat([string]$title, [string]$sql, [string]$unit, [int]$x, [int]$y, [int]$w, [int]$h, $steps) {
  return [ordered]@{
    type = 'stat'; title = $title
    datasource = @{ type = 'influxdb'; uid = 'b9IVMquDk' }
    gridPos = @{ x = $x; y = $y; w = $w; h = $h }
    targets = @(Q $sql)
    fieldConfig = [ordered]@{
      defaults = [ordered]@{
        unit = $unit; decimals = 1
        thresholds = @{ mode = 'absolute'; steps = $steps }
      }
      overrides = @()
    }
    options = [ordered]@{
      reduceOptions = @{ calcs = @('lastNotNull'); fields = ''; values = $false }
      textMode = 'value'; colorMode = 'value'; graphMode = 'area'; justifyMode = 'center'
    }
  }
}
function Graph([string]$title, [string[]]$sqls, [string]$unit, [int]$x, [int]$y, [int]$w, [int]$h) {
  $t = @()
  $i = 0
  foreach ($s in $sqls) {
    $t += @{ refId = [char](65 + $i); rawQuery = $true; query = $s; resultFormat = 'time_series' }
    $i++
  }
  return [ordered]@{
    type = 'timeseries'; title = $title
    datasource = @{ type = 'influxdb'; uid = 'b9IVMquDk' }
    gridPos = @{ x = $x; y = $y; w = $w; h = $h }
    targets = $t
    fieldConfig = [ordered]@{
      defaults = [ordered]@{
        unit = $unit
        custom = [ordered]@{ drawStyle = 'line'; lineWidth = 1; fillOpacity = 10; spanNulls = $true; showPoints = 'never' }
      }
      overrides = @()
    }
    options = [ordered]@{
      legend = @{ displayMode = 'list'; placement = 'bottom'; calcs = @('mean','lastNotNull','max') }
      tooltip = @{ mode = 'multi'; sort = 'none' }
    }
  }
}

$green = @(@{ color = 'green'; value = $null }, @{ color = 'yellow'; value = 60 }, @{ color = 'red'; value = 85 })
$panels = @()
$y = 0
foreach ($n in @('node1', 'node2')) {
  $panels += [ordered]@{
    type = 'row'; title = "节点 $n"; collapsed = $false
    gridPos = @{ x = 0; y = $y; w = 24; h = 1 }
    panels = @()
  }
  $y += 1
  $panels += Stat "$n CPU 使用率" "SELECT 100 - mean(usage_idle) FROM cpu WHERE host='$n' AND cpu='cpu-total' AND `$timeFilter GROUP BY time(`$__interval)" 'percent' 0 $y 6 4 $green
  $panels += Stat "$n 内存使用率" "SELECT mean(used_percent) FROM mem WHERE host='$n' AND `$timeFilter GROUP BY time(`$__interval)" 'percent' 6 $y 6 4 $green
  $panels += Stat "$n 根分区使用率" "SELECT mean(used_percent) FROM disk WHERE host='$n' AND path='/' AND `$timeFilter GROUP BY time(`$__interval)" 'percent' 12 $y 6 4 $green
  $panels += Stat "$n 运行时长" "SELECT last(uptime) FROM system WHERE host='$n' AND `$timeFilter" 's' 18 $y 6 4 @(@{ color = 'blue'; value = $null })
  $y += 4
  $panels += Graph "$n CPU 使用率趋势" @("SELECT mean(usage_user) FROM cpu WHERE host='$n' AND cpu='cpu-total' AND `$timeFilter GROUP BY time(`$__interval)", "SELECT mean(usage_system) FROM cpu WHERE host='$n' AND cpu='cpu-total' AND `$timeFilter GROUP BY time(`$__interval)", "SELECT mean(usage_iowait) FROM cpu WHERE host='$n' AND cpu='cpu-total' AND `$timeFilter GROUP BY time(`$__interval)") 'percent' 0 $y 12 8
  $panels += Graph "$n 内存构成" @("SELECT mean(used) FROM mem WHERE host='$n' AND `$timeFilter GROUP BY time(`$__interval)", "SELECT mean(cached) FROM mem WHERE host='$n' AND `$timeFilter GROUP BY time(`$__interval)", "SELECT mean(free) FROM mem WHERE host='$n' AND `$timeFilter GROUP BY time(`$__interval)") 'bytes' 12 $y 12 8
  $y += 8
  $panels += Graph "$n 网络吞吐 (bps)" @("SELECT non_negative_derivative(mean(bytes_recv),1s)*8 FROM net WHERE host='$n' AND `$timeFilter GROUP BY time(`$__interval), interface", "SELECT non_negative_derivative(mean(bytes_sent),1s)*8 FROM net WHERE host='$n' AND `$timeFilter GROUP BY time(`$__interval), interface") 'bps' 0 $y 12 8
  $panels += Graph "$n 负载与磁盘IO" @("SELECT mean(load1) FROM system WHERE host='$n' AND `$timeFilter GROUP BY time(`$__interval)", "SELECT non_negative_derivative(mean(reads),1s) FROM diskio WHERE host='$n' AND `$timeFilter GROUP BY time(`$__interval)", "SELECT non_negative_derivative(mean(writes),1s) FROM diskio WHERE host='$n' AND `$timeFilter GROUP BY time(`$__interval)") 'short' 12 $y 12 8
  $y += 8
}

$dashObj = [ordered]@{
  uid = 'ops-overview'
  title = '运维监控总览 (node1 / node2)'
  tags = @('ops', 'telegraf', 'influxdb')
  timezone = 'browser'
  refresh = '10s'
  schemaVersion = 26
  version = 1
  time = @{ from = 'now-15m'; to = 'now' }
  templating = @{ list = @() }
  annotations = @{ list = @() }
  panels = $panels
}

$body2 = @{ dashboard = $dashObj; overwrite = $true; folderId = 0 } | ConvertTo-Json -Depth 40
$r2 = Invoke-RestMethod -Uri "$GrafanaUrl/api/dashboards/db" -Headers $hdr -Method Post -Body $body2 -TimeoutSec 30
"总览大屏已创建: uid=$($r2.uid) url=$($r2.url) status=$($r2.status)"
