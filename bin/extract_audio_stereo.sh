#!/bin/bash

# Transcribe OBS multi-track recordings with speaker labels.
#
# The rig records the screen plus FOUR audio tracks into one .mkv:
#   Track 1 (stream 0:a:0) = master mix (everything below, summed by OBS)
#   Track 2 (stream 0:a:1) = your mic (P4next channel 1)
#   Track 3 (stream 0:a:2) = system audio: everything that is not your mic or the
#                            markers (Chrome/Meet, Slack, Zoom, Roam, Safari...)
#   Track 4 (stream 0:a:3) = marker presses: the P4next sound pads (one clip that
#                            says "marker", 2026-11-14 on) or, on older files,
#                            the seven Stream Deck clips
#
# Recordings from before 2026-10-08 have three tracks (mic, far side, markers)
# and no master. The layout is picked per file from its audio track count, so
# old recordings still transcribe. MARKER_TRACK=<1-based track> overrides where
# the markers are read from, for a one-off recorded with the clips misrouted.
# MARKER_MODE=single|legacy forces which marker rig the track came from; the
# default (auto) decides from the first few presses. Every press also gets a
# full-resolution PNG at <name>/markers/marker-HHMMSS.png and a row in
# <name>/markers.json, taken here because ripo trashes the .mkv later.
#
# P4next card backup (2026-11-14 on): a card take pulled with pull_card.sh
# (ripcard) and moved next to the recording is read where it sits, either as
# <name>.card/ beside <name>.mkv, or as an unrenamed yymmdd_hhmmss/ folder
# paired by start time (within 10 minutes). Neither the mounted card nor the
# ripcard inbox is ever read. With a take there, the card is lined up with
# the video (<name>/align.json), OBS dropouts on Tracks 2 and 3 are filled from
# MIC1 and USB before transcription, a dead Track 4 is rebuilt from SOUND_PAD,
# PLAY-key marks become markers, and a health line per track lands in
# parts/health.txt. With no card take, none of this runs.
#
# Audio-only calls (2026-11-20 on): when OBS crashed or would not open, copy the
# call's card take (MIC1, USB, SOUND_PAD, optional stereo mix) into a call folder
# in the day folder, with any screenshots from the call. A folder holding a take
# that no .mkv in the day claims is transcribed as a recording with no video
# (casting_call.audioonly packs the take into one temporary multi-track file);
# its outputs land in that folder, and its screenshots are placed on the call's
# timeline as marker frames (casting_call.shots). Rerun just that step after
# adding screenshots later: python3 -m casting_call.shots <call_dir> <txt>.
# CARD_CLOCK_OFFSET=<s> corrects a P4next clock running behind the Mac.
#
# The .mkv is the canonical recording and is read directly (no remux needed for
# transcription). For a playable video, render one separately with
# convert_video.sh (ripv).
#
# NOTE: filename kept as extract_audio_stereo.sh so the `ripa` alias keeps working.
#       The pipeline is no longer stereo/pan-split. Rename to transcribe_multitrack.sh
#       and repoint the alias when convenient. (See docs/superpowers/specs 2026-07-24.)
#
# Flow per recording:
#   extract each track -> detect silence -> transcribe (skip a dead track) ->
#   weave by timestamp -> strip silence/junk hallucinations -> patch a far-side
#   dropout from Meet captions -> name the far side from Meet captions ->
#   markers -> relabel if a speakers.json exists.
#
# Usage: extract_audio_stereo.sh [directory] [whisper_model_path]
# <name> is the call folder in the call-folder layout, else the .mkv stem (bin/layout.sh).
# Output: <name>/<name>.txt (merged) + <name>/<name>.mp3 (combined) + <name>/parts/<track>.{mp3,txt}
#
# Dependencies: brew install whisper-cpp ffmpeg

INPUT_DIR="${1:-.}"
WHISPER_MODEL="${2:-$HOME/whisper-models/ggml-large-v3.bin}"
VAD_MODEL="${VAD_MODEL:-$HOME/whisper-models/ggml-silero-v5.1.2.bin}"

YOU_LABEL="You"
CALLER_LABEL="Caller"

# Silence detection. SILENCE_DBFS is the noise floor. Spans at/above
# SILENCE_CLEAN_MIN seconds are used to strip whisper hallucinations (it invents
# speech on dead audio). A single span at/above SILENCE_GAP_SECONDS is treated as
# a probable mid-call capture dropout and warned about.
SILENCE_DBFS=-50
SILENCE_CLEAN_MIN=15
SILENCE_GAP_SECONDS=300

# Caption backup. Any far-side silence at/above CAPTION_GAP_SECONDS is checked
# against Google Meet's on-screen captions, which only read the video over that
# window. If the captions show someone else talking, the system-audio capture
# dropped and their words are spliced in as [Caller] lines. CAPTION_BACKUP=0
# turns it off. Meet only: other apps' captions are not read.
CAPTION_GAP_SECONDS=60
CAPTION_BACKUP="${CAPTION_BACKUP:-1}"
# A far side that stops producing transcript lines for this long is checked too,
# even when its track is not silent: background music on a dead capture keeps
# the level up, so silence detection alone never fires (2026-10-20 Corey call).
CAPTION_TEXT_GAP_SECONDS=120

# Caption names. With a video, Meet's caption speaker names are read over the
# whole call (one frame every 2 s, about 3 minutes for a 30-minute call) and
# each [Caller] line whose caption words clearly belong to one person gets that
# name. No roster. Unsure lines stay [Caller]. CAPTION_NAMES=0 skips it.
CAPTION_NAMES="${CAPTION_NAMES:-1}"

MARKER_MODE="${MARKER_MODE:-auto}"

# Transcriber. Deepgram (nova-3, mip_opt_out=true on every request) when a
# DEEPGRAM_API_KEY is in the environment or .env; whisper otherwise, and for
# any track where the Deepgram request fails. TRANSCRIBER=whisper keeps the
# whole run on this Mac. The far side is diarized so caption naming can name
# each Deepgram speaker instead of each line.
TRANSCRIBER="${TRANSCRIBER:-deepgram}"

# RIPA_PYTHON picks the python3 for the helper modules (a venv with rich, say).
# Styling is optional: gum for step headers, spinners and the closing box, rich
# for live status and the summary table. Without them, or with RIPA_PLAIN=1,
# the output is plain text.
PY="${RIPA_PYTHON:-python3}"
USE_GUM=0
if [ "${RIPA_PLAIN:-0}" != "1" ] && [ -t 1 ] && command -v gum &>/dev/null; then USE_GUM=1; fi

