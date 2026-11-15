"""Storage anomaly events recorded by scans (standard library only).

The always-on native app owns ``performance.db``: it samples the machine in
process, writes the compact history tables and evaluates live alerts.  Scans
run as short-lived Python jobs and only need to add storage events (low free
space, fast-growing directories) to the same ``events`` / ``alert_state``
tables, so they appear next to the events the app records.

This module never creates or changes the history tables.
"""
from __future__ import annotations

import json
import math
import os
import sqlite3
import time


DEFAULTS = {
    "alerts_enabled": True,
    "alert_free_gb": 20,
    "alert_cooldown_minutes": 30,
}
PROCESS_NOTE = "关联进程仅表示异常发生时同时活跃，不能据此认定它们是原因。"
APPLICATION_NOTE = "此处记录该应用及其子进程的实际合计占用。CPU 百分比以整机总算力为 100%。"
# Written by versions that recorded history from Python; the native app migrates and drops them.
LEGACY_TABLES = ("samples", "application_samples")


def _number(value):
    return isinstance(value, (int, float)) and not isinstance(value, bool) and math.isfinite(value)


def _bounded(value, default, low, high):
    return max(low, min(high, float(value))) if _number(value) else default


class EventStore:
    """Anomaly episodes shared with the native app."""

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
            CREATE TABLE IF NOT EXISTS events (
                id INTEGER PRIMARY KEY AUTOINCREMENT, ts REAL NOT NULL,
                kind TEXT NOT NULL, title TEXT NOT NULL, message TEXT NOT NULL,
                value REAL, threshold REAL, processes TEXT NOT NULL, path TEXT, app_key TEXT);
            CREATE INDEX IF NOT EXISTS event_time ON events(ts);
            CREATE TABLE IF NOT EXISTS alert_state (
                key TEXT PRIMARY KEY, active INTEGER NOT NULL DEFAULT 0,
                last_event REAL NOT NULL DEFAULT 0);
        """)
        if "app_key" not in {row[1] for row in self.con.execute("PRAGMA table_info(events)")}:
            try:
                self.con.execute("ALTER TABLE events ADD COLUMN app_key TEXT")
            except sqlite3.OperationalError:
                # The app may discover the old schema at the same moment.
                # Accept only a migration completed by that peer.
                if "app_key" not in {row[1] for row in self.con.execute("PRAGMA table_info(events)")}:
                    raise
        self.config = dict(DEFAULTS)
        self._closed = False
        self._reload_config()

    def _reload_config(self):
        config = dict(DEFAULTS)
        try:
            with open(self.config_path, encoding="utf-8") as stream:
                loaded = json.load(stream)
            if isinstance(loaded, dict):
                config.update({key: loaded[key] for key in DEFAULTS if key in loaded})
        except (OSError, ValueError):
            pass
        self.config = config

    def observe_disk_space(self, free_bytes, threshold_gb):
        """Let periodic scans acknowledge recovery while the app is not running."""
        self._reload_config()
        disabled = self.config.get("alerts_enabled") is False or not _number(threshold_gb) or threshold_gb <= 0
        recovered = _number(free_bytes) and _number(threshold_gb) and free_bytes >= threshold_gb * 1e9
        if disabled or recovered:
            # Skip the write (and the WAL frame) when nothing is marked active.
            if self.con.execute("SELECT 1 FROM alert_state WHERE key='disk_free' AND active!=0").fetchone():
                with self.con:
                    self.con.execute("UPDATE alert_state SET active=0 WHERE key='disk_free'")

    def record_storage_event(self, kind, title, message, value, threshold, path=None, processes=None, ts=None):
        """Record one episode unless the same condition is active or still cooling down."""
        self._reload_config()
        if self.config.get("alerts_enabled") is False:
            return None
        stamp = float(ts) if _number(ts) else self.clock()
        key = kind + ":" + path if kind == "directory_growth" and path else kind
        cooldown = _bounded(self.config.get("alert_cooldown_minutes"), 30, 0, 1440) * 60
        processes = processes or []
        with self.con:
            self.con.execute("BEGIN IMMEDIATE")
            previous = self.con.execute("SELECT active,last_event FROM alert_state WHERE key=?", (key,)).fetchone()
            if previous and (previous["active"] or stamp - previous["last_event"] < cooldown):
                return None
            cursor = self.con.execute(
                "INSERT INTO events(ts,kind,title,message,value,threshold,processes,path,app_key) VALUES(?,?,?,?,?,?,?,?,NULL)",
                (stamp, kind, title, message, value if _number(value) else None, threshold if _number(threshold) else None,
                 json.dumps(processes, ensure_ascii=False), path))
            self.con.execute("INSERT OR REPLACE INTO alert_state(key,active,last_event) VALUES(?,0,?)", (key, stamp))
        return {"id": cursor.lastrowid, "ts": stamp, "kind": kind, "title": title, "message": message,
                "value": value, "threshold": threshold, "processes": processes, "path": path, "app_key": None,
                "process_note": PROCESS_NOTE}

    def events(self, limit=100, seconds=None):
        """Most recent episodes first."""
        limit = int(_bounded(limit, 100, 1, 1000))
        if _number(seconds):
            rows = self.con.execute("SELECT * FROM events WHERE ts>=? ORDER BY ts DESC, id DESC LIMIT ?",
                                    (self.clock() - seconds, limit)).fetchall()
        else:
            rows = self.con.execute("SELECT * FROM events ORDER BY ts DESC, id DESC LIMIT ?", (limit,)).fetchall()
        out = []
        for row in rows:
            try:
                processes = json.loads(row["processes"])
            except ValueError:
                processes = []
            out.append({"id": row["id"], "ts": row["ts"], "kind": row["kind"], "title": row["title"],
                        "message": row["message"], "value": row["value"], "threshold": row["threshold"],
                        "processes": processes, "path": row["path"], "app_key": row["app_key"],
                        "process_note": APPLICATION_NOTE if row["app_key"] else PROCESS_NOTE})
        return {"ok": True, "events": out}

    def close(self):
        if not self._closed:
            self._closed = True
            self.con.close()

    def __enter__(self):
        return self

    def __exit__(self, *args):
        self.close()
