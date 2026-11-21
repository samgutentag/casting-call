"""
audioonly — treat a P4next card take as the whole recording when OBS has none.

When OBS crashes or will not open, the P4next card still has the call: MIC1 is
Sam's mic, USB is the far side, SOUND_PAD is the marker pad. Copy the take's
files into a call folder in the day folder, drop the call's screenshots in next
to them, and ripa transcribes it like an OBS recording with no video:

    <day>/2026-11-20-corey-sync/          or left as 261120_103044/
        261120_103044_MIC1.wav
        261120_103044_USB.wav
        261120_103044_SOUND_PAD.wav
        261120_103044.wav                 stereo mix, optional
        Screenshot 2026-11-20 at 10.41.07 AM.png ...

The outputs (<name>.txt, <name>.mp3, parts/, markers.json) land in that same
folder, which is where they land for an OBS recording too.

A take folder is NOT a call of its own when an OBS recording in the day folder
is already paired with it (<name>.card/ for <name>.mkv, or an unrenamed take
within 10 minutes of a recording): there it is that recording's backup.

`mux` packs the take into one audio-only Matroska file in the OBS track order
(mix, mic, far side, pads; or mic, far side, pads with no mix), so ripa's
extract step reads it with no special case. PCM is copied, not re-encoded.

Usage:
    python3 -m casting_call.audioonly find <dir>
    python3 -m casting_call.audioonly mux <call_dir> <out.mka>
    python3 -m casting_call.audioonly cues <call_dir>
"""

from __future__ import annotations

import argparse
import os
import struct
import subprocess
import sys
from pathlib import Path

from casting_call import card

# Roles a take needs before it can stand in for a recording: without the mic
# and the far side there is no conversation to transcribe.
REQUIRED = ("mic", "usb")


def _usable(path):
    """True when the WAV is all there: its data chunk fits inside the file.

    Finder writes a copy front to back, so a file still copying from the card
    has a header that promises more audio than the file holds yet.
    """
    try:
        size = path.stat().st_size
        with open(path, "rb") as f:
            head = f.read(12)
            if len(head) < 12 or head[:4] != b"RIFF" or head[8:12] != b"WAVE":
                return False
            while True:
                hdr = f.read(8)
                if len(hdr) < 8:
                    return False
                cid, n = struct.unpack("<4sI", hdr)
                if cid == b"data":
                    return n > 0 and f.tell() + n <= size
                f.seek(n + (n & 1), os.SEEK_CUR)
    except OSError:
        return False


def take_roles(take):
    """{role: [Path]} for the roles whose files are all non-empty.

    A file still being copied, or one a copy left short, does not count.
    """
    return {role: paths for role, paths in take.roles.items()
            if paths and all(_usable(p) for p in paths)}


def paired_take_dirs(day):
    """Take folders an OBS recording in `day` already claims as its backup."""
    day = Path(day)
    out = set()
    for video in sorted(list(day.glob("*.mkv")) + list(day.glob("*.mp4"))):
        name_dir = day / video.stem
        take, _note = card.lookup_card_take(name_dir, video)
        if take and take.folder:
            out.add(Path(take.folder).resolve())
    return out


def missing_roles(take):
    roles = take_roles(take)
    return [r for r in REQUIRED if r not in roles]


def call_dirs(root):
    """[(call_dir, take, problem or None)] for every audio-only call under root.

    root may be a day folder (its subfolders are checked) or one call folder.
    A folder counts when it holds a card take and no OBS recording owns it.
    `problem` is set when the take is there but cannot be transcribed yet
    (a required file missing or empty), so the caller can say why it skipped.
    """
    root = Path(root)
    cands = [root] + sorted(d for d in root.iterdir()
                            if d.is_dir() and not d.name.startswith("."))
    out = []
    claimed = None
    for d in cands:
        if d.name.endswith(".card"):
            continue
        take = card.read_take_dir(d)
        if not take:
            continue
        if claimed is None:
            claimed = paired_take_dirs(d.parent)
        if d.resolve() in claimed or (d.parent / f"{d.name}.mkv").exists():
            continue
        gone = missing_roles(take)
        problem = None
        if gone:
            names = {"mic": "_MIC1.wav", "usb": "_USB.wav"}
            problem = ("missing or not fully copied: " + ", ".join(take.take + names[r] for r in gone))
        out.append((d, take, problem))
    return out


def mux_cmd(take, out_path, workdir):
    """ffmpeg command packing the take into one multi-track audio file.

    Track order matches OBS: with the stereo mix and the pads, four tracks
    (mix, mic, far side, pads); without the mix, three (mic, far side, pads);
    without the pads, two (mic, far side). ripa picks the layout by count.
    """
    roles = take_roles(take)
    order = ["mic", "usb"]
    if "pads" in roles:
        order.append("pads")
        if "mix" in roles:
            order.insert(0, "mix")
    cmd = ["ffmpeg", "-v", "error", "-y"]
    for i, role in enumerate(order):
        cmd += card.input_args(roles[role], Path(workdir) / f"{take.take}-{role}.concat.txt")
    for i in range(len(order)):
        cmd += ["-map", f"{i}:a:0"]
    cmd += ["-c:a", "copy", str(out_path)]
    return cmd, order


def mux(call_dir, out_path):
    take = card.read_take_dir(call_dir)
    if not take:
        raise RuntimeError(f"no card take in {call_dir}")
    gone = missing_roles(take)
    if gone:
        raise RuntimeError(f"take {take.take} is missing {', '.join(gone)}")
    out_path = Path(out_path)
    cmd, order = mux_cmd(take, out_path, out_path.parent)
    proc = subprocess.run(cmd, capture_output=True)
    for p in out_path.parent.glob(f"{take.take}-*.concat.txt"):
        p.unlink(missing_ok=True)
    if proc.returncode != 0:
        raise RuntimeError(proc.stderr.decode(errors="replace").strip() or "ffmpeg failed")
    return order


def cue_seconds(call_dir):
    """PLAY-key marks on the take, in seconds from its start."""
    take = card.read_take_dir(call_dir)
    if not take:
        return []
    for role in card.ROLES:
        for path in take.roles.get(role, []):
            try:
                info = card.read_wav_info(path)
            except (OSError, ValueError):
                continue
            if info.cues:
                return info.cue_seconds
    return []


def main(argv=None):
    ap = argparse.ArgumentParser(prog="casting_call.audioonly")
    sub = ap.add_subparsers(dest="cmd", required=True)
    f = sub.add_parser("find")
    f.add_argument("dir")
    m = sub.add_parser("mux")
    m.add_argument("call_dir")
    m.add_argument("out")
    c = sub.add_parser("cues")
    c.add_argument("call_dir")
    args = ap.parse_args(argv)

    if args.cmd == "find":
        for d, take, problem in call_dirs(args.dir):
            print(f"{d}\t{take.take}\t{problem or ''}")
        return 0
    if args.cmd == "mux":
        try:
            order = mux(args.call_dir, args.out)
        except (RuntimeError, OSError) as e:
            print(f"error: {e}", file=sys.stderr)
            return 1
        print(" + ".join(order))
        return 0
    print(",".join(f"{t:.3f}" for t in cue_seconds(args.call_dir)))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
