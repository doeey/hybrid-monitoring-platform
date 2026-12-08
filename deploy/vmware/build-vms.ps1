# 生成 VMware 三台实验虚拟机：配置文件(.vmx) + 虚拟磁盘(.vmdk) + 无人值守安装盘(OEMDRV)
# 用法：powershell -File build-vms.ps1
$ErrorActionPreference = 'Stop'

$VMDIR  = 'E:\vm-lab'
$ISO    = "$VMDIR\ISO\openEuler-24.03-LTS-x86_64-dvd.iso"
$MKS    = 'E:\VMware\mkisofs.exe'
$VDISK  = 'E:\VMware\vmware-vdiskmanager.exe'
$PUBKEY = (Get-Content "$env:USERPROFILE\.ssh\vm_lab.pub" -Raw).Trim()

if (-not (Test-Path $ISO)) { throw "缺少 ISO：$ISO" }

$vms = @(
    @{ Name='monitor'; IP='10.0.0.10'; Cpu=2; Mem=4096; DiskGB=40; Role='监控主机：Grafana + InfluxDB + Telegraf' },
    @{ Name='node1';   IP='10.0.0.11'; Cpu=2; Mem=2048; DiskGB=25; Role='被监控节点 A' },
    @{ Name='node2';   IP='10.0.0.12'; Cpu=2; Mem=2048; DiskGB=25; Role='被监控节点 B' }
)

mkdir -Force "$VMDIR\build" | Out-Null
$vms | Export-Csv -Path "$VMDIR\build\inventory.csv" -NoTypeInformation -Encoding UTF8

foreach ($vm in $vms) {
    $dir = Join-Path $VMDIR $vm.Name
    New-Item -ItemType Directory -Force -Path $dir, "$dir\ks" | Out-Null

    # 1) 虚拟磁盘（单文件、按需增长）
    $vmdk = Join-Path $dir "$($vm.Name).vmdk"
    if (-not (Test-Path $vmdk)) {
        & $VDISK -c -s "$($vm.DiskGB)GB" -a lsilogic -t 0 $vmdk | Out-Null
    }

    # 2) 无人值守安装配置（模板见 ks.cfg.template）
    $ksTpl = Get-Content -LiteralPath (Join-Path $PSScriptRoot 'ks.cfg.template') -Raw
    $ks = $ksTpl.Replace('$Name', $vm.Name).Replace('__SSH_PUBKEY__', $PUBKEY)
    if ($ks -match '__ROOT_PASSWORD__') {
        throw 'ks.cfg 中的 __ROOT_PASSWORD__ 未替换，请本地维护口令后再生成'
    }
    Set-Content -LiteralPath (Join-Path $dir 'ks\ks.cfg') -Value $ks -Encoding UTF8

    # 3) 打包成 OEMDRV 标签的安装盘（anaconda 会自动识别其中的 ks.cfg）
    $ksIso = Join-Path $dir "ks\$($vm.Name)-ks.iso"
    if (Test-Path $ksIso) { Remove-Item $ksIso -Force }
    & $MKS -o $ksIso -V OEMDRV -J -R -quiet (Join-Path $dir 'ks') | Out-Null
    if (-not (Test-Path $ksIso)) { throw "ks 安装盘生成失败：$ksIso" }

    # 4) 虚拟机配置文件
    $vmx = Join-Path $dir "$($vm.Name).vmx"
    $vmxBody = @"
.encoding = "UTF-8"
config.version = "8"
virtualHW.version = "20"
displayName = "$($vm.Name)"
guestOS = "otherlinux-64"
memSize = "$($vm.Mem)"
numvcpus = "$($vm.Cpu)"
cpuid.coresPerSocket = "1"
vmci0.present = "TRUE"
tools.syncTime = "FALSE"
powerType.powerOff = "soft"
powerType.reset = "soft"
powerType.suspend = "soft"

scsi0.present = "TRUE"
scsi0.virtualDev = "lsilogic"
scsi0:0.present = "TRUE"
scsi0:0.fileName = "$($vm.Name).vmdk"
scsi0:0.deviceType = "disk"

ide1:0.present = "TRUE"
ide1:0.fileName = "$ISO"
ide1:0.deviceType = "cdrom-image"
ide1:0.startConnected = "TRUE"
ide1:0.autodetect = "FALSE"

ide0:0.present = "TRUE"
ide0:0.fileName = "$ksIso"
ide0:0.deviceType = "cdrom-image"
ide0:0.startConnected = "TRUE"

ethernet0.present = "TRUE"
ethernet0.connectionType = "nat"
ethernet0.virtualDev = "vmxnet3"
ethernet0.addressType = "generated"
ethernet0.startConnected = "TRUE"

floppy0.present = "FALSE"
bios.bootDelay = "5000"
bios.bootOrder = "cdrom,hdd"
"@
    Set-Content -LiteralPath $vmx -Value $vmxBody -Encoding UTF8
    Write-Host "[OK] $($vm.Name)  CPU=$($vm.Cpu) RAM=$($vm.Mem)MB Disk=$($vm.DiskGB)GB -> $dir"
}

Write-Host "`n全部完成。"
