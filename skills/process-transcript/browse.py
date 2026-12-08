"""
browse.py: the browse pages over a whole call_logs tree.

    python3 browse.py --root ~/Desktop/call_logs

Builds index.html (one card per week, newest first, led by what is open on Sam
in the last few weeks), a <week>/<week>-week.html per week, and a
<day>/<day>-day.html for any day that has none. Everything is read from what
is already on disk: each call's notes page and, where one exists, its
-summary.json. Nothing here reads a transcript.

Pages this script wrote carry a generator meta tag, and only those are ever
rewritten. A day page from render.py day (with its full roll-up) or a week page
written by hand is linked as-is and left alone. The first rebuild over a
hand-written index.html keeps a copy beside it as index.pre-browse.html.
"""

from __future__ import annotations

import argparse
import datetime as dt
import html
import json
import os
import re
from pathlib import Path
from urllib.parse import quote

from render import find_transcripts, page_path, shell, DAY_RE

GENERATOR = '<meta name="generator" content="casting-call site">'
WEEK_RE = re.compile(r"^\d{4}-w\d{2}$")
RECENT_WEEKS = 3


def e(s):
    return html.escape(str(s or ""), quote=True)


def ours(path):
    return path.exists() and GENERATOR in path.read_text(errors="ignore")


def write(path, page):
    """Write a generated page unless a hand-built or render.py page is there."""
    if path.exists() and not ours(path) and path.name != "index.html":
        return False
    path.write_text(page, encoding="utf-8")
    return True


def summary_for(page):
    name = page.name.removesuffix(".html").removesuffix("-call")
    p = page.with_name(f"{name}-summary.json")
    try:
        return json.loads(p.read_text())
    except (OSError, ValueError):
        return None


def page_title(page):
    text = page.read_text(errors="ignore")[:20000]
    m = re.search(r"<h1[^>]*>(.*?)</h1>", text, re.S) or re.search(r"<title>(.*?)</title>", text, re.S)
    return html.unescape(re.sub(r"<[^>]+>", "", m.group(1))).strip() if m else page.stem


def calls_in(day_dir):
    """Every notes page for a day: from its transcripts, plus any stray -call.html."""
    pages = set()
    for txt in find_transcripts(day_dir):
        p = page_path(txt)
        if p.exists():
            pages.add(p)
    pages.update(day_dir.rglob("*-call.html"))
    calls = []
    for p in sorted(pages):
        s = summary_for(p) or {}
        calls.append({"page": p, "title": s.get("title") or page_title(p),
                      "summary": s.get("summary", ""), "s": s})
    return calls


def counts(calls):
    c = {"yours": 0, "theirs": 0, "questions": 0}
    for call in calls:
        s = call["s"]
        c["yours"] += len(s.get("asks_of_you", []))
        c["theirs"] += len(s.get("owed_to_you", []))
        c["questions"] += len(s.get("questions", []))
    return c


def tally(c):
    chips = "".join(f'<li class="{cl}">{c[k]} {lbl}</li>'
                    for k, cl, lbl in [("yours", "mine", "on you"),
                                       ("theirs", "theirs", "owed to you"),
                                       ("questions", "ask", "questions")] if c[k])
    return f'    <ul class="tally">{chips}</ul>\n' if chips else ""


def card(href, name, when, blurb, c):
    return (f'  <a class="card" href="{e(href)}">\n'
            f'    <div class="top"><span class="name">{e(name)}</span>'
            f'<span class="when">{e(when)}</span></div>\n'
            + (f'    <p class="blurb">{e(blurb)}</p>\n' if blurb else "")
            + tally(c) + "  </a>")


def asks_list(calls, from_dir, with_date=False):
    rows = []
    for call in calls:
        href = quote(os.path.relpath(call["page"], from_dir))
        for a in call["s"].get("asks_of_you", []):
            where = f'{call.get("date", "")} · {call["title"]}' if with_date else call["title"]
            rows.append(f'      <li class="mine"><a class="ts" href="{e(href)}">{e(a.get("tstr", ""))}</a> '
                        f'{e(a.get("line") or a.get("text"))} <span class="from">{e(where)}</span></li>')
    return rows