WHISPER_BIN="whisper-cli"
WHISPER_METAL_RESOURCES="$(brew --prefix whisper-cpp)/share/whisper-cpp"
REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$REPO_DIR/bin/layout.sh"

# Check dependencies
if ! command -v "$WHISPER_BIN" &>/dev/null; then
    echo "Error: $WHISPER_BIN not found. Run: brew install whisper-cpp"; exit 1
fi
if ! command -v ffmpeg &>/dev/null; then
    echo "Error: ffmpeg not found. Run: brew install ffmpeg"; exit 1
fi
if ! command -v ffprobe &>/dev/null; then
    echo "Error: ffprobe not found (should come with ffmpeg)"; exit 1
fi
if [ ! -f "$WHISPER_MODEL" ]; then
    echo "Error: Whisper model not found at: $WHISPER_MODEL"
    echo "  mkdir -p ~/whisper-models && curl -o ~/whisper-models/ggml-large-v3.bin -L \\"
    echo "    'https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-large-v3.bin?download=true'"
    exit 1
fi

# Voice Activity Detection: with the silero VAD model present, whisper only
# transcribes detected speech, which stops it hallucinating looped lines on
# non-speech audio. Graceful: without the model, fall back to plain transcription
# (the silence trim + cleanup still run).
VAD_FLAG=()
if [ -f "$VAD_MODEL" ]; then
    VAD_FLAG=(--vad --vad-model "$VAD_MODEL")
else
    echo "note: VAD model not found at $VAD_MODEL; transcribing without VAD (more hallucination risk)."
    echo "      get it: curl -sL -o \"$VAD_MODEL\" https://huggingface.co/ggml-org/whisper-vad/resolve/main/ggml-silero-v5.1.2.bin"
fi

# Absolutize the input dir. The clean/markers/relabel steps below run inside a
# `cd "$REPO_DIR"` subshell, so a relative path (e.g. `ripa` with no arg from a
# call folder) would resolve against the repo and not be found. Resolve it once here.
if [ ! -d "$INPUT_DIR" ]; then
    echo "Error: directory not found: $INPUT_DIR"; exit 1
fi
INPUT_DIR="$(cd "$INPUT_DIR" && pwd)"

if [ "$TRANSCRIBER" = "deepgram" ]; then
    if ( cd "$REPO_DIR" && python3 -m casting_call.deepgram has-key ); then
        echo "Transcriber: Deepgram nova-3 (mip_opt_out=true), whisper as the fallback"
    else
        echo "⚠  No DEEPGRAM_API_KEY found; transcribing with whisper on this Mac."
        TRANSCRIBER="whisper"
    fi
elif [ "$TRANSCRIBER" != "whisper" ]; then
    echo "Error: TRANSCRIBER must be deepgram or whisper (got: $TRANSCRIBER)"; exit 1
else
    echo "Transcriber: whisper on this Mac (TRANSCRIBER=whisper)"
fi

