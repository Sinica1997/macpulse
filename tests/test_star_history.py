"""Sparse histories must show actual calendar dates, without invented stars."""
from datetime import datetime, timezone
import unittest
import xml.etree.ElementTree as ET

from scripts.star_history import date_ticks, render


class StarHistoryTests(unittest.TestCase):
    def test_ticks_cross_month_in_calendar_order(self):
        start = datetime(2026, 11, 29, tzinfo=timezone.utc)
        end = datetime(2026, 12, 2, tzinfo=timezone.utc)
        ticks = date_ticks(start, end)
        self.assertEqual([label for label, _ in ticks], ["2026-11-29", "2026-11-30", "2026-12-01", "2026-12-02"])
        self.assertTrue(all(start <= date <= end for _, date in ticks))

    def test_no_stars_remains_zero_and_valid_svg(self):
        start = datetime(2026, 12, 1, 14, tzinfo=timezone.utc)
        end = datetime(2026, 12, 2, 9, tzinfo=timezone.utc)
        svg = render("owner/project", start, [], end)
        ET.fromstring(svg)
        self.assertIn("0 Stars", svg)
        self.assertIn("暂无 Star 记录", svg)
        self.assertNotIn("2026-12-03", svg)

    def test_future_and_precreation_dates_do_not_add_stars(self):
        start = datetime(2026, 12, 1, tzinfo=timezone.utc)
        end = datetime(2026, 12, 2, tzinfo=timezone.utc)
        values = [datetime(2026, 11, 30, tzinfo=timezone.utc), start, end,
                  datetime(2026, 12, 3, tzinfo=timezone.utc)]
        svg = render("owner/project", start, values, end)
        self.assertIn("2 Stars", svg)
        self.assertNotIn("3 Stars", svg)

    def test_same_day_uses_clock_labels_without_fake_days(self):
        start = datetime(2026, 12, 2, tzinfo=timezone.utc)
        end = datetime(2026, 12, 2, 12, tzinfo=timezone.utc)
        self.assertEqual([label for label, _ in date_ticks(start, end)], ["2026-12-02 00:00", "2026-12-02 12:00"])

    def test_partial_last_day_does_not_shift_calendar_ticks(self):
        start = datetime(2026, 11, 29, tzinfo=timezone.utc)
        end = datetime(2026, 12, 2, 8, 44, tzinfo=timezone.utc)
        ticks = date_ticks(start, end)
        self.assertEqual([label for label, _ in ticks], ["2026-11-29", "2026-11-30", "2026-12-01", "2026-12-02"])
        self.assertTrue(all(date.hour == date.minute == date.second == 0 for _, date in ticks))
        root = ET.fromstring(render("owner/project", start, [], end))
        labels = [node for node in root.findall("{http://www.w3.org/2000/svg}text") if node.get("y") == "332"]
        expected_last = 76 + 880 * (ticks[-1][1] - start).total_seconds() / (end - start).total_seconds()
        self.assertAlmostEqual(float(labels[-1].get("x")), expected_last, places=2)

    def test_long_history_ticks_stay_at_calendar_midnight(self):
        start = datetime(2026, 1, 1, tzinfo=timezone.utc)
        end = datetime(2026, 12, 2, 8, 44, tzinfo=timezone.utc)
        ticks = date_ticks(start, end)
        self.assertEqual(len(ticks), 5)
        self.assertEqual(ticks[0][0], "2026-01-01")
        self.assertEqual(ticks[-1][0], "2026-12-02")
        self.assertTrue(all(date.hour == date.minute == date.second == 0 for _, date in ticks))

    def test_edge_date_labels_align_inward_to_avoid_clipping(self):
        start = datetime(2026, 12, 2, tzinfo=timezone.utc)
        end = datetime(2026, 12, 2, 8, 44, tzinfo=timezone.utc)
        root = ET.fromstring(render("owner/project", start, [], end))
        labels = [node for node in root.findall("{http://www.w3.org/2000/svg}text") if node.get("y") == "332"]
        self.assertEqual([(node.get("x"), node.get("text-anchor")) for node in labels],
                         [("76.00", "start"), ("956.00", "end")])


if __name__ == "__main__":
    unittest.main()
