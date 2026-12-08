#!/bin/bash
set -e
HOST="$1"
CONF_B64="$2"
VER=1.36.0

cd /tmp
echo "[1/6] 使用已上传的 Telegraf 包"
ls -lh /tmp/telegraf.tar.gz
tar xzf telegraf.tar.gz
install -m 0755 telegraf-${VER}/usr/bin/telegraf /usr/local/bin/telegraf
echo "[2/6] 二进制就位: $(/usr/local/bin/telegraf version | head -n 1)"

echo "[3/6] 创建用户"
id telegraf >/dev/null 2>&1 || useradd -r -s /bin/false telegraf
mkdir -p /etc/telegraf /var/lib/telegraf
chown telegraf:telegraf /var/lib/telegraf

echo "[4/6] 写入配置"
echo "$CONF_B64" | base64 -d > /etc/telegraf/telegraf.conf
chmod 644 /etc/telegraf/telegraf.conf
sed -i "s/__HOST__/${HOST}/" /etc/telegraf/telegraf.conf
grep -E "hostname|urls|database" /etc/telegraf/telegraf.conf | head -n 5

echo "[5/6] systemd 单元"
cat > /etc/systemd/system/telegraf.service <<'UNIT'
[Unit]
Description=Telegraf metrics agent
After=network-online.target
Wants=network-online.target

[Service]
User=telegraf
ExecStart=/usr/local/bin/telegraf --config /etc/telegraf/telegraf.conf
Restart=always
RestartSec=5
LimitNOFILE=65536

[Install]
WantedBy=multi-user.target
UNIT

echo "[6/6] 启动"
systemctl daemon-reload
systemctl enable telegraf >/dev/null 2>&1
systemctl restart telegraf
sleep 4
systemctl is-active telegraf
journalctl -u telegraf -n 5 --no-pager 2>/dev/null | tail -n 5
