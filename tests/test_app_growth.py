"""Application growth contracts; fixtures never scan or modify installed apps."""
import json
from pathlib import Path
import sqlite3
import tempfile
import unittest
import zlib

from macpulse_app_growth import ApplicationGrowth


class ApplicationGrowthTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name)
        self.home = self.root / "home"
        self.home.mkdir()
        self.data = self.root / "data"
        self.db = self.root / "history.db"
        self.calls = 0
        self.apps = [dict(path="/Applications/Alpha.app", name="Alpha", bundle_id="org.example.alpha")]
        self.growth = ApplicationGrowth(self.home, self.data, self.db, self.inventory)
        with sqlite3.connect(self.db) as con:
            con.executescript("""
                CREATE TABLE snapshots(id INTEGER PRIMARY KEY, ts INTEGER, roots TEXT, denied BLOB);
                CREATE TABLE paths(id INTEGER PRIMARY KEY, path TEXT UNIQUE);
                CREATE TABLE sizes(snap INTEGER,pid INTEGER,kb INTEGER,PRIMARY KEY(snap,pid)) WITHOUT ROWID;
            """)

    def inventory(self):
        self.calls += 1
        return {"apps": self.apps, "warnings": []}

    def snapshot(self, sid, entries, denied=(), roots=None):
        roots = roots or ["/Applications", str(self.home)]
        with sqlite3.connect(self.db) as con:
            con.execute("INSERT INTO snapshots VALUES (?,?,?,?)", (sid, sid * 86400, json.dumps(roots), zlib.compress(json.dumps(denied).encode())))
            for path, kb in entries.items():
                con.execute("INSERT OR IGNORE INTO paths(path) VALUES (?)", (path,))
                pid = con.execute("SELECT id FROM paths WHERE path=?", (path,)).fetchone()[0]
                con.execute("INSERT INTO sizes VALUES (?,?,?)", (sid, pid, kb))

    def item(self, result, name="Alpha"):
        return next(row for row in result["apps"] if row["name"] == name)

    def test_growth_and_nested_paths_are_not_double_counted(self):
        cache = str(self.home / "Library/Caches/org.example.alpha")
        self.snapshot(1, {"/Applications/Alpha.app": 100, "/Applications/Alpha.app/Contents": 90, cache: 20, cache + "/nested": 19})
        self.snapshot(2, {"/Applications/Alpha.app": 120, "/Applications/Alpha.app/Contents": 110, cache: 40, cache + "/nested": 39})
        row = self.item(self.growth.query())
        self.assertEqual(row["bytes"], 160 * 1024)
        self.assertEqual(row["delta"], 40 * 1024)
        self.assertAlmostEqual(row["rate"], 1 / 3)
        self.assertEqual(len(row["parts"]), 2)

    def test_missing_history_is_unknown_instead_of_zero(self):
        cache = str(self.home / "Library/Caches/org.example.alpha")
        self.snapshot(1, {"/Applications/Alpha.app": 100})
        self.snapshot(2, {"/Applications/Alpha.app": 110, cache: 30})
        row = self.item(self.growth.query())
        self.assertIsNone(row["delta"])
        self.assertIsNone(row["history"][0][1])
        self.assertEqual(row["history"][1][1], 140 * 1024)

    def test_missing_current_size_is_a_lower_bound(self):
        cache = str(self.home / "Library/Caches/org.example.alpha")
        self.snapshot(1, {"/Applications/Alpha.app": 100, cache: 20})
        self.snapshot(2, {"/Applications/Alpha.app": 110})
        row = self.item(self.growth.query())
        self.assertTrue(row["partial"])
        self.assertEqual(row["bytes"], 110 * 1024)
        self.assertIsNone(row["delta"])
        self.assertIsNone(next(p for p in row["parts"] if p["path"] == cache)["bytes"])

    def test_permission_change_does_not_become_growth(self):
        cache = str(self.home / "Library/Caches/org.example.alpha")
        self.snapshot(1, {"/Applications/Alpha.app": 100, cache: 20}, denied=[cache + "/private"])
        self.snapshot(2, {"/Applications/Alpha.app": 100, cache: 200})
        row = self.item(self.growth.query())
        self.assertIsNone(row["delta"])
        self.assertIsNone(row["history"][0][1])

    def test_scope_change_is_not_growth(self):
        cache = str(self.home / "Library/Caches/org.example.alpha")
        self.snapshot(1, {"/Applications/Alpha.app": 100, cache: 20}, roots=["/Applications"])
        self.snapshot(2, {"/Applications/Alpha.app": 100, cache: 200})
        self.assertIsNone(self.item(self.growth.query())["delta"])

    def test_shared_names_are_counted_once(self):
        self.apps.append(dict(path="/Applications/Other.app", name="Alpha", bundle_id="org.example.other"))
        shared = str(self.home / "Library/Application Support/Alpha")
        self.snapshot(1, {"/Applications/Alpha.app": 100, "/Applications/Other.app": 50, shared: 20})
        self.snapshot(2, {"/Applications/Alpha.app": 100, "/Applications/Other.app": 50, shared: 30})
        result = self.growth.query()
        self.assertEqual(sum(r["bytes"] for r in result["apps"]), 180 * 1024)
        shared_row = next(r for r in result["apps"] if r["shared"])
        self.assertEqual(shared_row["bytes"], 30 * 1024)
        self.assertEqual(len(shared_row["parts"][0]["owner_names"]), 2)
        self.assertTrue(all(r["shared_count"] == 1 for r in result["apps"] if not r["shared"]))

    def test_exact_matching_does_not_claim_similar_names_or_documents(self):
        self.snapshot(1, {"/Applications/Alpha.app": 100})
        self.snapshot(2, {"/Applications/Alpha.app": 110, str(self.home / "Library/Caches/org.example.alpha.beta"): 400,
                          str(self.home / "Documents/Alpha"): 500})
        self.assertEqual(self.item(self.growth.query())["bytes"], 110 * 1024)

    def test_inventory_is_cached_and_refreshable(self):
        self.growth.query()
        self.growth.query()
        self.assertEqual(self.calls, 1)
        self.growth.query(refresh=True)
        self.assertEqual(self.calls, 2)

    def test_single_snapshot_has_no_growth(self):
        self.snapshot(1, {"/Applications/Alpha.app": 100})
        result = self.growth.query()
        self.assertIsNone(result["base_ts"])
        self.assertIsNone(self.item(result)["delta"])

    def test_unknown_application_is_not_reported_as_empty(self):
        self.snapshot(1, {})
        row = self.item(self.growth.query())
        self.assertIsNone(row["bytes"])
        self.assertTrue(row["partial"])

    def test_query_preserves_database_schema_and_values(self):
        self.snapshot(1, {"/Applications/Alpha.app": 100})
        before = self.db.read_bytes()
        self.growth.query()
        self.assertEqual(self.db.read_bytes(), before)

    def test_missing_database_is_not_created(self):
        missing = self.root / "missing.db"
        growth = ApplicationGrowth(self.home, self.data, missing, self.inventory)
        self.assertEqual(growth.query()["snapshot_count"], 0)
        self.assertFalse(missing.exists())

    def test_invalid_period_is_rejected(self):
        for value in (True, None, 0, -1, float("nan"), float("inf"), "7d"):
            with self.subTest(value=value), self.assertRaises(ValueError):
                self.growth.query(value)


if __name__ == "__main__":
    unittest.main()