def page(title, back, h1, sub, body):
    head, _ = shell("index-template.html", title)
    head = head.replace("</head>", f"{GENERATOR}\n</head>", 1)
    nav = f'  <p class="date"><a href="{e(back[0])}">&larr; {e(back[1])}</a></p>\n' if back else ""
    return (head + "<body>\n<main>\n" + nav + f"  <h1>{e(h1)}</h1>\n"
            + (f'  <p class="date">{e(sub)}</p>\n' if sub else "")
            + body + "\n</main>\n</body>\n</html>\n")


def label(day):
    try:
        d = dt.date.fromisoformat(day)
        return d.strftime("%A, %B ") + str(d.day)
    except ValueError:
        return day


def build(root):
    root = Path(root)
    weeks = sorted((p for p in root.iterdir() if p.is_dir() and WEEK_RE.match(p.name)), reverse=True)
    week_cards, recent, written = [], [], []
    for wi, week in enumerate(weeks):
        days = sorted((p for p in week.iterdir() if p.is_dir() and DAY_RE.match(p.name)), reverse=True)
        day_cards, week_calls, called = [], [], []
        for day in days:
            calls = calls_in(day)
            if not calls:
                continue
            called.append(day)
            for c in calls:
                c["date"] = label(day.name)
            week_calls += calls
            day_page = day / f"{day.name}-day.html"
            if not day_page.exists() or ours(day_page):
                body = ""
                rows = asks_list(calls, day)
                if rows:
                    body += ('  <section class="rollup">\n    <h2>On you</h2>\n    <ul>\n'
                             + "\n".join(rows) + "\n    </ul>\n  </section>\n")
                body += "  <h2>Calls</h2>\n" + "\n".join(
                    card(quote(os.path.relpath(c["page"], day)), c["title"], "", c["summary"], counts([c]))
                    for c in calls)
                if write(day_page, page(label(day.name), (f"../{week.name}-week.html", week.name),
                                        label(day.name), "", body)):
                    written.append(day_page)
            n = len(calls)
            day_cards.append(card(f"{day.name}/{day_page.name}", label(day.name),
                                  f'{n} call{"s" if n != 1 else ""}',
                                  " · ".join(c["title"] for c in calls), counts(calls)))
        if not day_cards:
            continue
        if wi < RECENT_WEEKS:
            recent.append((week, week_calls))
        week_page = week / f"{week.name}-week.html"
        first, last = label(called[-1].name), label(called[0].name)
        span = first if first == last else f"{first} to {last}"
        if write(week_page, page(f"Week {week.name}", ("../index.html", "All weeks"),
                                 f"Week of {first}", span,
                                 "\n".join(day_cards))):
            written.append(week_page)
        n = len(week_calls)
        week_cards.append(card(f"{week.name}/{week_page.name}", week.name, f'{n} call{"s" if n != 1 else ""}',
                               span, counts(week_calls)))

    index = root / "index.html"
    if index.exists() and not ours(index):
        backup = root / "index.pre-browse.html"
        if not backup.exists():
            backup.write_text(index.read_text(errors="ignore"), encoding="utf-8")
    rows = [r for week, calls in recent for r in asks_list(calls, root, with_date=True)]
    body = ""
    if rows:
        body += (f'  <section class="rollup">\n    <h2>On you, last {RECENT_WEEKS} weeks</h2>\n    <ul>\n'
                 + "\n".join(rows) + "\n    </ul>\n  </section>\n")
    body += "  <h2>Weeks</h2>\n" + "\n".join(week_cards)
    index.write_text(page("Call Reports", None, "Call Reports",
                          f"{len(week_cards)} weeks, newest first", body), encoding="utf-8")
    written.append(index)
    return written


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[1])
    ap.add_argument("--root", default=str(Path.home() / "Desktop/call_logs"))
    a = ap.parse_args(argv)
    for p in build(a.root):
        print(f"wrote {p}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
