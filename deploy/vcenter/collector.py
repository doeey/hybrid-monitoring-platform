#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
vSphere / vCenter 采集器（双通道 + 自动降级）
------------------------------------------------------------
通道 A（默认）：vSphere SDK / pyVmomi（SOAP），通过 ContainerView 遍历
               数据中心、集群、宿主机、虚拟机、数据存储；
               性能指标取 PerformanceManager（net/disk 速率）与 summary.quickStats（CPU/内存）。
通道 B（可选）：vCenter REST API（/api/session + /api/vcenter/*）。
               说明：vSphere 7.0 的 REST 接口只覆盖部分管理操作，性能计数器不在其中；
               仿真环境 vcsim 亦未实现完整 REST 服务，故默认走通道 A，
               设置 REST_FIRST=1 时优先尝试通道 B，失败自动回落到 A。

输出：InfluxDB line protocol -> monitor_db
容错：vCenter 不可达连续 3 次进入降级态写 vsphere_health offline=1，进程不退出；
      恢复后写 offline=0。用于验证「vCenter 离线降级」。
"""
import base64
import json
import os
import ssl
import sys
import time
import urllib.request

VC_HOST = os.getenv("VC_HOST", "127.0.0.1")
VC_PORT = int(os.getenv("VC_PORT", "8989"))
VC_USER = os.getenv("VC_USER", "user")
VC_PASS = os.getenv("VC_PASS", "pass")
VC_SCHEME = os.getenv("VC_SCHEME", "https")

INFLUX_URL = os.getenv("INFLUX_URL", "http://127.0.0.1:8086")
INFLUX_DB = os.getenv("INFLUX_DB", "monitor_db")
INTERVAL = int(os.getenv("INTERVAL", "30"))
PERF_INTERVAL = int(os.getenv("PERF_INTERVAL", "20"))
PREFIX = os.getenv("PREFIX", "vsphere")
REST_FIRST = os.getenv("REST_FIRST", "0") == "1"

CTX = ssl._create_unverified_context()


def log(msg):
    print("[%s] %s" % (time.strftime("%Y-%m-%d %H:%M:%S"), msg), flush=True)


def esc(v):
    return str(v).replace(" ", "_").replace(",", "_").replace("=", "_")


def gb(n):
    return float(n) / (1024.0 ** 3)


# ------------------------------------------------------------ 通道 B：REST
def rest_session():
    url = "%s://%s:%d/api/session" % (VC_SCHEME, VC_HOST, VC_PORT)
    req = urllib.request.Request(url, method="POST")
    token = base64.b64encode(("%s:%s" % (VC_USER, VC_PASS)).encode()).decode()
    req.add_header("Authorization", "Basic " + token)
    with urllib.request.urlopen(req, context=CTX, timeout=8) as r:
        return json.loads(r.read().decode())


def rest_get(sid, path):
    url = "%s://%s:%d%s" % (VC_SCHEME, VC_HOST, VC_PORT, path)
    req = urllib.request.Request(url, method="GET")
    req.add_header("vmware-api-session-id", sid)
    with urllib.request.urlopen(req, context=CTX, timeout=8) as r:
        return json.loads(r.read().decode())


# ------------------------------------------------------------ 通道 A：SOAP
def connect():
    from pyVim.connect import SmartConnect
    try:
        return SmartConnect(host=VC_HOST, port=VC_PORT, user=VC_USER,
                            pwd=VC_PASS, disableSslCertValidation=True)
    except TypeError:
        from pyVim.connect import SmartConnectNoSSL
        return SmartConnectNoSSL(host=VC_HOST, port=VC_PORT,
                                 user=VC_USER, pwd=VC_PASS)


def view(si, kind):
    from pyVmomi import vim
    v = si.content.viewManager.CreateContainerView(si.content.rootFolder, [kind], True)
    try:
        return list(v.view)
    finally:
        v.Destroy()


def pick_counter(cmap, prefix):
    """按 group.name 前缀挑一个计数器，优先 average，其次 rate / absolute。
    真机计数器叫 net.usage.average，vcsim 里叫 net.usage.rate，这里统一抹平。"""
    cands = [k for k in cmap if k.startswith(prefix + ".")]
    if not cands:
        return None, None
    for st in ("average", "rate", "absolute"):
        for k in cands:
            if k.endswith("." + st):
                return k, cmap[k]
    k = sorted(cands)[0]
    return k, cmap[k]


def query_perf(pm, entities, prefixes, interval=None):
    """返回 {moId: {prefix: value}}，自动适配采样间隔与统计类型"""
    from pyVmomi import vim
    cmap = {}
    for x in pm.perfCounter:
        try:
            cmap["%s.%s.%s" % (x.groupInfo.key, x.nameInfo.key, x.statsType)] = x.key
        except Exception:
            continue
    mids, back = [], {}
    for pfx in prefixes:
        _full, key = pick_counter(cmap, pfx)
        if key is not None:
            mids.append(vim.PerformanceManager.MetricId(counterId=key, instance=""))
            back[key] = pfx
    if not mids or not entities:
        return {}

    for iid in ([interval] if interval else [20, 300]):
        try:
            specs = []
            for e in entities:
                kw = dict(entity=e, metricId=mids, maxSample=1)
                if iid is not None:
                    kw["intervalId"] = iid
                specs.append(vim.PerformanceManager.QuerySpec(**kw))
            out = {}
            for r in pm.QueryPerf(querySpec=specs):
                vals = {}
                for s in r.value:
                    pts = [float(t.value) for t in (s.value or []) if t.value not in ("", None)]
                    name = back.get(s.id.counterId)
                    if pts and name:
                        vals[name] = sum(pts) / len(pts)
                if vals:
                    out[r.entity._moId] = vals
            if out:
                return out
        except Exception as e:
            log("性能查询失败 interval=%s: %s" % (iid, str(e)[:120]))
    return {}


def host_perf(si, hosts):
    """宿主机网络/磁盘速率（KB/s）"""
    try:
        return query_perf(si.content.perfManager, hosts, ["net.usage", "disk.usage"])
    except Exception as e:
        log("宿主机性能不可用: %s" % str(e)[:120])
        return {}


def collect_vms(si):
    """虚拟机清单 + 性能。
    注：vcsim 返回的 VirtualMachine.summary 在 pyVmomi 7.0 下存在反序列化兼容问题，
    因此改用 PropertyCollector 按属性精确读取，真机上同样适用且更省流量。
    """
    from pyVmomi import vim
    c = si.content
    view = c.viewManager.CreateContainerView(c.rootFolder, [vim.VirtualMachine], True)
    rows = []
    morefs = []
    try:
        paths = ["name", "runtime.powerState", "config.hardware.numCPU",
                 "config.hardware.memoryMB", "runtime.host"]
        ps = vim.PropertyCollector.PropertySpec(type=vim.VirtualMachine, all=False, pathSet=paths)
        ts = vim.PropertyCollector.TraversalSpec(name="traverseView",
                                                type=vim.view.ContainerView,
                                                path="view", skip=False)
        ospec = vim.PropertyCollector.ObjectSpec(obj=view, skip=True, selectSet=[ts])
        fspec = vim.PropertyCollector.FilterSpec(objectSet=[ospec], propSet=[ps])
        for r in c.propertyCollector.RetrieveProperties(specSet=[fspec]):
            d = {"name": None, "power": "unknown", "cpu": 0, "mem": 0,
                 "host_id": None, "moId": r.obj._moId}
            for p in r.propSet:
                if p.name == "name":
                    d["name"] = p.val
                elif p.name == "runtime.powerState":
                    d["power"] = p.val
                elif p.name == "config.hardware.numCPU":
                    d["cpu"] = p.val or 0
                elif p.name == "config.hardware.memoryMB":
                    d["mem"] = p.val or 0
                elif p.name == "runtime.host":
                    d["host_id"] = getattr(p.val, "_moId", None)
            if d["name"]:
                rows.append(d)
                morefs.append(r.obj)
    finally:
        view.Destroy()

    try:
        perf = query_perf(c.perfManager, morefs, ["cpu.usagemhz", "mem.usage"])
    except Exception as e:
        log("虚拟机性能不可用: %s" % str(e)[:120])
        perf = {}
    return rows, perf


def collect_soap(si):
    from pyVmomi import vim
    hosts = view(si, vim.HostSystem)
    vm_rows, vm_perf = collect_vms(si)
    host_by_id = dict((h._moId, h.name) for h in hosts)
    dss = view(si, vim.Datastore)
    cls = view(si, vim.ClusterComputeResource)
    hperf = host_perf(si, hosts)

    ts = int(time.time())
    lines = []

    for c in cls:
        cores = sum(h.hardware.cpuInfo.numCpuCores for h in c.host if h.hardware)
        lines.append("%s_cluster,cluster=%s hosts=%d,vms=%d,cpu_cores=%d %d"
                     % (PREFIX, esc(c.name), len(c.host),
                        sum(len(h.vm or []) for h in c.host), cores, ts))

    for h in hosts:
        s = h.summary
        qs = s.quickStats
        hw = h.hardware
        total_mhz = float(hw.cpuInfo.hz) / 1e6 * hw.cpuInfo.numCpuCores if hw else 0.0
        mem_total = float(hw.memorySize) if hw else 0.0
        cpu_pct = (qs.overallCpuUsage / total_mhz * 100.0) if total_mhz else 0.0
        mem_pct = (qs.overallMemoryUsage * 1024.0 * 1024.0 / mem_total * 100.0) if mem_total else 0.0
        fields = ["connected=%d" % (1 if s.runtime.connectionState == "connected" else 0),
                  "cpu_usage_mhz=%d" % qs.overallCpuUsage,
                  "cpu_pct=%.2f" % cpu_pct,
                  "mem_usage_mb=%d" % qs.overallMemoryUsage,
                  "mem_pct=%.2f" % mem_pct,
                  "vm_count=%d" % len(h.vm or [])]
        p = hperf.get(h._moId, {})
        if "net.usage" in p:
            fields.append("net_kbps=%.2f" % p["net.usage"])
        if "disk.usage" in p:
            fields.append("disk_kbps=%.2f" % p["disk.usage"])
        cluster = esc(h.parent.name) if getattr(h, "parent", None) is not None else "na"
        lines.append("%s_host,host=%s,cluster=%s %s %d"
                     % (PREFIX, esc(h.name), cluster, ",".join(fields), ts))

    for d in vm_rows:
        p = vm_perf.get(d["moId"], {})
        fields = ["powered=%d" % (1 if d["power"] == "poweredOn" else 0),
                  "cpu_count=%d" % d["cpu"],
                  "mem_size_mb=%d" % d["mem"]]
        if "cpu.usagemhz" in p:
            fields.append("cpu_usage_mhz=%.2f" % p["cpu.usagemhz"])
        if "mem.usage" in p:
            fields.append("mem_usage_mb=%.2f" % (p["mem.usage"] / 1024.0))
        host_name = host_by_id.get(d["host_id"], "na")
        lines.append("%s_vm,vm=%s,host=%s %s %d"
                     % (PREFIX, esc(d["name"]), esc(host_name), ",".join(fields), ts))

    for d in dss:
        cap = float(d.summary.capacity or 0)
        free = float(d.summary.freeSpace or 0)
        used_pct = (100.0 - free * 100.0 / cap) if cap else 0.0
        lines.append("%s_datastore,ds=%s,type=%s capacity_gb=%.2f,free_gb=%.2f,used_pct=%.2f %d"
                     % (PREFIX, esc(d.name), esc(d.summary.type or "na"),
                        gb(cap), gb(free), used_pct, ts))

    lines.append("%s_health,source=vcenter offline=0,hosts=%d,vms=%d %d"
                 % (PREFIX, len(hosts), len(vm_rows), ts))
    return lines, len(hosts), len(vm_rows), len(dss)


# ------------------------------------------------------------ 写库
def influx(lines):
    if not lines:
        return
    body = ("\n".join(lines) + "\n").encode()
    url = "%s/write?db=%s&precision=s" % (INFLUX_URL, INFLUX_DB)
    req = urllib.request.Request(url, data=body, method="POST")
    with urllib.request.urlopen(req, timeout=10) as r:
        r.read()


def one_round(state):
    try:
        if REST_FIRST:
            try:
                sid = rest_session()
                hosts = rest_get(sid, "/api/vcenter/host")
                log("REST 清单可用 hosts=%d" % len(hosts))
            except Exception as e:
                log("REST 通道不可用，回落 SOAP: %s" % e)

        si = state.get("si")
        if si is None:
            si = connect()
            state["si"] = si
        lines, nh, nv, nd = collect_soap(si)
        influx(lines)
        state["fail"] = 0
        log("ok hosts=%d vms=%d datastores=%d lines=%d" % (nh, nv, nd, len(lines)))
    except Exception as e:
        state["fail"] = state.get("fail", 0) + 1
        state["si"] = None
        log("vCenter 不可达(第 %d 次): %s" % (state["fail"], e))
        if state["fail"] >= 3:
            try:
                influx(["%s_health,source=vcenter offline=1 %d" % (PREFIX, int(time.time()))])
                log("进入降级态：已上报 offline=1")
            except Exception as e2:
                log("写库失败: %s" % e2)


def main():
    once = "--once" in sys.argv
    log("采集器启动 vcenter=%s://%s:%d interval=%ds" % (VC_SCHEME, VC_HOST, VC_PORT, INTERVAL))
    state = {}
    while True:
        one_round(state)
        if once:
            break
        time.sleep(INTERVAL)


if __name__ == "__main__":
    main()
