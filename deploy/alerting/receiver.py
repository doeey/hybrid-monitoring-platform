#!/usr/bin/env python3
"""Grafana 告警接收端（Webhook）

用途：Grafana 7.x 的开源版没有内置告警存储与短信/邮件通道，
     这里起一个极简 HTTP 服务接住 webhook 通知，落盘 + 打印一行摘要，
     便于实验环境验证「告警真的发出去了」。

部署：
    sudo mkdir -p /opt/alert-receiver
    sudo cp receiver.py /opt/alert-receiver/
    sudo cp grafana-alert-receiver.service /etc/systemd/system/
    sudo systemctl enable --now grafana-alert-receiver

自测：
    curl -s -X POST http://127.0.0.1:8087/selftest \
         -H 'Content-Type: application/json' \
         -d '{"title":"selftest","state":"ok"}'
"""
from http.server import BaseHTTPRequestHandler, HTTPServer
from datetime import datetime
import json

LOG = "/var/log/grafana-alerts.log"
PORT = 8087


class Handler(BaseHTTPRequestHandler):
    def _write(self, body):
        with open(LOG, "a", encoding="utf-8") as f:
            f.write("[%s] %s %s\n%s\n\n" % (
                datetime.now().isoformat(timespec="seconds"),
                self.command, self.path, body))

    def do_POST(self):
        length = int(self.headers.get("Content-Length", 0) or 0)
        raw = self.rfile.read(length).decode("utf-8", "ignore")
        self._write(raw)
        try:
            data = json.loads(raw)
            print("[ALERT] %s | state=%s | matches=%d" % (
                data.get("title"), data.get("state"),
                len(data.get("evalMatches", []) or [])), flush=True)
        except Exception:
            print("[ALERT] raw payload", flush=True)
        self.send_response(200)
        self.end_headers()
        self.wfile.write(b"ok")

    def log_message(self, *args):
        pass


if __name__ == "__main__":
    print("grafana-alert-receiver listening on :%d" % PORT, flush=True)
    HTTPServer(("0.0.0.0", PORT), Handler).serve_forever()
