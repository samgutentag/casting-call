"""
shots — place screenshots dropped into a call folder on the call's timeline.

An audio-only call (casting_call.audioonly) has no video to grab frames from,
so the screenshots Sam took during the call stand in. Each image's capture time
comes from, in order: a date and time in its file name (macOS "Screenshot
2026-11-20 at 10.41.07 AM", CleanShot, "2026-11-20 10-41-07"...), its EXIF
DateTimeOriginal, then the file's modification time. Call time is that minus
the take's start (the WAV's bext chunk).

The take's start is on the P4next clock, which is set by hand; screenshots are
on the Mac clock. CARD_CLOCK_OFFSET (seconds the P4next clock runs behind the
Mac, so Mac time = card time + offset) closes the gap. 0 by default.

Each pad press gets the nearest screenshot within PAIR_WINDOW as its frame.
Every other screenshot becomes its own `[MARKER] screen` line: taking one is as
deliberate as pressing the pad. Shots outside the call are listed and left out.

Writes <call_dir>/markers.json (the same manifest ripa writes from video, so the
digest and the report need nothing new) and adds the screen lines to the
transcript. Safe to rerun after adding screenshots later: earlier screen lines
are replaced, never doubled.

Usage:
    python3 -m casting_call.shots <call_dir> <transcript.txt> [--offset S]
"""

from __future__ import annotations

import argparse
import datetime as dt
import json
import os
import re
import sys
from pathlib import Path

from casting_call import card
from casting_call.frames import format_ts
from casting_call.transcript import MARK_LABEL, parse_transcript

SCREEN_TYPE = "screen"
PAD_TYPE = "marker"
IMAGE_EXTS = {".png", ".jpg", ".jpeg", ".heic", ".webp", ".tif", ".tiff"}

# How far a screenshot can sit from a pad press and still be that press's
# picture. Sam presses the pad, then reaches for the screenshot keys.
PAIR_WINDOW = 60.0

# Slack around the call's ends for shots still counted as part of it.
EDGE_SLACK = 60.0

_DATE = r"(?P<y>\d{4})-(?P<mo>\d{2})-(?P<d>\d{2})"
_NAME_PATTERNS = [
    # macOS: "Screenshot 2026-11-20 at 10.41.07 AM", older "Screen Shot ...",
    # CleanShot "CleanShot 2026-11-20 at 10.41.07@2x".
    re.compile(_DATE + r" at (?P<h>\d{1,2})[.:](?P<mi>\d{2})[.:](?P<s>\d{2})"
               r"(?:\s*(?P<ampm>[AaPp][Mm]))?"),
    # "2026-11-20 10-41-07", "2026-11-20_10.41.07", "2026-11-20T10:41:07"
    re.compile(_DATE + r"[ _T](?P<h>\d{2})[-.:](?P<mi>\d{2})[-.:](?P<s>\d{2})"),
    # "IMG_20261120_104107", "20261120-104107"
    re.compile(r"(?P<y>\d{4})(?P<mo>\d{2})(?P<d>\d{2})[_-](?P<h>\d{2})(?P<mi>\d{2})(?P<s>\d{2})"),
]


def time_from_name(name):
    for pat in _NAME_PATTERNS:
        m = pat.search(name)
        if not m:
            continue
        h = int(m["h"])
        ampm = (m.groupdict().get("ampm") or "").lower()
        if ampm == "pm" and h != 12:
            h += 12
        elif ampm == "am" and h == 12:
            h = 0
        try:
            return dt.datetime(int(m["y"]), int(m["mo"]), int(m["d"]), h,
                               int(m["mi"]), int(m["s"]))
        except ValueError:
            continue
    return None


def time_from_exif(path):
    try:
        from PIL import Image
    except ImportError:
        return None
    try:
        with Image.open(path) as im:
            exif = im.getexif()
            raw = exif.get_ifd(0x8769).get(0x9003) or exif.get(0x0132)
    except Exception:
        return None
    if not raw:
        return None
    try:
        return dt.datetime.strptime(str(raw).strip("\0 "), "%Y:%m:%d %H:%M:%S")
    except ValueError:
        return None


def capture_time(path):
    """(datetime, source) for when a screenshot was taken."""
    t = time_from_name(path.name)
    if t:
        return t, "name"
    t = time_from_exif(path)
    if t:
        return t, "exif"
    try:
        return dt.datetime.fromtimestamp(path.stat().st_mtime), "file time"
    except OSError:
        return None, None


def find_images(call_dir):
    call_dir = Path(call_dir)
    return sorted(p for p in call_dir.iterdir()
                  if p.is_file() and not p.name.startswith(".")
                  and p.suffix.lower() in IMAGE_EXTS)


