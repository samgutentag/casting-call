import json
import re
import subprocess
import sys
from pathlib import Path
from urllib.parse import unquote

SKILL = Path(__file__).resolve().parents[2] / "skills" / "process-transcript"
BIN = Path(__file__).resolve().parents[2] / "bin"
sys.path.insert(0, str(SKILL))
import importlib.util  # noqa: E402

_spec = importlib.util.spec_from_file_location("pt_site", SKILL / "browse.py")
pt_site = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(pt_site)


def _call(root, week, day, call, title, asks=1):
    d = root / week / day / call / call
    d.mkdir(parents=True)
    (d / f"{call}.txt").write_text("[0:00:01] [You] hi\n")
    (root / week / day / f"{call}.html").write_text(f"<h1>{title}</h1>")
    (root / week / day / f"{call}-summary.json").write_text(json.dumps({
        "title": title, "summary": "s",
        "asks_of_you": [{"tstr": "0:01:00", "line": f"ask {i}"} for i in range(asks)]}))


def _links_ok(page):
    for h in re.findall(r'href="([^"#]+)', page.read_text()):
        assert (page.parent / unquote(h)).exists(), (page, h)


def test_site_builds_week_day_and_index_with_working_links(tmp_path):
    _call(tmp_path, "2026-w49", "2026-12-04", "event-triage", "Event Triage", asks=2)
    _call(tmp_path, "2026-w48", "2026-11-24", "corey-sync", "Corey 1:1")
    pt_site.build(tmp_path)
    index = tmp_path / "index.html"
    week = tmp_path / "2026-w49" / "2026-w49-week.html"
    day = tmp_path / "2026-w49" / "2026-12-04" / "2026-12-04-day.html"
    for p in (index, week, day):
        assert p.exists()
        _links_ok(p)
    text = index.read_text()
    assert text.index("2026-w49") < text.index("2026-w48")   # newest first
    assert text.count('<li class="mine"><a class="ts"') == 3   # asks from recent weeks


def test_site_never_overwrites_a_page_it_did_not_write(tmp_path):
    _call(tmp_path, "2026-w49", "2026-12-04", "event-triage", "Event Triage")
    day = tmp_path / "2026-w49" / "2026-12-04" / "2026-12-04-day.html"
    day.write_text("hand built")
    (tmp_path / "index.html").write_text("old index")
    pt_site.build(tmp_path)
    assert day.read_text() == "hand built"
    assert (tmp_path / "index.pre-browse.html").read_text() == "old index"


def _rec_name(path):
    out = subprocess.run(["bash", "-c", f'source "{BIN}/layout.sh"; rec_name "$1"', "_", str(path)],
                         capture_output=True, text=True, check=True)
    return out.stdout


def test_ripa_names_outputs_after_the_call_folder(tmp_path):
    call = tmp_path / "2026-12-04" / "event-triage"
    call.mkdir(parents=True)
    mkv = call / "2026-12-04 11-03-03.mkv"
    mkv.write_bytes(b"")
    assert _rec_name(mkv) == "event-triage"
    # ripo's staging symlink resolves to the real folder
    stage = tmp_path / "stage"
    stage.mkdir()
    (stage / mkv.name).symlink_to(mkv)
    assert _rec_name(stage / mkv.name) == "event-triage"


def test_ripa_keeps_the_obs_stem_outside_a_call_folder(tmp_path):
    loose = tmp_path / "2026-12-04" / "2026-12-04 11-03-03.mkv"
    loose.parent.mkdir()
    loose.write_bytes(b"")
    assert _rec_name(loose) == "2026-12-04 11-03-03"
    dated = tmp_path / "2026-10-20" / "2026-10-20-ojus" / "2026-10-20 10-00-00.mkv"
    dated.parent.mkdir(parents=True)
    dated.write_bytes(b"")
    assert _rec_name(dated) == "2026-10-20 10-00-00"
    two = tmp_path / "2026-12-05" / "standup"
    two.mkdir(parents=True)
    for n in ("a.mkv", "b.mkv"):
        (two / n).write_bytes(b"")
    assert _rec_name(two / "a.mkv") == "a"
