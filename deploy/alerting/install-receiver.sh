#!/usr/bin/env bash
# 在 monitor 上安装 Grafana 告警接收端（webhook sink）
# 用法：sudo bash install-receiver.sh
set -euo pipefail

SRC_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DEST=/opt/alert-receiver
UNIT=/etc/systemd/system/grafana-alert-receiver.service

install -d "$DEST"
install -m 644 "$SRC_DIR/receiver.py" "$DEST/receiver.py"
install -m 644 "$SRC_DIR/grafana-alert-receiver.service" "$UNIT"

touch /var/log/grafana-alerts.log
systemctl daemon-reload
systemctl enable --now grafana-alert-receiver
sleep 2

echo "--- 服务状态 ---"
systemctl is-active grafana-alert-receiver

echo "--- 自测 ---"
curl -s -m 5 -X POST http://127.0.0.1:8087/selftest \
     -H 'Content-Type: application/json' \
     -d '{"title":"selftest","state":"ok"}' && echo
tail -3 /var/log/grafana-alerts.log
