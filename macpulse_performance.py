"""Persistent whole-machine metrics and anomaly episodes (standard library only).

The app feeds samples to one long-lived recorder. Readers and storage-scan
writers use their own SQLite connections; WAL keeps these operations isolated.
Machine and application aggregates are retained routinely. Process snapshots
are attached when an anomaly is recorded.
"""
from __future__ import annotations

import copy
import json
import math
import os
import sqlite3
import time


DAY = 86400
BUCKET_SECONDS = 10
DEFAULTS = {
    "performance_history_days": 1,
    "performance_history_max_gb": 1,
    "alerts_enabled": True,
    "alert_cpu_percent": 90,
    "alert_cpu_seconds": 30,
    "alert_temperature_c": 90,
    "alert_temperature_seconds": 30,
    "alert_memory_pressure": 2,
    "alert_memory_seconds": 30,
    "alert_free_gb": 20,
    "alert_cooldown_minutes": 30,
    "app_alerts_enabled": True,
    "alert_app_cpu_percent": 80,
    "alert_app_memory_gb": 4,
    "alert_app_disk_mbps": 50,
    "alert_app_network_mbps": 10,
    "alert_app_seconds": 60,
}
PROCESS_NOTE = "关联进程仅表示异常发生时同时活跃，不能据此认定它们是原因。"
APPLICATION_NOTE = "此处记录该应用及其子进程的实际合计占用。CPU 百分比以整机总算力为 100%。"


def _number(value):
    return isinstance(value, (int, float)) and not isinstance(value, bool) and math.isfinite(value)


def _bounded(value, default, low, high):
    return min(high, max(low, float(value))) if _number(value) else default


def _sanitize(value):
    if isinstance(value, dict):
        return {str(key): _sanitize(item) for key, item in value.items()}
    if isinstance(value, list):
        return [_sanitize(item) for item in value]
    if isinstance(value, float) and not math.isfinite(value):
        return None
    return value


def _flatten(value, prefix=""):
    result = {}
    if isinstance(value, dict):
        for key, item in value.items():
            if not prefix and key in ("t", "top", "info", "peaks", "gap"):
                continue
            path = prefix + "." + str(key) if prefix else str(key)
            result.update(_flatten(item, path))
    elif isinstance(value, list):
        for index, item in enumerate(value):
            result.update(_flatten(item, prefix + "." + str(index)))
    elif _number(value):
        result[prefix] = float(value)
    return result


def _assign_existing(value, path, number):
    """Do not resurrect hardware absent from the last sample in a bucket."""
    parts = path.split(".")
    current = value
    try:
        for part in parts[:-1]:
            current = current[int(part)] if isinstance(current, list) else current[part]
        key = int(parts[-1]) if isinstance(current, list) else parts[-1]
        if _number(current[key]):
            current[key] = number
    except (KeyError, IndexError, TypeError, ValueError):
        pass


