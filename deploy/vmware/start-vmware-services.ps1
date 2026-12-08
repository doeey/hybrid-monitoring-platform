$svc = 'VMAuthdService', 'VMnetDHCP', 'VMware NAT Service'
foreach ($s in $svc) {
    try { Start-Service -Name $s -ErrorAction Stop } catch { }
}
Start-Sleep -Seconds 2
Get-Service $svc | Select-Object Name, Status | Out-File -FilePath "$env:TEMP\vmware-svc-start.log" -Encoding utf8