def place(shots, start, duration, offset=0.0):
    """Split (path, datetime, source) into placed [(t, path, source)] and
    outside [(path, delta seconds, source)], t seconds into the call."""
    placed, outside = [], []
    for path, when, src in shots:
        if when is None:
            outside.append((path, None, src))
            continue
        t = (when - start).total_seconds() - offset
        if -EDGE_SLACK <= t <= duration + EDGE_SLACK:
            placed.append((min(max(t, 0.0), duration), path, src))
        else:
            outside.append((path, t, src))
    placed.sort(key=lambda x: x[0])
    return placed, outside


def pair(presses, placed, window=PAIR_WINDOW):
    """({press t: shot path}, [(t, path) left over]).

    Closest pairs first, each press and each shot used once.
    """
    cands = sorted((abs(st - pt), pt, i) for pt in presses
                   for i, (st, _p, _s) in enumerate(placed) if abs(st - pt) <= window)
    frames, used = {}, set()
    for _d, pt, i in cands:
        if pt in frames or i in used:
            continue
        frames[pt] = str(placed[i][1])
        used.add(i)
    rest = [(placed[i][0], placed[i][1]) for i in range(len(placed)) if i not in used]
    return frames, rest


def rewrite_transcript(text, screen_times):
    """The transcript with every `[MARKER] screen` line replaced by these."""
    lines = [ln for ln in text.splitlines()
             if not re.match(rf"^\[\d+:\d+:\d+\] \[{MARK_LABEL}\] {SCREEN_TYPE}\s*$", ln)]
    new = [(int(t), f"[{format_ts(t)}] [{MARK_LABEL}] {SCREEN_TYPE}") for t in screen_times]
    new.sort()
    out, j = [], 0
    for ln in lines:
        e = parse_transcript(ln)
        if e:
            while j < len(new) and new[j][0] < e[0]["t"]:
                out.append(new[j][1])
                j += 1
        out.append(ln)
    out += [n for _t, n in new[j:]]
    return "\n".join(out) + "\n"


def run(call_dir, transcript, offset=0.0, out=print):
    call_dir, transcript = Path(call_dir), Path(transcript)
    take = card.read_take_dir(call_dir)
    start = card.take_start(take) if take else None
    if start is None:
        out("no card take start time; screenshots not placed")
        return 1
    first = take.first("mic") or take.first()
    try:
        duration = card.read_wav_info(first).duration
    except (OSError, ValueError):
        duration = 0.0
    images = find_images(call_dir)
    text = transcript.read_text(encoding="utf-8")
    entries = parse_transcript(text)
    presses = sorted({e["t"] for e in entries
                      if e["label"] == MARK_LABEL and e["text"].strip().lower() == PAD_TYPE})
    if not duration:
        duration = max((e["t"] for e in entries), default=0)

    shots = [(p, *capture_time(p)) for p in images]
    placed, outside = place(shots, start, duration, offset)
    frames, rest = pair(presses, placed)

    transcript.write_text(rewrite_transcript(text, [t for t, _p in rest]), encoding="utf-8")
    rows = [{"t": t, "at": float(t), "tstr": format_ts(t), "type": PAD_TYPE,
             "frame": frames.get(t)} for t in presses]
    rows += [{"t": int(t), "at": round(t, 3), "tstr": format_ts(t), "type": SCREEN_TYPE,
              "frame": str(p)} for t, p in rest]
    rows.sort(key=lambda r: (r["t"], r["type"] != PAD_TYPE))
    (call_dir / "markers.json").write_text(json.dumps(
        {"video": None, "source": "screenshots", "markers": rows}, indent=2) + "\n",
        encoding="utf-8")

    srcs = {}
    for _t, _p, s in placed:
        srcs[s] = srcs.get(s, 0) + 1
    how = ", ".join(f"{n} by {s}" for s, n in srcs.items())
    out(f"{len(images)} screenshot(s): {len(frames)} on pad presses, "
        f"{len(rest)} as their own moments" + (f" (timed {how})" if how else ""))
    for p, t, src in outside:
        where = "no time" if t is None else (
            f"{abs(t) / 60:.0f} min {'before' if t < 0 else 'after'} the call")
        out(f"left out, {where} ({src}): {p.name}")
    return 0


def main(argv=None):
    ap = argparse.ArgumentParser(prog="casting_call.shots")
    ap.add_argument("call_dir")
    ap.add_argument("transcript")
    ap.add_argument("--offset", type=float,
                    default=float(os.environ.get("CARD_CLOCK_OFFSET") or 0),
                    help="seconds the P4next clock runs behind the Mac")
    args = ap.parse_args(argv)
    return run(args.call_dir, args.transcript, args.offset)


if __name__ == "__main__":
    raise SystemExit(main())
