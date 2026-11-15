"""Custom storage ranges use real snapshots and exclude permission/scope jumps."""
import importlib.util
import json
from pathlib import Path
import sqlite3
import tempfile
import unittest
from unittest import mock

SPEC = importlib.util.spec_from_file_location('macpulse_custom_range', Path(__file__).resolve().parents[1] / 'macpulse.py')
mp = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(mp)


class CustomPeriodTests(unittest.TestCase):
    def setUp(self):
        self.con = sqlite3.connect(':memory:')
        self.con.executescript(mp.SCHEMA)
        self.con.execute('ALTER TABLE snapshots ADD COLUMN volumes TEXT')
        self.cfg = dict(mp.DEFAULT_CONFIG, min_growth_mb=.01)
        self.addCleanup(self.con.close)

    def snapshot(self, ts, sizes, roots=None, denied=None):
        roots = roots or ['/fixture']
        cursor = self.con.execute('INSERT INTO snapshots(ts,total,free,seconds,roots,denied) VALUES(?,?,?,?,?,?)',
                                 (ts, 10000, 5000, 1, json.dumps(roots), json.dumps(denied or [])))
        sid = cursor.lastrowid
        for path, kb in sizes.items():
            self.con.execute('INSERT OR IGNORE INTO paths(path) VALUES (?)', (path,))
            pid = self.con.execute('SELECT id FROM paths WHERE path=?', (path,)).fetchone()[0]
            self.con.execute('INSERT INTO sizes(snap,pid,kb) VALUES (?,?,?)', (sid, pid, kb))
        self.con.commit()

    def test_empty_and_single_snapshot_have_no_comparison(self):
        self.assertIsNone(mp.custom_period_data(self.con, self.cfg, 86400)['period'])
        self.snapshot(100000, {'/fixture': 100})
        self.assertEqual(mp.custom_period_data(self.con, self.cfg, 86400)['delta'], {})

    def test_nearest_prior_snapshot_and_actual_span_are_used(self):
        self.snapshot(100000, {'/fixture': 100})
        self.snapshot(100000 + 2 * 86400, {'/fixture': 200})
        self.snapshot(100000 + 10 * 86400, {'/fixture': 400})
        recent = mp.custom_period_data(self.con, self.cfg, 8 * 86400)
        self.assertEqual(recent['delta']['/fixture'], 200)
        self.assertEqual(recent['period']['span'], 8 * 86400)
        earlier = mp.custom_period_data(self.con, self.cfg, 10 * 86400)
        self.assertEqual(earlier['delta']['/fixture'], 300)

    def test_permission_and_new_scope_are_not_reported_as_growth(self):
        self.snapshot(100000, {'/fixture': 100, '/fixture/data': 100}, denied=['/fixture/secret'])
        self.snapshot(100000 + 8 * 86400, {'/fixture': 1300, '/fixture/data': 300,
            '/fixture/secret': 1000, '/newscope': 900}, roots=['/fixture', '/newscope'])
        result = mp.custom_period_data(self.con, self.cfg, 8 * 86400)
        self.assertEqual(result['delta']['/fixture'], 200)
        self.assertEqual(result['delta']['/fixture/data'], 200)
        self.assertNotIn('/fixture/secret', result['delta'])
        self.assertNotIn('/newscope', result['delta'])
        self.assertEqual(result['culprits'], [('/fixture/data', 300, 200)])

    def test_export_keeps_permission_boundaries_below_chart_size_threshold(self):
        self.snapshot(100000, {'/fixture': 100, '/fixture/data': 100}, denied=['/fixture/secret'])
        self.snapshot(100000 + 8 * 86400, {'/fixture': 1300, '/fixture/data': 300, '/fixture/secret': 1000})
        with tempfile.TemporaryDirectory() as temporary:
            report = str(Path(temporary) / 'report.html')
            with mock.patch.object(mp, 'REPORT_PATH', report), mock.patch.object(mp, 'HOME', '/fixture'), \
                    mock.patch.object(mp, 'match_hints', return_value=[]), mock.patch.object(mp, 'active_hints', return_value=[]), \
                    mock.patch.object(mp, 'ai_summary', return_value={}), mock.patch.object(mp, 'open_deleted_files', return_value=None), \
                    mock.patch.object(mp, 'root_volume_name', return_value='Fixture Disk'):
                mp.build_report(self.con, self.cfg)
            content = Path(report).read_text()
        payload = json.loads(content.split('<script id="mp-data" type="application/json">', 1)[1].split('</script>', 1)[0])
        self.assertEqual(payload['snap_scopes'][0]['denied'], ['/fixture/secret'])
        self.assertEqual(payload['snap_scopes'][1]['denied'], [])
        self.assertEqual(payload['history']['/fixture/secret'], [0, 1000])

    def test_invalid_or_unbounded_ranges_are_rejected(self):
        for seconds in [0, -1, 3599, float('nan'), float('inf'), 3651 * 86400, 'invalid']:
            with self.subTest(seconds=seconds), self.assertRaises(ValueError):
                mp.custom_period_data(self.con, self.cfg, seconds)


if __name__ == '__main__':
    unittest.main()
