import datetime as dt
import json
import shutil
import subprocess
from pathlib import Path

import pytest

from casting_call import audioonly, card, shots

FIX = Path(__file__).parent / "fixtures" / "p4next"
TAKE = "261114_220657"
START = dt.datetime(2026, 11, 14, 22, 8, 21)   # the fixture's bext start


def _call(tmp_path, name="2026-11-14-test"):
    d = tmp_path / name
    shutil.copytree(FIX / "card", d)
    return d


# ── finding audio-only calls ─────────────────────────────────────────────────

def test_a_take_folder_with_no_recording_is_an_audio_only_call(tmp_path):
    d = _call(tmp_path)
    found = audioonly.call_dirs(tmp_path)
    assert [(x.name, t.take, p) for x, t, p in found] == [(d.name, TAKE, None)]


def test_a_call_folder_given_directly_is_found(tmp_path):
    d = _call(tmp_path)
    assert [x for x, _t, _p in audioonly.call_dirs(d)] == [d]


def test_a_take_an_obs_recording_owns_is_not_a_call(tmp_path):
    shutil.copytree(FIX / "card", tmp_path / "2026-11-14-test.card")
    (tmp_path / "2026-11-14-test.mkv").write_bytes(b"")
    _call(tmp_path, "2026-11-14-test")      # also a same-named folder beside the .mkv
    assert audioonly.call_dirs(tmp_path) == []


def test_a_take_still_copying_is_reported_not_run(tmp_path):
    d = _call(tmp_path)
    usb = d / f"{TAKE}_USB.wav"
    usb.write_bytes(usb.read_bytes()[:5000])               # cut off mid-copy
    [(_d, _t, problem)] = audioonly.call_dirs(tmp_path)
    assert problem == f"missing or not fully copied: {TAKE}_USB.wav"
    usb.unlink()
    [(_d, _t, problem)] = audioonly.call_dirs(tmp_path)
    assert problem == f"missing or not fully copied: {TAKE}_USB.wav"


def test_folders_without_a_take_are_ignored(tmp_path):
    (tmp_path / "2026-11-14-other").mkdir()
    (tmp_path / "2026-11-14-other" / "notes.txt").write_text("x")
    assert audioonly.call_dirs(tmp_path) == []


# ── packing the take ─────────────────────────────────────────────────────────

def test_mux_order_matches_obs_tracks(tmp_path):
    d = _call(tmp_path)
    take = card.read_take_dir(d)
    _cmd, order = audioonly.mux_cmd(take, tmp_path / "x.mka", tmp_path)
    assert order == ["mix", "mic", "usb", "pads"]
    (d / f"{TAKE}.wav").unlink()
    _cmd, order = audioonly.mux_cmd(card.read_take_dir(d), tmp_path / "x.mka", tmp_path)
    assert order == ["mic", "usb", "pads"]
    (d / f"{TAKE}_SOUND_PAD.wav").unlink()
    _cmd, order = audioonly.mux_cmd(card.read_take_dir(d), tmp_path / "x.mka", tmp_path)
    assert order == ["mic", "usb"]


@pytest.mark.skipif(shutil.which("ffmpeg") is None, reason="needs ffmpeg")
def test_mux_writes_one_file_with_a_track_per_role(tmp_path):
    d = _call(tmp_path)
    out = tmp_path / "take.mka"
    assert audioonly.mux(d, out) == ["mix", "mic", "usb", "pads"]
    n = subprocess.run(["ffprobe", "-v", "error", "-select_streams", "a",
                        "-show_entries", "stream=index", "-of", "csv=p=0", str(out)],
                       capture_output=True, text=True).stdout.split()
    assert len(n) == 4


def test_cues_are_on_the_takes_own_clock(tmp_path):
    assert audioonly.cue_seconds(_call(tmp_path)) == pytest.approx([52.442625])


# ── screenshot times ─────────────────────────────────────────────────────────

@pytest.mark.parametrize("name,want", [
    ("Screenshot 2026-11-20 at 10.41.07 AM.png", dt.datetime(2026, 11, 20, 10, 41, 7)),
    ("Screenshot 2026-11-20 at 1.05.09 PM.png", dt.datetime(2026, 11, 20, 13, 5, 9)),
    ("Screen Shot 2026-11-20 at 12.00.01 AM.png", dt.datetime(2026, 11, 20, 0, 0, 1)),
    ("CleanShot 2026-11-20 at 14.02.33@2x.png", dt.datetime(2026, 11, 20, 14, 2, 33)),
    ("2026-11-20 10-41-07.png", dt.datetime(2026, 11, 20, 10, 41, 7)),
    ("IMG_20261120_104107.jpg", dt.datetime(2026, 11, 20, 10, 41, 7)),
    ("slide.png", None),
])
def test_time_from_name(name, want):
    assert shots.time_from_name(name) == want


def test_place_drops_shots_outside_the_call_and_applies_the_offset():
    a, b, c = Path("a.png"), Path("b.png"), Path("c.png")
    placed, outside = shots.place(
        [(a, START + dt.timedelta(seconds=100), "name"),
         (b, START + dt.timedelta(hours=3), "name"),
         (c, START + dt.timedelta(seconds=30), "name")],
        START, 600, offset=20)
    assert [(t, p) for t, p, _s in placed] == [(10, c), (80, a)]
    assert [p for p, _t, _s in outside] == [b]


def test_pair_gives_each_press_its_nearest_shot_once():
    placed = [(95.0, Path("near.png"), "name"), (100.0, Path("on.png"), "name"),
              (400.0, Path("alone.png"), "name")]
    frames, rest = shots.pair([100, 130], placed)
    assert frames == {100: "on.png", 130: "near.png"}
    assert rest == [(400.0, Path("alone.png"))]


def test_rewrite_transcript_replaces_old_screen_lines():
    text = ("[0:00:01] [You] hi\n[0:00:05] [MARKER] screen\n"
            "[0:00:10] [Caller] hello\n[0:00:20] [MARKER] marker\n")
    out = shots.rewrite_transcript(text, [12.4, 30])
    assert out.splitlines() == [
        "[0:00:01] [You] hi", "[0:00:10] [Caller] hello", "[0:00:12] [MARKER] screen",
        "[0:00:20] [MARKER] marker", "[0:00:30] [MARKER] screen"]


def test_run_writes_the_manifest_and_screen_lines(tmp_path):
    d = _call(tmp_path)
    (d / "Screenshot 2026-11-14 at 10.08.24 PM.png").write_bytes(b"png")   # 3 s in
    (d / "Screenshot 2026-11-14 at 10.08.26 PM.png").write_bytes(b"png")   # 5 s in
    (d / "Screenshot 2026-11-15 at 9.00.00 AM.png").write_bytes(b"png")    # next day
    txt = d / "t.txt"
    txt.write_text("[0:00:01] [You] hi\n[0:00:04] [MARKER] marker\n[0:00:06] [Caller] yo\n")
    msgs = []
    assert shots.run(d, txt, out=msgs.append) == 0
    rows = json.loads((d / "markers.json").read_text())["markers"]
    assert [(r["t"], r["type"], Path(r["frame"]).name) for r in rows] == [
        (4, "marker", "Screenshot 2026-11-14 at 10.08.24 PM.png"),
        (5, "screen", "Screenshot 2026-11-14 at 10.08.26 PM.png")]
    assert "[0:00:05] [MARKER] screen" in txt.read_text()
    assert any("left out" in m and "9.00.00 AM" in m for m in msgs)
    shots.run(d, txt, out=msgs.append)                      # rerun: no doubling
    assert txt.read_text().count("[MARKER] screen") == 1
