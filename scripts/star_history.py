#!/usr/bin/env python3
"""Render a dated Star history snapshot from GitHub's actual starred_at values."""
from __future__ import annotations

import argparse
from datetime import datetime, timedelta, timezone
from email.utils import parsedate_to_datetime
import html
import json
import math
import os
from pathlib import Path
import urllib.request


REPOSITORY = "Sinica1997/macpulse"


def parse_date(value):
    return datetime.fromisoformat(value.replace("Z", "+00:00")).astimezone(timezone.utc)


def date_ticks(start, end):
    """Use calendar dates for multi-day histories, clock labels for one day."""
    if start.date() == end.date():
        return list(dict((point.strftime("%Y-%m-%d %H:%M"), point)
                         for point in (start, end)).items())
    first = start.replace(hour=0, minute=0, second=0, microsecond=0)
    if first < start:
        first += timedelta(days=1)
    days = (end.date() - first.date()).days
    count = min(5, days + 1)
    offsets = [0] if count == 1 else sorted({round(days * i / (count - 1)) for i in range(count)})
    dates = [first + timedelta(days=offset) for offset in offsets]
    return [(point.strftime("%Y-%m-%d"), point) for point in dates]


def render(repository, created, stars, generated, *, source="GitHub API"):
    if generated < created:
        raise ValueError("GitHub generation date precedes repository creation")
    stars = sorted(value for value in stars if created <= value <= generated)
    start = created.replace(hour=0, minute=0, second=0, microsecond=0)
    end = max(generated, created)
    if end <= start:
        end = end.replace(second=1)
    width, height = 1000, 400
    left, right, top, bottom = 76, 956, 80, 306
    maximum = max(1, len(stars))
    step = max(1, math.ceil(maximum / 4))
    ceiling = max(step, math.ceil(maximum / step) * step)
    span = max(1, (end - start).total_seconds())
    def x(date):
        return left + (right - left) * (date - start).total_seconds() / span
    def y(value):
        return bottom - (bottom - top) * value / ceiling
    parts = [f'<svg xmlns="http://www.w3.org/2000/svg" width="{width}" height="{height}" viewBox="0 0 {width} {height}" role="img" aria-labelledby="title desc">',
             f'<title id="title">{html.escape(repository)} Star History</title>',
             f'<desc id="desc">{len(stars)} stars. Updated {generated:%Y-%m-%d %H:%M UTC}. Source: {html.escape(source)}. Horizontal axis uses UTC calendar dates.</desc>',
             '<style>text{font-family:-apple-system,BlinkMacSystemFont,Segoe UI,sans-serif;fill:#516077}.background{fill:#fff}.grid{stroke:#e7ecf3}.title{fill:#17243b;font-size:22px;font-weight:650}.note{font-size:13px}.tick{font-size:12px}@media(prefers-color-scheme:dark){.background{fill:#0d1117}text{fill:#9daabd}.title{fill:#e6edf3}.grid{stroke:#253043}}</style>',
             '<rect class="background" x="1" y="1" width="998" height="398" rx="16" stroke="#8796ad" stroke-opacity=".22"/>',
             f'<text class="title" x="{left}" y="38">Star History · {len(stars)} Stars</text>',
             f'<text class="note" x="{left}" y="60">{html.escape(repository)}</text>']
    for value in range(0, ceiling + 1, step):
        parts.append(f'<path class="grid" d="M{left} {y(value):.2f}H{right}"/>')
        parts.append(f'<text class="tick" x="{left-12}" y="{y(value)+4:.2f}" text-anchor="end">{value}</text>')
    ticks = date_ticks(start, end)
    for index, (label, date) in enumerate(ticks):
        tick_x = x(date)
        anchor = "start" if index == 0 else "end" if index == len(ticks) - 1 else "middle"
        parts.append(f'<path class="grid" d="M{tick_x:.2f} {top}V{bottom}"/>')
        parts.append(f'<text class="tick" x="{tick_x:.2f}" y="{bottom+26}" text-anchor="{anchor}">{label}</text>')
    points = [(start, 0)]
    for index, date in enumerate(stars):
        points.extend(((date, index), (date, index + 1)))
    points.append((end, len(stars)))
    path = "M" + " L".join(f"{x(date):.2f} {y(count):.2f}" for date, count in points)
    parts.append(f'<path d="{path}" fill="none" stroke="#447afa" stroke-width="3" stroke-linecap="round" stroke-linejoin="round"/>')
    if not stars:
        parts.append('<text class="note" x="516" y="184" text-anchor="middle">No stars yet · 暂无 Star 记录</text>')
    parts.extend((f'<text class="note" x="{left}" y="365">UTC · Updated {generated:%Y-%m-%d %H:%M} · Source: {html.escape(source)}</text>', '</svg>'))
    return "\n".join(parts) + "\n"


def fetch(repository):
    if len(repository.split("/")) != 2 or any(part in ("", ".", "..") for part in repository.split("/")):
        raise ValueError("Expected owner/repository")
    headers = {"Accept": "application/vnd.github.star+json", "User-Agent": "MacPulse-Star-History"}
    token = os.environ.get("GH_TOKEN") or os.environ.get("GITHUB_TOKEN")
    if token:
        headers["Authorization"] = "Bearer " + token
    def request(suffix):
        req = urllib.request.Request("https://api.github.com/repos/" + repository + suffix, headers=headers)
        with urllib.request.urlopen(req, timeout=30) as response:
            return json.load(response), response.headers
    metadata, response_headers = request("")
    generated = parsedate_to_datetime(response_headers["Date"]).astimezone(timezone.utc)
    if metadata["stargazers_count"] == 0:
        return parse_date(metadata["created_at"]), [], generated
    stars = []
    page = 1
    while True:
        entries, _ = request("/stargazers?per_page=100&page=%d" % page)
        stars.extend(parse_date(item["starred_at"]) for item in entries)
        if len(entries) < 100:
            break
        page += 1
    return parse_date(metadata["created_at"]), stars, generated


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--repository", default=REPOSITORY)
    parser.add_argument("--output", type=Path, default=Path(__file__).resolve().parents[1] / "assets/star-history.svg")
    args = parser.parse_args()
    created, stars, generated = fetch(args.repository)
    svg = render(args.repository, created, stars, generated)
    args.output.parent.mkdir(parents=True, exist_ok=True)
    args.output.write_text(svg, encoding="utf-8")
    print("Rendered %d actual Star timestamps through %s" % (len(stars), generated.isoformat()))


if __name__ == "__main__":
    main()