shopt -s nullglob
recordings=("$INPUT_DIR"/*.mkv "$INPUT_DIR"/*.mp4)
shopt -u nullglob

# Audio-only calls: folders holding a P4next card take that no recording owns.
n_audio_only=0
if [ -d "$INPUT_DIR" ]; then
    abs_input=$(cd "$INPUT_DIR" && pwd)
    while IFS=$'\t' read -r ao_dir ao_take ao_problem; do
        [ -n "$ao_dir" ] || continue
        if [ -n "$ao_problem" ]; then
            echo "⚠  Card take $ao_take in $(basename "$ao_dir")/ skipped, $ao_problem"
            echo "   (still copying? rerun once the copy finishes)"
            continue
        fi
        recordings+=("$ao_dir"); n_audio_only=$((n_audio_only + 1))
    done < <(cd "$REPO_DIR" && python3 -m casting_call.audioonly find "$abs_input")
fi

# ── helpers ──────────────────────────────────────────────────────────────────
get_duration() {
    ffprobe -v error -show_entries format=duration -of csv=p=0 "$1" 2>/dev/null | cut -d. -f1
}

has_stream() {
    ffprobe -v error -select_streams "$2" -show_entries stream=index \
        -of csv=p=0 "$1" 2>/dev/null | grep -q .
}

audio_track_count() {
    ffprobe -v error -select_streams a -show_entries stream=index \
        -of csv=p=0 "$1" 2>/dev/null | grep -c .
}

# Peak level of a file in dB ("-91.0" is OBS's digital silence). Empty if unreadable.
peak_db() {
    ffmpeg -hide_banner -nostats -i "$1" -af volumedetect -f null /dev/null 2>&1 \
        | awk '/max_volume:/ { print $(NF-1) }'
}

# All silent spans >= min_dur, as "start:end,start:end" (empty if none).
# Args: file, floor_db, min_dur.
silent_spans() {
    ffmpeg -hide_banner -nostats -i "$1" -af "silencedetect=noise=$2dB:d=$3" \
        -f null /dev/null 2>&1 | awk '
            /silence_start:/    { s=$NF }
            /silence_duration:/ { d=$NF; printf "%s%s:%.3f", sep, s, s+d; sep="," }'
}

# Longest span "start dur" from a spans string (empty if none).
longest_span() {
    awk -v spans="$1" 'BEGIN{
        n=split(spans, a, ","); mdur=-1; mstart=0
        for(i=1;i<=n;i++){ if(a[i]=="")continue; split(a[i], p, ":");
            d=p[2]-p[1]; if(d>mdur){mdur=d; mstart=p[1]} }
        if(mdur>=0) printf "%s %s", mstart, mdur
    }'
}

# Spans at/above min_dur from a spans string, same "start:end,..." shape.
long_spans() {
    awk -v spans="$1" -v min="$2" 'BEGIN{
        n=split(spans, a, ","); sep=""
        for(i=1;i<=n;i++){ if(a[i]=="")continue; split(a[i], p, ":");
            if(p[2]-p[1]>=min){ printf "%s%s", sep, a[i]; sep="," } }
    }'
}

# A python3 with the OCR layer (numpy, pillow, pytesseract), or empty.
ocr_python() {
    local py
    for py in ${RIPA_PYTHON:+"$RIPA_PYTHON"} python3 /opt/homebrew/bin/python3 /usr/local/bin/python3; do
        if command -v "$py" &>/dev/null && "$py" -c 'import numpy, PIL, pytesseract' 2>/dev/null; then
            echo "$py"; return
        fi
    done
}

# Wall-clock seconds with decimals (macOS bash 3.2 has no EPOCHREALTIME).
now() { perl -MTime::HiRes=time -e 'printf "%.1f\n", time'; }

# step_done <name> <status> <started-at> [note]: one row of the closing summary.
step_done() {
    local secs
    secs=$(awk -v a="$3" -v b="$(now)" 'BEGIN{printf "%.1f", b-a}')
    printf '%s\t%s\t%s\t%s\n' "$1" "$2" "$secs" "${4:-}" >> "$steps_tsv"
}

# step_start <name>: "[x of y] name" for each recording's main steps, so a long
# run shows where it is.
STEPS_TOTAL=6
step_start() {
    step_no=$((step_no + 1))
    if [ "$USE_GUM" = "1" ]; then
        gum style --bold --foreground "#E69F00" "  [$step_no of $STEPS_TOTAL] $1"
    else
        echo "  [$step_no of $STEPS_TOTAL] $1"
    fi
}

# A recording's header line: styled with gum when it is there.
ui_title() {
    if [ "$USE_GUM" = "1" ]; then
        gum style --bold --foreground "#56B4E9" "$1"
    else
        echo "$1"
    fi
}

# run_spin <title> <command...>: a spinner while a quiet command runs.
run_spin() {
    local title="$1"; shift
    if [ "$USE_GUM" = "1" ]; then
        gum spin --spinner dot --title "  $title" --show-error -- "$@"
    else
        echo "  → $title"
        "$@"
    fi
}

# wait_spin <title> <pid>: wait for a background job, with a spinner.
wait_spin() {
    local title="$1" pid="$2"
    if [ "$USE_GUM" = "1" ]; then
        gum spin --spinner dot --title "  $title" -- \
            bash -c "while kill -0 $pid 2>/dev/null; do sleep 0.3; done"
    else
        echo "  → $title"
    fi
    wait "$pid"
}

# Fraction (0..1) of duration covered by silence.
silent_fraction() {
    awk -v spans="$1" -v dur="$2" 'BEGIN{
        n=split(spans, a, ","); tot=0
        for(i=1;i<=n;i++){ if(a[i]=="")continue; split(a[i], p, ":"); tot+=p[2]-p[1] }
        print (dur>0)? tot/dur : 0
    }'
}

fmt_hms() { awk -v s="$1" 'BEGIN{ s=int(s); printf "%d:%02d:%02d", s/3600, (s%3600)/60, s%60 }'; }

# If the track ends in a sustained silence (a span whose end reaches within
# TRAIL_TOL seconds of EOF), return the second where that silence starts: the cut
# point. Empty if there is no trailing silence. ONLY trailing silence qualifies,
# so trimming at the cut never shifts an earlier timestamp and alignment holds.
TRAIL_TOL_SECONDS=5
trailing_cut() {
    awk -v spans="$1" -v dur="$2" -v tol="$TRAIL_TOL_SECONDS" 'BEGIN{
        n=split(spans, a, ","); cut=-1
        for(i=1;i<=n;i++){ if(a[i]=="")continue; split(a[i], p, ":");
            if (p[2] >= dur - tol && p[1] > cut) cut=p[1] }
        if (cut >= 0) printf "%d", cut
    }'
}

PROGRESS_SCRIPT=$(mktemp /tmp/whisper_progress_XXXX.py)
trap 'rm -f "$PROGRESS_SCRIPT"' EXIT
cat > "$PROGRESS_SCRIPT" <<'PYEOF'
import sys, re
label = sys.argv[1]; duration = float(sys.argv[2]); bar_width = int(sys.argv[3])
def parse_time(t):
    p = t.replace(',', '.').split(':')
    if len(p) == 3: return int(p[0])*3600 + int(p[1])*60 + float(p[2])
    if len(p) == 2: return int(p[0])*60 + float(p[1])
    return 0
def format_time(s):
    m, s = divmod(int(s), 60); h, m = divmod(m, 60)
    return f"{h}:{m:02d}:{s:02d}" if h > 0 else f"{m}:{s:02d}"
pattern = re.compile(r'\[\s*[\d:.,]+\s*-->\s*([\d:.,]+)\s*\]')
last_pct = -1
for line in sys.stdin:
    match = pattern.search(line)
    if not match: continue
    current = parse_time(match.group(1)); pct = min(current / duration, 1.0)
    int_pct = int(pct * 100)
    if int_pct == last_pct: continue
    last_pct = int_pct
    filled = int(bar_width * pct)
    bar = '█' * filled + '░' * (bar_width - filled)
    sys.stdout.write(f"\r  → {label} [{bar}] {int_pct}% ({format_time(current)}/{format_time(duration)})")
    sys.stdout.flush()
bar = '█' * bar_width
sys.stdout.write(f"\r  → {label} [{bar}] 100% ({format_time(duration)}/{format_time(duration)})\n")
sys.stdout.flush()
PYEOF

whisper_progress() {
    local label="$1" duration="$2" bar_width=30
    if [ -z "$duration" ] || [ "$duration" -eq 0 ] 2>/dev/null; then
        local spin=('⠋' '⠙' '⠹' '⠸' '⠼' '⠴' '⠦' '⠧' '⠇' '⠏') i=0
        while IFS= read -r line; do
            printf "\r  → %s [%s] transcribing..." "$label" "${spin[$((i % 10))]}"; i=$((i + 1))
        done
        printf "\r  → %s ✓%-40s\n" "$label" ""; return
    fi
    python3 "$PROGRESS_SCRIPT" "$label" "$duration" "$bar_width"
}

merge_srt() {
    python3 - "$1" "$2" "$3" "$4" "$5" <<'EOF'
import sys, re
def parse_srt(path, label):
    entries = []
    try:
        content = open(path).read()
    except FileNotFoundError:
        return entries
    for block in content.strip().split('\n\n'):
        lines = block.strip().splitlines()
        if len(lines) < 3: continue
        m = re.match(r'(\d+:\d+:\d+,\d+)\s-->', lines[1])
        if not m: continue
        ts = m.group(1).replace(',', '.'); h, mn, s = ts.split(':')
        secs = int(h)*3600 + int(mn)*60 + float(s)
        text = ' '.join(lines[2:]).strip()
        if text: entries.append((secs, ts.replace('.', ','), label, text))
    return entries
srt_you, srt_caller, label_you, label_caller, out_file = sys.argv[1:]
entries = parse_srt(srt_you, label_you) + parse_srt(srt_caller, label_caller)
entries.sort(key=lambda x: x[0])
with open(out_file, 'w') as f:
    for _, ts, label, text in entries:
        f.write(f"[{ts.split(',')[0]}] [{label}] {text}\n")
print(f"Merged {len(entries)} segments")
EOF
}

# Transcribe one track wav -> srt, unless it is essentially all silence (skip to
# save time and to avoid whisper hallucinating on dead audio; an empty srt lets
# the merge proceed with just the other track).
transcribe_track() {
    local wav="$1" srt_base="$2" label="$3" spans="$4"
    local dur frac cut proc_dur
    local dur_flag=()
    dur=$(get_duration "$wav")
    frac=$(silent_fraction "$spans" "${dur:-0}")
    if awk -v f="$frac" 'BEGIN{exit !(f >= 0.95)}'; then
        echo "  ⏭  ${label} track is essentially silent, skipping transcription"
        : > "${srt_base}.srt"
        return
    fi
    # Trailing-silence trim: if the track goes quiet and never recovers, cap whisper
    # at the cut so it does not grind through (and hallucinate on) the dead tail.
    # Only ever trims the END, so earlier timestamps do not move and alignment holds.
    proc_dur="$dur"
    cut=$(trailing_cut "$spans" "${dur:-0}")
    if [ -n "$cut" ] && [ "$cut" -lt "${dur:-0}" ] 2>/dev/null; then
        dur_flag=(--duration $(( cut * 1000 )))   # stop at the silence start; padding into it re-invites a boundary hallucination
        proc_dur="$cut"
        echo "  ✂  ${label}: trailing silence from $(fmt_hms "$cut"), transcribing only up to there"
    fi
    GGML_METAL_PATH_RESOURCES="$WHISPER_METAL_RESOURCES" \
    "$WHISPER_BIN" --model "$WHISPER_MODEL" --beam-size 5 --entropy-thold 2.4 -mc 0 \
        "${VAD_FLAG[@]}" "${dur_flag[@]}" \
        --output-srt --output-file "$srt_base" "$wav" 2>/dev/null \
        | whisper_progress "$label" "$proc_dur"
}

# Transcribe one track with the chosen engine, falling back to whisper if a
# Deepgram request fails. Appends a "# transcript <track>: <engine>" header line.
transcribe_any() {
    local wav="$1" srt_base="$2" label="$3" spans="$4" track="$5" diarize="$6"
    local dur frac out status
    dur=$(get_duration "$wav")
    frac=$(silent_fraction "$spans" "${dur:-0}")
    if awk -v f="$frac" 'BEGIN{exit !(f >= 0.95)}'; then
        echo "  ⏭  ${label} track is essentially silent, skipping transcription"
        : > "${srt_base}.srt"
        echo "# transcript ${track}: none (track silent)" >> "$tmp_engine_header"
        return
    fi
    if [ "$TRANSCRIBER" = "deepgram" ]; then
        local dg_args=(--srt "${srt_base}.srt" --raw "$parts_dir/${track}.deepgram.json")
        [ "$diarize" = "1" ] && dg_args+=(--diarize --speakers "$parts_dir/${track}.speakers.json")
        echo "  → ${label}: sending to Deepgram..."
        out=$( cd "$REPO_DIR" && python3 -m casting_call.deepgram transcribe "$wav" "${dg_args[@]}" )
        status=$?
        if [ "$status" -eq 0 ]; then
            echo "  ✓ ${label}: Deepgram, $out"
            local note="Deepgram nova-3 (mip_opt_out)"
            [ "$diarize" = "1" ] && note+=", diarized"
            echo "# transcript ${track}: $note" >> "$tmp_engine_header"
            printf -v "engine_${track}" '%s' deepgram
            return
        fi
        echo "  ⚠⚠ ${label}: Deepgram failed (${out:-status $status}); transcribing with whisper instead"
        echo "# transcript ${track}: whisper (Deepgram failed: ${out:-status $status})" >> "$tmp_engine_header"
    else
        echo "# transcript ${track}: whisper" >> "$tmp_engine_header"
    fi
    transcribe_track "$wav" "$srt_base" "$label" "$spans"
}

# A track whose wav is essentially silence (>= 95%) is not sent anywhere.
track_silent() {
    local dur frac
    dur=$(get_duration "$1")
    frac=$(silent_fraction "$2" "${dur:-0}")
    awk -v f="$frac" 'BEGIN{exit !(f >= 0.95)}'
}

# Both tracks to Deepgram at once; a track that fails falls back to whisper on
# its own, with the same header lines transcribe_any writes.
transcribe_both_deepgram() {
    local dg_args=() status_json="/tmp/whisper_${filename}_dg_status.json" track label wav spans
    : > "$status_json"
    if track_silent "$tmp_you" "$spans_you"; then
        echo "  ⏭  ${YOU_LABEL} track is essentially silent, skipping transcription"
        : > "${tmp_srt_you}"; echo "# transcript you: none (track silent)" >> "$tmp_engine_header"
    else
        dg_args+=(--you "$tmp_you" --you-srt "$tmp_srt_you")
    fi
    if track_silent "$tmp_caller" "$spans_caller"; then
        echo "  ⏭  ${CALLER_LABEL} track is essentially silent, skipping transcription"
        : > "${tmp_srt_caller}"; echo "# transcript caller: none (track silent)" >> "$tmp_engine_header"
    else
        dg_args+=(--caller "$tmp_caller" --caller-srt "$tmp_srt_caller")
    fi
    [ ${#dg_args[@]} -eq 0 ] && return
    ( cd "$REPO_DIR" && "$PY" -m casting_call.parallel deepgram --parts "$parts_dir" \
        --status "$status_json" "${dg_args[@]}" )
    for track in you caller; do
        case " ${dg_args[*]} " in *" --$track "*) ;; *) continue ;; esac
        local verdict reason
        verdict=$( "$PY" -c 'import json,sys; r=json.load(open(sys.argv[1])).get(sys.argv[2]) or {}; print("ok" if r.get("ok") else "failed"); print(r.get("reason") or "no result")' "$status_json" "$track" 2>/dev/null )
        reason=$(echo "$verdict" | sed -n 2p); verdict=$(echo "$verdict" | sed -n 1p)
        if [ "$verdict" = "ok" ]; then
            local note="Deepgram nova-3 (mip_opt_out)"
            [ "$track" = "caller" ] && note+=", diarized"
            echo "# transcript ${track}: $note" >> "$tmp_engine_header"
            printf -v "engine_${track}" '%s' deepgram
        else
            if [ "$track" = "you" ]; then label="$YOU_LABEL"; wav="$tmp_you"; spans="$spans_you"
            else label="$CALLER_LABEL"; wav="$tmp_caller"; spans="$spans_caller"; fi
            echo "  ⚠⚠ ${label}: Deepgram failed (${reason:-unknown}); transcribing with whisper instead"
            echo "# transcript ${track}: whisper (Deepgram failed: ${reason:-unknown})" >> "$tmp_engine_header"
            transcribe_track "$wav" "/tmp/whisper_${filename}_${track}" "$label" "$spans"
        fi
    done
    rm -f "$status_json"
}

# ── run ──────────────────────────────────────────────────────────────────────
run_began=$(now)
total=${#recordings[@]}
echo "Found $total recording(s) (.mkv/.mp4)"
[ "$n_audio_only" -gt 0 ] && echo "  of which $n_audio_only audio-only (card take, no video)"
[ "$TRANSCRIBER" = "whisper" ] && echo "Model: $WHISPER_MODEL"
echo "Layout: 4 tracks = master, [${YOU_LABEL}], [${CALLER_LABEL}], markers | 3 tracks = [${YOU_LABEL}], [${CALLER_LABEL}], markers"
echo ""
if [ "$total" -eq 0 ]; then
    echo "Nothing to do. Point this at a folder of OBS .mkv recordings or card-take call folders."; exit 0
fi

current=0
for input_file in "${recordings[@]}"; do
    current=$((current + 1))
    audio_only=0
    if [ -d "$input_file" ]; then
        # Audio-only call: the folder is both the source and the output folder.
        audio_only=1
        rec_dir="$input_file"; filename=$(basename "$rec_dir")
    else
        filename=$(rec_name "$input_file")
        rec_dir="$INPUT_DIR/$filename"
    fi
    STEPS_TOTAL=$((6 + audio_only))   # audio-only adds the screenshots step
    parts_dir="$rec_dir/parts"
    txt_out="$rec_dir/${filename}.txt"
    combined_mp3="$rec_dir/${filename}.mp3"
    tmp_you="/tmp/whisper_${filename}_you.wav"
    tmp_caller="/tmp/whisper_${filename}_caller.wav"
    tmp_mk="/tmp/whisper_${filename}_markers.wav"
    tmp_srt_you="/tmp/whisper_${filename}_you.srt"
    tmp_srt_caller="/tmp/whisper_${filename}_caller.srt"
    tmp_card_header="/tmp/whisper_${filename}_card_header.txt"
    tmp_card_cues="/tmp/whisper_${filename}_card_cues.txt"
    tmp_card_filled="/tmp/whisper_${filename}_card_filled.txt"
    tmp_engine_header="/tmp/whisper_${filename}_engine_header.txt"
    : > "$tmp_engine_header"
    engine_you=whisper; engine_caller=whisper
    rm -f "$parts_dir/caller.speakers.json"

    ui_title "[$current/$total] $filename"
    rec_began=$(now)
    steps_tsv="/tmp/whisper_${filename}_steps.tsv"
    : > "$steps_tsv"
    ocr_pid=""

    if [ -f "$txt_out" ]; then
        echo "  ⏭  Transcript already exists, skipping"; continue
    fi
    tmp_take="/tmp/whisper_${filename}_take.mka"
    if [ "$audio_only" = "1" ]; then
        if ! take_layout=$( cd "$REPO_DIR" && python3 -m casting_call.audioonly mux "$rec_dir" "$tmp_take" ); then
            echo "  ✗ Could not read the card take in $rec_dir; skipping."
            rm -f "$tmp_take"; continue
        fi
        echo "  → Audio-only call from the card take ($take_layout), no video"
        input_file="$tmp_take"
    fi
    n_tracks=$(audio_track_count "$input_file")
    if [ "${n_tracks:-0}" -lt 2 ]; then
        echo "  ✗ Only one audio track — not a multi-track recording."
        echo "    If the far side is on video only, recover from captions: ripcap $input_file"
        continue
    fi

    # Stream indices for this file's layout. master is empty on pre-2026-10-08
    # recordings, which get a combined mix built from the separate tracks instead.
    if [ "$n_tracks" -ge 4 ]; then
        master_s=0; you_s=1; cal_s=2; mk_s=3
    else
        master_s=""; you_s=0; cal_s=1; mk_s=""
        [ "$n_tracks" -ge 3 ] && mk_s=2
    fi
    if [ -n "$MARKER_TRACK" ]; then
        if ! [[ "$MARKER_TRACK" =~ ^[0-9]+$ ]] || [ "$MARKER_TRACK" -lt 1 ] || [ "$MARKER_TRACK" -gt "$n_tracks" ]; then
            echo "  ✗ MARKER_TRACK=$MARKER_TRACK, but this file has tracks 1-$n_tracks; skipping."; continue
        fi
        mk_s=$((MARKER_TRACK - 1))
        echo "  → Markers read from Track $MARKER_TRACK (MARKER_TRACK override)"
    fi

    mkdir -p "$parts_dir"

    # Caption frames for the naming step, read in the background from here on,
    # so the slow OCR pass overlaps the demux and the transcription instead of
    # following them. A cache left by an earlier run of this video is reused.
    frames_cache="$parts_dir/caption-frames.json"
    if [ "$CAPTION_NAMES" = "1" ] && [ ! -s "$frames_cache" ] && has_stream "$input_file" v:0 \
        && command -v tesseract &>/dev/null && [ -n "$(ocr_python)" ]; then
        ocr_began=$(now)
        ( cd "$REPO_DIR" && "$(ocr_python)" -m casting_call.parallel ocr "$input_file" \
            --frames "$frames_cache" > "$parts_dir/caption-frames.log" 2>&1 ) &
        ocr_pid=$!
        echo "  → Reading Meet caption frames in the background"
    fi

    # Each track fans out into: a 16k mono WAV (whisper,
    # transient) and a source-rate MP3 (deliverable). you/caller get loudnorm; the
    # markers track is left raw. The combined mono MP3 is the master track when the
    # rig recorded one, else an amix of the separate tracks; either way it is
    # loudnorm'd so it sits at a sane level.
    step_no=0
    step_start "Extract tracks"
    step_began=$(now)
    LN="loudnorm=I=-16:TP=-1.5:LRA=11"
    if [ -n "$master_s" ]; then
        # loudnorm is ~95% of this step and single-threaded, so each loudnorm'd
        # track gets its own ffmpeg and the three run at once (6:25 -> ~1:30 on
        # an hour-long call). Each process re-reads the file; the read is cheap.
        rest_fc="[0:a:${master_s}]${LN}[mix]"
        rest_outs=()
        if [ -n "$mk_s" ]; then
            rest_fc="[0:a:${mk_s}]asplit=2[t3_w][t3_m];${rest_fc}"
            rest_outs=(-map "[t3_w]" -ar 16000 -ac 1 -c:a pcm_s16le "$tmp_mk"
                       -map "[t3_m]" -c:a libmp3lame -q:a 4 "$parts_dir/markers.mp3")
        fi
        rest_outs+=(-map "[mix]" -ac 1 -c:a libmp3lame -q:a 2 "$combined_mp3")
        (
            ffmpeg -i "$input_file" -filter_complex "[0:a:${you_s}]${LN},asplit=2[w][m]" \
                -map "[w]" -ar 16000 -ac 1 -c:a pcm_s16le "$tmp_you" \
                -map "[m]" -c:a libmp3lame -q:a 2 "$parts_dir/you.mp3" -y -loglevel error &
            p_you=$!
            ffmpeg -i "$input_file" -filter_complex "[0:a:${cal_s}]${LN},asplit=2[w][m]" \
                -map "[w]" -ar 16000 -ac 1 -c:a pcm_s16le "$tmp_caller" \
                -map "[m]" -c:a libmp3lame -q:a 2 "$parts_dir/caller.mp3" -y -loglevel error &
            p_cal=$!
            ffmpeg -i "$input_file" -filter_complex "$rest_fc" "${rest_outs[@]}" -y -loglevel error &
            p_rest=$!
            rc=0
            for p in $p_you $p_cal $p_rest; do wait "$p" || rc=1; done
            exit $rc
        ) &
        wait_spin "Extracting tracks ($n_tracks in file, 3 at once)..." "$!"
    else
        # Older three-track recordings have no master, so the mix is an amix of
        # the loudnorm'd tracks and has to share their graph: one pass.
        fc="[0:a:${you_s}]${LN},asplit=3[you_w][you_m][you_x];"
        fc+="[0:a:${cal_s}]${LN},asplit=3[cal_w][cal_m][cal_x];"
        outs=(-map "[you_w]" -ar 16000 -ac 1 -c:a pcm_s16le "$tmp_you"
              -map "[cal_w]" -ar 16000 -ac 1 -c:a pcm_s16le "$tmp_caller"
              -map "[you_m]" -c:a libmp3lame -q:a 2 "$parts_dir/you.mp3"
              -map "[cal_m]" -c:a libmp3lame -q:a 2 "$parts_dir/caller.mp3")
        mix_in="[you_x][cal_x]"; n_mix=2
        if [ -n "$mk_s" ]; then
            fc+="[0:a:${mk_s}]asplit=3[t3_w][t3_m][t3_x];"
            outs+=(-map "[t3_w]" -ar 16000 -ac 1 -c:a pcm_s16le "$tmp_mk"
                   -map "[t3_m]" -c:a libmp3lame -q:a 4 "$parts_dir/markers.mp3")
            mix_in+="[t3_x]"; n_mix=3
        fi
        fc+="${mix_in}amix=inputs=${n_mix}:normalize=1,${LN}[mix]"
        outs+=(-map "[mix]" -ac 1 -c:a libmp3lame -q:a 2 "$combined_mp3")
        run_spin "Extracting tracks ($n_tracks in file)..." \
            ffmpeg -i "$input_file" -filter_complex "$fc" "${outs[@]}" -y -loglevel error
    fi
    if [ $? -ne 0 ] || [ ! -s "$tmp_you" ] || [ ! -s "$tmp_caller" ]; then
        echo "  ✗ Extraction failed for $filename; skipping."
        [ -n "$ocr_pid" ] && kill "$ocr_pid" 2>/dev/null
        continue
    fi
    step_done "extract tracks" ok "$step_began"

    # Card backup: fill OBS dropouts in the track WAVs before anything measures
    # or transcribes them. Skipped entirely without a card take.
    card_cues=""; card_filled_caller=""
    rm -f "$tmp_card_header" "$tmp_card_cues" "$tmp_card_filled"
    if [ "$audio_only" = "1" ]; then
        # The card IS the recording: nothing to line up or fill. Its PLAY-key
        # marks are already on the take's own clock.
        card_note=""; card_found=1
        card_cues=$( cd "$REPO_DIR" && python3 -m casting_call.audioonly cues "$rec_dir" )
        printf '# audio: P4next card take only (no OBS recording, no video)\n' > "$tmp_card_header"
    else
        card_note=$( cd "$REPO_DIR" && python3 -m casting_call.card find "$rec_dir" --video "$input_file" )
        card_found=$?
    fi
    if [ "$card_found" -ne 0 ] && [ -n "$card_note" ]; then
        echo "  ⚠  $card_note"
    fi
    step_start "Card take"
    step_began=$(now)
    if [ "$card_found" -eq 0 ]; then
        echo "  → Card take found; lining it up and checking OBS for dropouts..."
        mk_arg=()
        [ -n "$mk_s" ] && mk_arg=(--markers "$tmp_mk")
        ( cd "$REPO_DIR" && python3 -m casting_call.fill "$rec_dir" \
            --video "$input_file" --you "$tmp_you" --caller "$tmp_caller" "${mk_arg[@]}" \
            --report "$parts_dir/health.txt" --header "$tmp_card_header" \
            --cues-out "$tmp_card_cues" --filled-caller-out "$tmp_card_filled" \
            | sed 's/^/  → /' )
        card_cues=$(cat "$tmp_card_cues" 2>/dev/null)
        card_filled_caller=$(cat "$tmp_card_filled" 2>/dev/null)
        step_done "card take" ok "$step_began" "lined up, dropouts checked"
    elif [ "$audio_only" = "1" ]; then
        step_done "card take" ok "$step_began" "audio-only call, the take is the recording"
    else
        step_done "card take" skipped "$step_began" "no take found"
    fi

    # Detect silence BEFORE transcribing: spans clean hallucinations, and a
    # sustained one flags a probable dropout.
    spans_you=$(silent_spans "$tmp_you" "$SILENCE_DBFS" "$SILENCE_CLEAN_MIN")
    spans_caller=$(silent_spans "$tmp_caller" "$SILENCE_DBFS" "$SILENCE_CLEAN_MIN")

    read -r gap_start gap_dur <<< "$(longest_span "$spans_caller")"
    if [ -n "$gap_dur" ] && awk -v d="$gap_dur" -v t="$SILENCE_GAP_SECONDS" 'BEGIN{exit !(d>=t)}'; then
        echo "  ⚠  Far side (${CALLER_LABEL}) went silent for $(fmt_hms "$gap_dur") starting at $(fmt_hms "$gap_start")."
        if [ "$CAPTION_BACKUP" = "1" ]; then
            echo "     Checking Meet captions for that stretch after transcription."
        else
            echo "     If the call was still going, the capture dropped. Recover from captions:"
            echo "       ripcap $input_file --region <x,y,w,h>"
        fi
    fi

    # Transcribe each track (dead tracks are skipped). Deepgram takes both
    # tracks at once; whisper runs them one after the other.
    step_start "Transcribe"
    step_began=$(now)
    if [ "$TRANSCRIBER" = "deepgram" ]; then
        transcribe_both_deepgram
    else
        transcribe_any "$tmp_you" "/tmp/whisper_${filename}_you" "$YOU_LABEL" "$spans_you" you 0
        transcribe_any "$tmp_caller" "/tmp/whisper_${filename}_caller" "$CALLER_LABEL" "$spans_caller" caller 1
    fi
    tr_status=ok
    grep -q "whisper (Deepgram failed" "$tmp_engine_header" 2>/dev/null && tr_status=warn
    step_done "transcribe" "$tr_status" "$step_began" "you: $engine_you, far side: $engine_caller"

    # Weave.
    echo "  → Merging transcripts..."
    result=$(merge_srt "$tmp_srt_you" "$tmp_srt_caller" "$YOU_LABEL" "$CALLER_LABEL" "$txt_out")
    echo "  ✓ Woven ($result)"

    # Raw per-track transcripts (pre-clean) for reference in parts/.
    merge_srt "$tmp_srt_you"    "/dev/null" "$YOU_LABEL"    "-" "$parts_dir/you.txt"    >/dev/null
    merge_srt "$tmp_srt_caller" "/dev/null" "$CALLER_LABEL" "-" "$parts_dir/caller.txt" >/dev/null

    # Strip hallucinations: lines inside a silent span for their channel, + junk phrases.
    # Only whisper invents speech on silence. Deepgram's word times can start a
    # beat before the level clears the silence floor, so its lines are not
    # checked against the spans (that dropped a real line on the 2026-11-14 test).
    clean_you="$spans_you"; clean_caller="$spans_caller"
    [ "$engine_you" = "deepgram" ] && clean_you=""
    [ "$engine_caller" = "deepgram" ] && clean_caller=""
    ( cd "$REPO_DIR" && python3 -m casting_call.clean "$txt_out" \
        --you-label "$YOU_LABEL" --caller-label "$CALLER_LABEL" \
        --silent-you "$clean_you" --silent-caller "$clean_caller" \
        | sed 's/^/  → /' )

    # Caption backup: read Meet's captions over each long far-side silence, and
    # over each long stretch where the far side produced no lines at all, and
    # splice them in where they show someone else was talking. Runs after the
    # clean step, which has already dropped whisper's inventions on that silence.
    step_start "Caption backup"
    step_began=$(now)
    caption_windows=$( cd "$REPO_DIR" && python3 -m casting_call.gaps "$txt_out" \
        --label "$CALLER_LABEL" --min "$CAPTION_TEXT_GAP_SECONDS" \
        --duration "$(get_duration "$input_file")" \
        --also "$(long_spans "$spans_caller" "$CAPTION_GAP_SECONDS")" \
        --minus "$card_filled_caller" )
    if [ "$CAPTION_BACKUP" = "1" ] && [ -n "$caption_windows" ]; then
        if ! has_stream "$input_file" v:0; then
            echo "  ⚠  Far side went quiet but there is no video to read captions from."
        elif ! command -v tesseract &>/dev/null || [ -z "$(ocr_python)" ]; then
            echo "  ⚠  Far side went quiet; caption backup needs tesseract + pytesseract."
            echo "     brew install tesseract && pip3 install pytesseract --break-system-packages"
        else
            echo "  → Reading Meet captions where the far side went quiet or stopped transcribing..."
            ( cd "$REPO_DIR" && "$(ocr_python)" -m casting_call.backup \
                "$input_file" "$txt_out" --windows "$caption_windows" \
                --parts "$parts_dir" --caller-label "$CALLER_LABEL" | sed 's/^/  → /' )
        fi
        step_done "caption backup" ok "$step_began" "far side went quiet"
    fi

    # Caption names: rename [Caller] lines from Meet's caption speaker labels.
    # Never fails the run: the transcript is only rewritten once naming finishes.
    step_start "Caption names"
    if [ "$CAPTION_NAMES" != "1" ]; then
        echo "  ⏭  Caption names off (CAPTION_NAMES=0); far side stays [${CALLER_LABEL}]"
    elif ! has_stream "$input_file" v:0; then
        echo "  ⏭  Caption names: no video in this recording; far side stays [${CALLER_LABEL}]"
    elif ! command -v tesseract &>/dev/null || [ -z "$(ocr_python)" ]; then
        echo "  ⚠  Caption names need tesseract + numpy/pillow/pytesseract; far side stays [${CALLER_LABEL}]"
        echo "     brew install tesseract && pip3 install pytesseract --break-system-packages"
    else
        names_frames=()
        if [ -n "$ocr_pid" ]; then
            wait_spin "Finishing caption frames (started $(fmt_hms "$(awk -v a="$ocr_began" -v b="$(now)" 'BEGIN{print int(b-a)}')") ago)..." "$ocr_pid"
            ocr_status=$?
            sed 's/^/  → /' "$parts_dir/caption-frames.log" 2>/dev/null
            if [ "$ocr_status" -eq 0 ] && [ -s "$frames_cache" ]; then
                step_done "caption frames" ok "$ocr_began" "read in the background"
            else
                step_done "caption frames" warn "$ocr_began" "background read failed; naming reads the video"
            fi
            ocr_pid=""
        fi
        [ -s "$frames_cache" ] && names_frames=(--frames "$frames_cache")
        step_began=$(now)
        echo "  → Naming the far side from Meet captions..."
        ( cd "$REPO_DIR" && "$(ocr_python)" -m casting_call.names \
            "$input_file" "$txt_out" --parts "$parts_dir" "${names_frames[@]}" \
            --caller-label "$CALLER_LABEL" 2>&1 | sed 's/^/  → /' )
        step_done "caption names" ok "$step_began"
    fi
    # Caption names skipped: a background read still running is not needed.
    [ -n "$ocr_pid" ] && { kill "$ocr_pid" 2>/dev/null; wait "$ocr_pid" 2>/dev/null; ocr_pid=""; }

    # The marker track (Track 4 now, Track 3 before 2026-10-08): pre-canned
    # marker phrases, if the rig recorded them.
    #
    # Do NOT hand the whole track to whisper. It is ~99% silence with short clips
    # scattered through it, and whisper merges the lot into one segment stamped at
    # the first sound: on a 31-minute call with 17 presses that produced ONE marker
    # at 0:00:04 and threw every other timestamp away. Timestamps are the whole
    # point of the rig, so that failure is total even though the words survive.
    #
    # marker_track finds the presses with silencedetect (the track is silence by
    # construction, so this is exact) and gives whisper one short slice per press,
    # where there is nothing to merge with.
    # OBS in Safe Mode (after a crash) runs without obs-websocket, so the Stream
    # Deck cannot play a single clip and the call looks like nothing was pressed.
    if [ "$audio_only" != "1" ]; then
        safe_note=$( cd "$REPO_DIR" && python3 -m casting_call.obslog "$input_file" )
        [ -n "$safe_note" ] && echo "  ⚠  $safe_note"
    fi

    step_start "Markers + frames"
    step_began=$(now)
    if [ -n "$mk_s" ]; then
        echo "  → Parsing markers (Track $((mk_s + 1)))..."
        # A marker track at digital silence usually means the marker audio went
        # to another track in OBS, not that nothing was pressed. Say so, since
        # the transcript alone would just look marker-free.
        mk_peak=$(peak_db "$tmp_mk")
        if [ -n "$mk_peak" ] && awk -v p="$mk_peak" 'BEGIN{exit !(p <= -90)}'; then
            echo "  ⚠  Track $((mk_s + 1)) (markers) is digital silence. If you pressed pad A"
            echo "     (or a Stream Deck key) on this call, check which OBS track the P4next"
            echo "     sound pads channels feed, then rerun with MARKER_TRACK=<that track>."
        fi
        # One full-resolution frame per press, while the .mkv still exists.
        frame_args=()
        if has_stream "$input_file" v:0; then
            frame_args=(--video "$input_file" --frames-dir "$rec_dir/markers"
                        --json-out "$rec_dir/markers.json")
        fi
        ( cd "$REPO_DIR" && python3 -m casting_call.marker_track \
            "$tmp_mk" "$txt_out" \
            --whisper-bin "$WHISPER_BIN" \
            --model "$WHISPER_MODEL" \
            --metal-resources "$WHISPER_METAL_RESOURCES" \
            --mode "$MARKER_MODE" \
            --extra-marks "$card_cues" \
            "${frame_args[@]}" \
            --parts-out "$parts_dir/markers.txt" | sed 's/^/  → /' )
        n_marks=$(grep -c '\[MARKER\]' "$txt_out" 2>/dev/null)
        step_done "markers + frames" ok "$step_began" "${n_marks:-0} marker(s)"
    fi

    # Audio-only: the screenshots in the call folder are the frames.
    if [ "$audio_only" = "1" ]; then
        step_start "Screenshots"
        step_began=$(now)
        ( cd "$REPO_DIR" && python3 -m casting_call.shots "$rec_dir" "$txt_out" | sed 's/^/  → /' )
        step_done "screenshots" ok "$step_began"
    fi

    # Relabel Caller lines from a caption-derived speaker timeline, if present.
    speakers_json="$INPUT_DIR/speakers.json"
    if [ -f "$speakers_json" ]; then
        echo "  → Relabeling Caller lines from speakers.json..."
        ( cd "$REPO_DIR" && python3 -c "
import sys, json
from casting_call.timeline import Span
from casting_call.roster import load_roster
from casting_call.transcript import parse_transcript, resolve_attribution, render_transcript
from casting_call.coverage import coverage_report
txt, spath = sys.argv[1], sys.argv[2]
roster = load_roster('speakers_roster.json')
spans = [Span(**s) for s in json.load(open(spath))]
entries = parse_transcript(open(txt).read())
out, info = resolve_attribution(entries, spans, 1.5, roster.self_name, 'Caller')
open(txt, 'w').write(render_transcript(out))
if info['mode'] == 'collapse':
    print(f\"  ✓ 2-person call: all Caller lines -> {info['speaker']}\")
r = coverage_report(out, 'Caller')
print(f\"  ✓ {r['attributed_lines']}/{r['caller_lines']} Caller lines attributed ({r['attributed_pct']}%)\")
" "$txt_out" "$speakers_json" )
    fi

    # Header naming each track's source and the card alignment. Last, because
    # every step above rewrites the transcript from its timestamped lines only.
    head_files=()
    [ -s "$tmp_engine_header" ] && head_files+=("$tmp_engine_header")
    [ -s "$tmp_card_header" ] && head_files+=("$tmp_card_header")
    if [ ${#head_files[@]} -gt 0 ]; then
        cat "${head_files[@]}" "$txt_out" > "$txt_out.tmp" && mv "$txt_out.tmp" "$txt_out"
    fi

    rm -f "$tmp_you" "$tmp_caller" "$tmp_mk" "$tmp_srt_you" "$tmp_srt_caller" "$tmp_take" \
        "$tmp_card_header" "$tmp_card_cues" "$tmp_card_filled" "$tmp_engine_header"

    echo ""
    rec_secs=$(awk -v a="$rec_began" -v b="$(now)" 'BEGIN{printf "%.1f", b-a}')
    ( cd "$REPO_DIR" && "$PY" -m casting_call.ui summary "$steps_tsv" --total "$rec_secs" \
        --next "/process-transcript $rec_dir" )
    rm -f "$steps_tsv"
    echo ""
done

run_secs=$(awk -v a="$run_began" -v b="$(now)" 'BEGIN{print int(b-a)}')
done_line="Complete in $(fmt_hms "$run_secs").  Output → $INPUT_DIR/<name>/ (transcript, mp3, parts/, markers/)"
if [ "$USE_GUM" = "1" ]; then
    gum style --border rounded --padding "0 1" --border-foreground "#009E73" \
        "$done_line" "Next, in Claude Code: /process-transcript <the call folder above>"
else
    echo "$done_line"
    echo "Next, in Claude Code: /process-transcript <the call folder above>"
fi
