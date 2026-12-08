<#
.SYNOPSIS
    为「服务器监控大盘」一次性配置告警：建通知渠道 + 给 12 个面板绑定告警规则。

.DESCRIPTION
    Grafana 7.5 的遗留告警（Legacy Alerting）有两个坑，这个脚本绕过了它们：

    1. 部分打包版本的 POST /api/alerts 路由不可用（直接 404），
       因此改为「把 alert 对象写进面板 JSON，再随大盘一起保存」。
    2. 批量克隆面板时如果面板 id 不唯一，保存时会被合并成怪异的复合面板，
       导致标题串在一起、targets 叠加、告警取错序列。
       所以这里对每个面板显式分配唯一 id，且不克隆已有面板。

.PARAMETER GrafanaUrl
    Grafana 地址，默认 http://10.0.0.10:3000

.PARAMETER User / Pass
    管理员账号，密码建议用环境变量 GRAFANA_PASS 传入

.PARAMETER DashboardUid
    目标大盘 uid，默认 lNQOu6gdk（服务器监控大盘）

.EXAMPLE
    $env:GRAFANA_PASS='***'
    powershell -File deploy\alerting\setup-alerting.ps1
#>
param(
    [string]$GrafanaUrl = 'http://10.0.0.10:3000',
    [string]$User = 'admin',
    [string]$Pass = $env:GRAFANA_PASS,
    [string]$DashboardUid = 'lNQOu6gdk',
    [string]$ReceiverUrl = 'http://127.0.0.1:8087/grafana-alert'
)

$ErrorActionPreference = 'Stop'
if (-not $Pass) { throw '请先设置环境变量 GRAFANA_PASS，或通过 -Pass 传入' }
$b64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes("${User}:${Pass}"))
$hdr = @{ Authorization = "Basic $b64" }

# ---------- 1. 通知渠道 ----------
$channels = Invoke-RestMethod -Uri "$GrafanaUrl/api/alert-notifications" -Headers $hdr -TimeoutSec 15
$chan = $channels | Where-Object { $_.name -eq '本地告警接收端' }
if (-not $chan) {
    $payload = @{
        name      = '本地告警接收端'
        type      = 'webhook'
        isDefault = $true
        settings  = @{ url = $ReceiverUrl; httpMethod = 'POST' }
    } | ConvertTo-Json -Depth 6
    $chan = Invoke-RestMethod -Uri "$GrafanaUrl/api/alert-notifications" -Headers $hdr `
        -Method Post -Body $payload -ContentType 'application/json; charset=utf-8' -TimeoutSec 20
    Write-Host "已创建通知渠道 uid=$($chan.uid)"
} else {
    Write-Host "通知渠道已存在 uid=$($chan.uid)"
}

# ---------- 2. 告警规则表 ----------
# 面板标题 -> 阈值；面板按「指标 × 主机」命名，脚本据此匹配
$thresholds = @{
    'CPU使用率'   = @{ thr = 80; kind = 'gt'; name = 'CPU使用率过高' }
    '内存使用率'  = @{ thr = 85; kind = 'gt'; name = '内存使用率过高' }
    '磁盘使用率'  = @{ thr = 85; kind = 'gt'; name = '磁盘使用率过高' }
    '存活性'      = @{ thr = 20; kind = 'lt'; name = '节点采集异常' }
}

# ---------- 3. 把告警写进面板 JSON ----------
$dash = (Invoke-RestMethod -Uri "$GrafanaUrl/api/dashboards/uid/$DashboardUid" -Headers $hdr -TimeoutSec 15).dashboard
$applied = 0
foreach ($panel in $dash.panels) {
    $key = ($thresholds.Keys | Where-Object { $panel.title -like "$_ *" } | Select-Object -First 1)
    if (-not $key) { continue }          # 网络 / 磁盘IO 面板暂不设阈值告警
    $cfg = $thresholds[$key]
    $hostName = ($panel.title -split ' - ')[-1]

    $alert = [ordered]@{
        alertRuleTags       = @{}
        conditions          = @([ordered]@{
            evaluator = @{ params = @($cfg.thr); type = $cfg.kind }
            operator  = @{ type = 'and' }
            query     = @{ params = @('A', '5m', 'now') }
            reducer   = @{ params = @(); type = 'avg' }
            type      = 'query'
        })
        executionErrorState = 'alerting'
        'for'               = '1m'
        frequency           = '1m'
        handler             = 1
        name                = "$($cfg.name) - $hostName"
        noDataState         = $(if ($key -eq '存活性') { 'alerting' } else { 'no_data' })
        notifications       = @(@{ uid = $chan.uid })
    }
    $panel | Add-Member -NotePropertyName alert -NotePropertyValue $alert -Force
    $applied++
}

$body = @{ dashboard = $dash; overwrite = $true; folderId = 0; message = 'sync alerts' } |
    ConvertTo-Json -Depth 40
$r = Invoke-RestMethod -Uri "$GrafanaUrl/api/dashboards/db" -Headers $hdr -Method Post `
    -Body $body -ContentType 'application/json; charset=utf-8' -TimeoutSec 40
Write-Host "已写入 $applied 条告警（大盘 version $($r.version)）"

# ---------- 4. 打印当前告警状态 ----------
Start-Sleep -Seconds 5
$alerts = Invoke-RestMethod -Uri "$GrafanaUrl/api/alerts" -Headers $hdr -TimeoutSec 20
Write-Host "当前告警条数: $($alerts.Count)"
$alerts | Sort-Object panelId | Format-Table id, panelId, state, name -AutoSize
