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


if __name__ == "__main__":
    unittest.main()