class PerformanceStore:
    def __init__(self, data_dir, config_path=None, clock=None):
        self.data_dir = os.path.abspath(os.fspath(data_dir))
        self.config_path = os.fspath(config_path) if config_path else os.path.join(self.data_dir, "config.json")
        self.path = os.path.join(self.data_dir, "performance.db")
        self.clock = clock or time.time
        os.makedirs(self.data_dir, mode=0o700, exist_ok=True)
        self.con = sqlite3.connect(self.path, timeout=15)
        self.con.row_factory = sqlite3.Row
        self.con.execute("PRAGMA journal_mode=WAL")
        self.con.execute("PRAGMA synchronous=NORMAL")
        self.con.execute("PRAGMA busy_timeout=15000")
        self.con.executescript("""
            CREATE TABLE IF NOT EXISTS samples (
                bucket INTEGER PRIMARY KEY, first REAL NOT NULL, last REAL NOT NULL,
                payload TEXT NOT NULL, sums TEXT NOT NULL, weights TEXT NOT NULL,
                peaks TEXT NOT NULL, count INTEGER NOT NULL);
            CREATE INDEX IF NOT EXISTS sample_time ON samples(last);
            CREATE TABLE IF NOT EXISTS events (
                id INTEGER PRIMARY KEY AUTOINCREMENT, ts REAL NOT NULL,
                kind TEXT NOT NULL, title TEXT NOT NULL, message TEXT NOT NULL,
                value REAL, threshold REAL, processes TEXT NOT NULL, path TEXT);
            CREATE INDEX IF NOT EXISTS event_time ON events(ts);
            CREATE TABLE IF NOT EXISTS alert_state (
                key TEXT PRIMARY KEY, active INTEGER NOT NULL DEFAULT 0,
                last_event REAL NOT NULL DEFAULT 0);
            CREATE TABLE IF NOT EXISTS application_samples (
                app_key TEXT NOT NULL, bucket INTEGER NOT NULL,
                first REAL NOT NULL, last REAL NOT NULL, name TEXT NOT NULL, app_path TEXT,
                cpu_sum REAL NOT NULL, cpu_weight REAL NOT NULL, cpu_peak REAL,
                mem_sum REAL NOT NULL, mem_weight REAL NOT NULL, mem_peak REAL,
                PRIMARY KEY(app_key,bucket));
            CREATE INDEX IF NOT EXISTS application_sample_time ON application_samples(last);
        """)
        if "app_key" not in {row[1] for row in self.con.execute("PRAGMA table_info(events)")}:
            try:
                self.con.execute("ALTER TABLE events ADD COLUMN app_key TEXT")
            except sqlite3.OperationalError:
                # The recorder and first UI query may discover the old schema
                # together. Accept only a migration completed by that peer.
                if "app_key" not in {row[1] for row in self.con.execute("PRAGMA table_info(events)")}:
                    raise
        self.config = dict(DEFAULTS)
        self._config_signature = None
        self._last_config_check = -math.inf
        self._last_maintenance = -math.inf
        self._bucket = None
        self._app_buckets = {}
        self._last_apps_t = None
        self._last_sample_t = None
        self._conditions = {}
        self._condition_peaks = {}
        self._closed = False
        self._reload_config(force=True)
        self.maintain()

    def _reload_config(self, force=False):
        now = self.clock()
        if not force and now - self._last_config_check < 5:
            return
        self._last_config_check = now
        try:
            stat = os.stat(self.config_path)
            signature = (stat.st_mtime_ns, stat.st_size)
            if signature == self._config_signature:
                return
            with open(self.config_path, encoding="utf-8") as handle:
                config = json.load(handle)
            if not isinstance(config, dict):
                return
        except (OSError, ValueError):
            return  # Preserve the last valid configuration during an atomic update.
        self._config_signature = signature
        self.config = dict(DEFAULTS, **config)

    @property
    def retention_days(self):
        return int(_bounded(self.config.get("performance_history_days"), 1, 1, 7))

    @property
    def max_bytes(self):
        limit = int(_bounded(self.config.get("performance_history_max_gb"), 1, 0.01, 100) * 1e9)
        # The resource-history JSON belongs to the same user-facing log budget.
        try:
            own_history = os.path.getsize(os.path.join(self.data_dir, "resource-history.json"))
        except OSError:
            own_history = 0
        return max(0, limit - own_history)

    def _flush(self):
        if self._bucket is None and not self._app_buckets:
            return
        b = self._bucket
        with self.con:
            if b is not None:
                self.con.execute("""INSERT OR REPLACE INTO samples
                    (bucket,first,last,payload,sums,weights,peaks,count) VALUES (?,?,?,?,?,?,?,?)""",
                    (b["bucket"], b["first"], b["last"], json.dumps(b["payload"], ensure_ascii=False),
                     json.dumps(b["sums"]), json.dumps(b["weights"]), json.dumps(b["peaks"]), b["count"]))
            for app in self._app_buckets.values():
                self.con.execute("""INSERT OR REPLACE INTO application_samples
                    (app_key,bucket,first,last,name,app_path,cpu_sum,cpu_weight,cpu_peak,mem_sum,mem_weight,mem_peak)
                    VALUES(:app_key,:bucket,:first,:last,:name,:app_path,:cpu_sum,:cpu_weight,:cpu_peak,:mem_sum,:mem_weight,:mem_peak)""", app)

    def ingest(self, sample):
        if not isinstance(sample, dict) or not _number(sample.get("t")):
            return []
        sample = _sanitize(sample)
        stamp = float(sample["t"])
        if stamp < 0 or stamp > self.clock() + 60:
            return []
        self._reload_config()
        # Backwards time is not allowed to overwrite an earlier complete bucket.
        if self._last_sample_t is not None and stamp <= self._last_sample_t:
            self._conditions.clear()
            self._condition_peaks.clear()
            return []
        gap = self._last_sample_t is None or stamp - self._last_sample_t > 15
        if gap:
            self._conditions.clear()
            self._condition_peaks.clear()
        weight = 1 if gap else min(BUCKET_SECONDS, stamp - self._last_sample_t)
        self._last_sample_t = stamp
        key = int(stamp // BUCKET_SECONDS) * BUCKET_SECONDS
        if self._bucket is None or self._bucket["bucket"] != key:
            self._flush()
            previous = self.con.execute("SELECT * FROM samples WHERE bucket=?", (key,)).fetchone()
            if previous:
                self._bucket = {"bucket": key, "first": previous["first"], "last": previous["last"],
                                "payload": json.loads(previous["payload"]), "sums": json.loads(previous["sums"]),
                                "weights": json.loads(previous["weights"]), "peaks": json.loads(previous["peaks"]),
                                "count": previous["count"]}
                if stamp <= previous["last"]:
                    return []
            else:
                self._bucket = {"bucket": key, "first": stamp, "last": stamp, "payload": {},
                                "sums": {}, "weights": {}, "peaks": {}, "count": 0}
        b = self._bucket
        payload = {k: copy.deepcopy(v) for k, v in sample.items() if k not in ("top", "peaks")}
        payload["gap"] = gap or b["payload"].get("gap", False)
        b["payload"], b["last"] = payload, stamp
        b["count"] += 1
        for path, value in _flatten(payload).items():
            b["sums"][path] = b["sums"].get(path, 0) + value * weight
            b["weights"][path] = b["weights"].get(path, 0) + weight
            b["peaks"][path] = max(b["peaks"].get(path, value), value)
        events = self._evaluate(sample, gap)
        events.extend(self._observe_applications(sample, gap))
        if self.clock() - self._last_maintenance >= 60:
            self.maintain()
        return events

    def _processes(self, sample, kind):
        top = sample.get("top")
        if not isinstance(top, dict):
            return []
        result, seen = [], set()
        primary = "mem" if kind == "memory" else "cpu"
        for group in (primary, "cpu", "mem"):
            rows = top.get(group, [])
            if not isinstance(rows, list):
                continue
            for row in rows[:6]:
                if not isinstance(row, dict) or not isinstance(row.get("name"), str):
                    continue
                pid = row.get("pid")
                if not isinstance(pid, int) or isinstance(pid, bool) or pid <= 0 or pid in seen:
                    continue
                seen.add(pid)
                item = {"pid": pid, "name": row["name"][:256]}
                for field in ("app_name", "app_path", "start"):
                    if isinstance(row.get(field), str):
                        item[field] = row[field][:1024]
                for field in ("cpu", "mem"):
                    if _number(row.get(field)):
                        item[field] = row[field]
                result.append(item)
                if len(result) == 10:
                    return result
        return result

    def _application_groups(self, rows):
        groups = {}
        disabled = set(self.config.get("perf_off") or [])
        fields_by_card = {"cpu": ("cpu",), "mem": ("mem",), "disk": ("disk_read", "disk_write"), "net": ("net_in", "net_out")}
        for row in rows:
            if not isinstance(row, dict) or not isinstance(row.get("name"), str):
                continue
            pid = row.get("pid")
            if not isinstance(pid, int) or isinstance(pid, bool) or pid <= 0:
                continue
            row = dict(row)
            for card, fields in fields_by_card.items():
                if card in disabled:
                    for field in fields:
                        row[field] = None
            path = row.get("app_path")
            path = path[:4096] if isinstance(path, str) and path else None
            key = path or "process:" + row["name"][:256]
            group = groups.setdefault(key, {"app_key": key, "name": row.get("app_name") or row["name"],
                                           "app_path": path, "rows": [], "cpu": None, "mem": None,
                                           "disk": None, "network": None})
            group["rows"].append(row)
            for metric, fields in (("cpu", ("cpu",)), ("mem", ("mem",)),
                                   ("disk", ("disk_read", "disk_write")), ("network", ("net_in", "net_out"))):
                values = [row.get(field) for field in fields]
                if all(_number(value) and value >= 0 for value in values):
                    group[metric] = (group[metric] or 0) + sum(values)
        return groups

    def _observe_applications(self, sample, gap):
        if self.config.get("app_alerts_enabled") is False:
            self._reset_application_conditions()
            with self.con:
                self.con.execute("UPDATE alert_state SET active=0 WHERE active<>0 AND key LIKE 'application_%'")
        top = sample.get("top")
        if not isinstance(top, dict) or not isinstance(top.get("processes"), list):
            self._reset_application_conditions()
            return []
        stamp = top.get("sampled_at", sample["t"])
        if not _number(stamp) or stamp > sample["t"] + 2 or stamp < sample["t"] - 15:
            self._reset_application_conditions()
            return []
        if self._last_apps_t is not None and stamp <= self._last_apps_t:
            return []  # mpmon repeats one process snapshot between enumerations.
        app_gap = gap or self._last_apps_t is None or stamp - self._last_apps_t > 15
        if app_gap:
            self._reset_application_conditions()
        weight = 1 if app_gap else min(BUCKET_SECONDS, stamp - self._last_apps_t)
        self._last_apps_t = stamp
        groups = self._application_groups(top["processes"])
        bucket = int(stamp // BUCKET_SECONDS) * BUCKET_SECONDS
        if self._app_buckets and next(iter(self._app_buckets.values()))["bucket"] != bucket:
            self._flush()
            self._app_buckets.clear()
        for key, group in groups.items():
            if group["cpu"] is None and group["mem"] is None:
                continue
            b = self._app_buckets.get(key)
            if b is None:
                previous = self.con.execute("SELECT * FROM application_samples WHERE app_key=? AND bucket=?", (key, bucket)).fetchone()
                b = dict(previous) if previous else {"app_key": key, "bucket": bucket, "first": stamp, "last": stamp,
                    "name": str(group["name"])[:256], "app_path": group["app_path"],
                    "cpu_sum": 0, "cpu_weight": 0, "cpu_peak": None,
                    "mem_sum": 0, "mem_weight": 0, "mem_peak": None}
                self._app_buckets[key] = b
                if previous and stamp <= previous["last"]:
                    continue
            b["last"] = stamp
            for metric in ("cpu", "mem"):
                value = group[metric]
                if _number(value):
                    b[metric + "_sum"] += value * weight
                    b[metric + "_weight"] += weight
                    old = b[metric + "_peak"]
                    b[metric + "_peak"] = value if old is None else max(old, value)
        return self._evaluate_applications(groups, stamp)

    def _reset_application_conditions(self):
        for key in list(self._conditions):
            if key.startswith("application_"):
                self._conditions.pop(key, None)
                self._condition_peaks.pop(key, None)

    def _evaluate_applications(self, groups, stamp):
        if self.config.get("alerts_enabled") is False or self.config.get("app_alerts_enabled") is False:
            self._reset_application_conditions()
            with self.con:
                self.con.execute("UPDATE alert_state SET active=0 WHERE key LIKE 'application_%'")
            return []
        specs = (("cpu", "alert_app_cpu_percent", 1, "%", "CPU"),
                 ("memory", "alert_app_memory_gb", 1e9, " GB", "内存"),
                 ("disk", "alert_app_disk_mbps", 1e6, " MB/s", "磁盘读写"),
                 ("network", "alert_app_network_mbps", 1e6, " MB/s", "网络收发"))
        observed, events = set(), []
        states = {row["key"]: row for row in self.con.execute("SELECT key,active,last_event FROM alert_state WHERE key LIKE 'application_%'")}
        disabled = set(self.config.get("perf_off") or [])
        for app_key, group in groups.items():
            for metric, threshold_key, scale, unit, label in specs:
                kind = "application_" + metric
                key = kind + ":" + app_key
                observed.add(key)
                raw = group["mem" if metric == "memory" else metric]
                value = raw / scale if _number(raw) else None
                threshold = self.config.get(threshold_key, DEFAULTS[threshold_key])
                state = states.get(key)
                card = {"memory": "mem", "network": "net"}.get(metric, metric)
                enabled = card not in disabled and _number(threshold) and threshold > 0
                abnormal = enabled and _number(value) and value >= threshold
                if not abnormal:
                    self._conditions.pop(key, None)
                    self._condition_peaks.pop(key, None)
                    if state and state["active"] and (not enabled or _number(value)):
                        with self.con:
                            self.con.execute("UPDATE alert_state SET active=0 WHERE key=? AND active<>0", (key,))
                    continue
                since = self._conditions.setdefault(key, stamp)
                peak = self._condition_peaks.get(key)
                if peak is None or value > peak[0]:
                    peak = (value, stamp, group["rows"][:10])
                    self._condition_peaks[key] = peak
                duration = _bounded(self.config.get("alert_app_seconds"), 60, 0, 3600)
                title = "%s %s持续占用过高" % (group["name"], label)
                if state and state["active"]:
                    event = self.con.execute("SELECT id,value FROM events WHERE kind=? AND app_key=? ORDER BY id DESC LIMIT 1", (kind, app_key)).fetchone()
                    if event and value > event["value"]:
                        message = "%s：峰值 %s%s，阈值 %s%s。" % (title, round(value, 1), unit, threshold, unit)
                        with self.con:
                            self.con.execute("UPDATE events SET ts=?,value=?,message=?,processes=? WHERE id=?",
                                (stamp, value, message, json.dumps(group["rows"][:10], ensure_ascii=False), event["id"]))
                    continue
                if stamp - since < duration:
                    continue
                cooldown = _bounded(self.config.get("alert_cooldown_minutes"), 30, 0, 1440) * 60
                with self.con:
                    self.con.execute("BEGIN IMMEDIATE")
                    state = self.con.execute("SELECT active,last_event FROM alert_state WHERE key=?", (key,)).fetchone()
                    if state and (state["active"] or stamp - state["last_event"] < cooldown):
                        continue
                    peak_value, peak_stamp, processes = peak
                    message = "%s：峰值 %s%s，阈值 %s%s，持续至少 %s 秒。" % (title, round(peak_value, 1), unit, threshold, unit, int(duration))
                    event = self._insert_event(peak_stamp, kind, title, message, peak_value, threshold, processes, group["app_path"], app_key)
                    self.con.execute("INSERT OR REPLACE INTO alert_state(key,active,last_event) VALUES(?,1,?)", (key, stamp))
                events.append(event)
        # A process/application disappearing breaks its episode. Reappearance
        # still observes persisted cooldown, and starts a new duration window.
        for key in list(self._conditions):
            if key.startswith("application_") and key not in observed:
                self._conditions.pop(key, None)
                self._condition_peaks.pop(key, None)
        with self.con:
            for state in states.values():
                if state["active"] and state["key"] not in observed:
                    self.con.execute("UPDATE alert_state SET active=0 WHERE key=?", (state["key"],))
        return events

    def _evaluate(self, sample, gap):
        if self.config.get("alerts_enabled") is False:
            self._conditions.clear()
            self._condition_peaks.clear()
            with self.con:
                self.con.execute("UPDATE alert_state SET active=0 WHERE active<>0")
            return []
        stamp = sample["t"]
        cpu = sample.get("cpu", {}).get("total") if isinstance(sample.get("cpu"), dict) else None
        pressure = sample.get("mem", {}).get("pressure") if isinstance(sample.get("mem"), dict) else None
        disk_free = sample.get("disk", {}).get("free") if isinstance(sample.get("disk"), dict) else None
        disk_gb = disk_free / 1e9 if _number(disk_free) else None
        sensor = sample.get("sensors", {})
        temperatures = []
        if isinstance(sensor, dict):
            temperatures.extend(v for k, v in sensor.items() if k in ("cpu", "gpu", "ssd", "battery") and _number(v))
            temperatures.extend(r["celsius"] for r in sensor.get("temperatures", [])
                                if isinstance(r, dict) and _number(r.get("celsius")))
        temperature = max(temperatures) if temperatures else None
        specs = [
            ("cpu", cpu, "alert_cpu_percent", "alert_cpu_seconds", "CPU 持续高负载", "%"),
            ("disk_free", disk_gb, "alert_free_gb", None, "磁盘空间不足", "GB"),
            ("temperature", temperature, "alert_temperature_c", "alert_temperature_seconds", "温度持续过高", "°C"),
            ("memory", pressure, "alert_memory_pressure", "alert_memory_seconds", "内存压力持续异常", ""),
        ]
        result = []
        for kind, value, threshold_key, duration_key, title, unit in specs:
            threshold = self.config.get(threshold_key, DEFAULTS[threshold_key])
            enabled = _number(threshold) and threshold > 0
            state = self.con.execute("SELECT active,last_event FROM alert_state WHERE key=?", (kind,)).fetchone()
            active = bool(state and state["active"])
            abnormal = _number(value) and (value < threshold if kind == "disk_free" else value >= threshold)
            if not enabled or not abnormal:
                self._conditions.pop(kind, None)
                self._condition_peaks.pop(kind, None)
                # Unknown readings break continuity without claiming recovery.
                if active and (not enabled or (_number(value) and not abnormal)):
                    with self.con:
                        self.con.execute("UPDATE alert_state SET active=0 WHERE key=?", (kind,))
                continue
            since = self._conditions.setdefault(kind, stamp)
            duration = _bounded(self.config.get(duration_key), DEFAULTS[duration_key], 0, 3600) if duration_key else 0
            peak = self._condition_peaks.get(kind)
            if peak is None or (value < peak[0] if kind == "disk_free" else value > peak[0]):
                peak = (value, stamp, self._processes(sample, kind))
                self._condition_peaks[kind] = peak
            if active:
                # An episode is represented by its peak, together with the
                # applications active at that instant, rather than only the
                # first reading that crossed the threshold.
                event = self.con.execute("SELECT id,value FROM events WHERE kind=? ORDER BY id DESC LIMIT 1", (kind,)).fetchone()
                if event and (_number(event["value"]) and (value < event["value"] if kind == "disk_free" else value > event["value"])):
                    message = "%s：峰值 %s%s，阈值 %s%s。" % (title, round(value, 1), unit, threshold, unit)
                    with self.con:
                        self.con.execute("UPDATE events SET ts=?,value=?,message=?,processes=? WHERE id=?",
                                         (stamp, value, message, json.dumps(self._processes(sample, kind), ensure_ascii=False), event["id"]))
                continue
            if stamp - since < duration:
                continue
            cooldown = _bounded(self.config.get("alert_cooldown_minutes"), 30, 0, 1440) * 60
            # Creation and episode state share a transaction so concurrent readers
            # never observe a notification marker without its event.
            with self.con:
                self.con.execute("BEGIN IMMEDIATE")
                state = self.con.execute("SELECT active,last_event FROM alert_state WHERE key=?", (kind,)).fetchone()
                if state and (state["active"] or stamp - state["last_event"] < cooldown):
                    continue
                peak_value, peak_stamp, peak_processes = peak
                message = "%s：峰值 %s%s，阈值 %s%s，持续至少 %s 秒。" % (title, round(peak_value, 1), unit, threshold, unit, int(duration))
                event = self._insert_event(peak_stamp, kind, title, message, peak_value, threshold, peak_processes, None)
                self.con.execute("INSERT OR REPLACE INTO alert_state(key,active,last_event) VALUES(?,1,?)", (kind, stamp))
            result.append(event)
        return result

    def _insert_event(self, stamp, kind, title, message, value, threshold, processes, path, app_key=None):
        cursor = self.con.execute("""INSERT INTO events(ts,kind,title,message,value,threshold,processes,path,app_key)
            VALUES(?,?,?,?,?,?,?,?,?)""", (stamp, kind, title, message, value if _number(value) else None,
            threshold if _number(threshold) else None, json.dumps(processes, ensure_ascii=False), path, app_key))
        return {"id": cursor.lastrowid, "ts": stamp, "kind": kind, "title": title,
                "message": message, "value": value, "threshold": threshold,
                "processes": processes, "path": path, "app_key": app_key,
                "process_note": APPLICATION_NOTE if app_key else PROCESS_NOTE}

    def observe_disk_space(self, free_bytes, threshold_gb):
        """Let periodic scans acknowledge recovery while the GUI is stopped."""
        self._reload_config(force=True)
        disabled = self.config.get("alerts_enabled") is False or not _number(threshold_gb) or threshold_gb <= 0
        recovered = _number(free_bytes) and _number(threshold_gb) and free_bytes >= threshold_gb * 1e9
        if disabled or recovered:
            self._conditions.pop("disk_free", None)
            self._condition_peaks.pop("disk_free", None)
            with self.con:
                self.con.execute("UPDATE alert_state SET active=0 WHERE key='disk_free'")

    def record_storage_event(self, kind, title, message, value, threshold, path=None, processes=None, ts=None):
        self._reload_config(force=True)
        if self.config.get("alerts_enabled") is False:
            return None
        stamp = float(ts) if _number(ts) else self.clock()
        key = kind + ":" + path if kind == "directory_growth" and path else kind
        cooldown = _bounded(self.config.get("alert_cooldown_minutes"), 30, 0, 1440) * 60
        with self.con:
            self.con.execute("BEGIN IMMEDIATE")
            previous = self.con.execute("SELECT active,last_event FROM alert_state WHERE key=?", (key,)).fetchone()
            if previous and (previous["active"] or stamp - previous["last_event"] < cooldown):
                return None
            event = self._insert_event(stamp, kind, title, message, value, threshold, processes or [], path)
            self.con.execute("INSERT OR REPLACE INTO alert_state(key,active,last_event) VALUES(?,0,?)", (key, stamp))
        return event

    def maintain(self, now=None):
        """Apply the age and capacity limits independently; the first wins."""
        now = self.clock() if now is None else now
        self._reload_config()
        self._flush()
        cutoff = now - self.retention_days * DAY
        with self.con:
            self.con.execute("DELETE FROM samples WHERE last<?", (cutoff,))
            self.con.execute("DELETE FROM application_samples WHERE last<?", (cutoff,))
            self.con.execute("DELETE FROM events WHERE ts<?", (cutoff,))
            self.con.execute("DELETE FROM alert_state WHERE key LIKE 'directory_growth:%' AND last_event<?", (cutoff,))
            self.con.execute("DELETE FROM alert_state WHERE key LIKE 'application_%' AND last_event<?", (cutoff,))
        if self._bucket is not None and self._bucket["last"] < cutoff:
            self._bucket = None
        self._app_buckets = {key: value for key, value in self._app_buckets.items() if value["last"] >= cutoff}
        self._last_maintenance = now
        self._checkpoint()
        # Reclaim free pages and WAL before sacrificing recent records. A size
        # limit must also apply to the latest day when it fills the quota.
        if self._allocated_bytes() > self.max_bytes:
            self._compact()
        for _ in range(32):
            if self._allocated_bytes() <= self.max_bytes:
                break
            count = self.con.execute("SELECT (SELECT count(*) FROM samples)+(SELECT count(*) FROM events)+(SELECT count(*) FROM application_samples)").fetchone()[0]
            if not count:
                break  # The SQLite schema itself is larger than this quota.
            oldest = self.con.execute("SELECT 'sample' AS source,bucket AS id,last AS ts,NULL AS app_key FROM samples "
                                      "UNION ALL SELECT 'event',id,ts,NULL FROM events "
                                      "UNION ALL SELECT 'application',bucket,last,app_key FROM application_samples ORDER BY ts LIMIT ?",
                                      (max(1, count // 4),)).fetchall()
            with self.con:
                for row in oldest:
                    if row["source"] == "sample":
                        self.con.execute("DELETE FROM samples WHERE bucket=?", (row["id"],))
                        if self._bucket is not None and self._bucket["bucket"] == row["id"]:
                            self._bucket = None
                    elif row["source"] == "application":
                        self.con.execute("DELETE FROM application_samples WHERE app_key=? AND bucket=?", (row["app_key"], row["id"]))
                        buffered = self._app_buckets.get(row["app_key"])
                        if buffered and buffered["bucket"] == row["id"]:
                            self._app_buckets.pop(row["app_key"], None)
                    else:
                        self.con.execute("DELETE FROM events WHERE id=?", (row["id"],))
            self._compact()

    def _compact(self):
        try:
            self.con.execute("PRAGMA busy_timeout=50")
            try:
                if self.con.execute("PRAGMA freelist_count").fetchone()[0]:
                    self.con.execute("VACUUM")
                self.con.execute("PRAGMA wal_checkpoint(TRUNCATE)")
            except sqlite3.OperationalError:
                pass  # Busy readers retain their snapshots; retry next minute.
        finally:
            self.con.execute("PRAGMA busy_timeout=15000")

    def _checkpoint(self):
        try:
            self.con.execute("PRAGMA wal_checkpoint(PASSIVE)")
        except sqlite3.OperationalError:
            pass

    def _allocated_bytes(self):
        total = 0
        for suffix in ("", "-wal", "-shm"):
            try:
                total += os.path.getsize(self.path + suffix)
            except OSError:
                pass
        return total

    def storage(self):
        allocated = self._allocated_bytes()
        return {"bytes": allocated, "limit_bytes": self.max_bytes, "over_limit": allocated > self.max_bytes,
                "minimum_days": 0, "max_days": self.retention_days}

    def history(self, seconds=DAY, max_points=720):
        self._reload_config(force=True)
        self.maintain()
        seconds = _bounded(seconds, DAY, 60, self.retention_days * DAY)
        max_points = int(_bounded(max_points, 720, 2, 5000))
        now = self.clock()
        rows = self.con.execute("SELECT * FROM samples WHERE last>=? ORDER BY bucket", (now - seconds,))
        width = max(BUCKET_SECONDS, int(math.ceil(seconds / max_points / BUCKET_SECONDS)) * BUCKET_SECONDS)
        groups = []
        for row in rows:
            payload = json.loads(row["payload"])
            point = {"key": int(row["bucket"] // width), "first": row["first"], "last": row["last"],
                     "payload": payload, "sums": json.loads(row["sums"]), "weights": json.loads(row["weights"]),
                     "peaks": json.loads(row["peaks"])}
            # Never bridge a sleep/restart gap just to hit a point budget.
            if groups and groups[-1]["key"] == point["key"] and point["first"] - groups[-1]["last"] <= 15 and not payload.get("gap"):
                group = groups[-1]
                payload["gap"] = group["payload"].get("gap", False)
                group["last"], group["payload"] = point["last"], payload
                for path, value in point["sums"].items():
                    group["sums"][path] = group["sums"].get(path, 0) + value
                    group["weights"][path] = group["weights"].get(path, 0) + point["weights"][path]
                    group["peaks"][path] = max(group["peaks"].get(path, point["peaks"][path]), point["peaks"][path])
            else:
                groups.append(point)
        samples = []
        for group in groups:
            sample = group["payload"]
            for path, value in group["sums"].items():
                # Battery cycle counts, capacity estimates, and remaining-time
                # readings describe the last state, not fractional states
                # invented by averaging multiple readings. Temperatures are
                # continuous and remain useful as averages plus their peaks.
                if path.startswith("battery.") and path != "battery.temperature":
                    continue
                if path.endswith((".rx_total", ".tx_total", ".read_total", ".write_total")):
                    continue
                # Categorical pressure is represented by the peak level instead
                # of an invented fractional macOS pressure level.
                mean = group["peaks"][path] if path == "mem.pressure" else value / group["weights"][path]
                _assign_existing(sample, path, mean)
            sample["t"] = group["last"]
            sample["first_t"] = group["first"]
            sample["peaks"] = group["peaks"]
            samples.append(sample)
        extent = self.con.execute("SELECT min(first),max(last),count(*) FROM samples").fetchone()
        return {"ok": True, "samples": samples, "retention_days": self.retention_days, "seconds": seconds,
                "earliest": extent[0], "latest": extent[1], "buckets": extent[2], "storage": self.storage(),
                "bucket_seconds": BUCKET_SECONDS}

    def events(self, limit=100, seconds=None):
        self._reload_config(force=True)
        self.maintain()
        limit = int(_bounded(limit, 100, 1, 1000))
        seconds = _bounded(seconds, self.retention_days * DAY, 60, self.retention_days * DAY)
        rows = self.con.execute("SELECT * FROM events WHERE ts>=? ORDER BY ts DESC,id DESC LIMIT ?",
                                (self.clock() - seconds, limit)).fetchall()
        result = []
        for row in rows:
            event = dict(row)
            event["processes"] = json.loads(event["processes"])
            event["process_note"] = APPLICATION_NOTE if event.get("app_key") else PROCESS_NOTE
            result.append(event)
        return {"ok": True, "events": result, "retention_days": self.retention_days, "seconds": seconds}

    def application_history(self, app_key, seconds=3600, max_points=720):
        """Return one application's recorded CPU/memory, preserving collection gaps."""
        if not isinstance(app_key, str) or not app_key or len(app_key) > 4096:
            raise ValueError("请选择要查看历史的应用")
        self._reload_config(force=True)
        self.maintain()
        seconds = _bounded(seconds, 3600, 60, self.retention_days * DAY)
        max_points = int(_bounded(max_points, 720, 2, 5000))
        rows = self.con.execute("SELECT * FROM application_samples WHERE app_key=? AND last>=? ORDER BY bucket",
                                (app_key, self.clock() - seconds))
        width = max(BUCKET_SECONDS, int(math.ceil(seconds / max_points / BUCKET_SECONDS)) * BUCKET_SECONDS)
        groups = []
        for row in rows:
            point = dict(row)
            point["key"] = int(point["bucket"] // width)
            if groups and groups[-1]["key"] == point["key"] and point["first"] - groups[-1]["last"] <= 15:
                group = groups[-1]
                group["last"] = point["last"]
                for metric in ("cpu", "mem"):
                    group[metric + "_sum"] += point[metric + "_sum"]
                    group[metric + "_weight"] += point[metric + "_weight"]
                    values = [value for value in (group[metric + "_peak"], point[metric + "_peak"]) if value is not None]
                    group[metric + "_peak"] = max(values) if values else None
            else:
                point["gap"] = not groups or point["first"] - groups[-1]["last"] > 15
                groups.append(point)
        samples = []
        for group in groups:
            point = {"t": group["last"], "first_t": group["first"], "gap": group.get("gap", False)}
            for metric in ("cpu", "mem"):
                weight = group[metric + "_weight"]
                point[metric] = group[metric + "_sum"] / weight if weight else None
                point[metric + "_peak"] = group[metric + "_peak"]
            samples.append(point)
        extent = self.con.execute("SELECT min(first),max(last),count(*) FROM application_samples WHERE app_key=?", (app_key,)).fetchone()
        return {"ok": True, "app_key": app_key, "samples": samples, "seconds": seconds,
                "retention_days": self.retention_days, "bucket_seconds": BUCKET_SECONDS,
                "earliest": extent[0], "latest": extent[1], "buckets": extent[2]}

    def close(self):
        if not self._closed:
            self._flush()
            self._checkpoint()
            self.con.close()
            self._closed = True

    def __enter__(self):
        return self

    def __exit__(self, *args):
        self.close()
