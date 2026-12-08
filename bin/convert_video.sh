#!/bin/bash

# OPTIONAL: render a smaller, playable .mp4 from a multi-track recording.
#
# Audio, first one available:
#   1. The P4next card's stereo mix, when a card take sits next to the
#      recording (<name>.card/, or an unrenamed take folder paired by start
#      time) and ripa lined it up (<name>/align.json, usable). Both sides at
#      the levels set on the P4next, shifted onto the video timeline.
#   2. The master mix (Track 1) on four-track files (2026-10-08 on, including
#      the P4next "Call P4" scene).
#   3. Older two- and three-track files: you = left, caller = right.
#
# A .mp4 older than its align.json is rendered again, so running ripa after
# ripv still gets the card soundtrack.
#
# The pipeline does NOT need this (transcription reads the .mkv directly). It is
# purely for watching a call back, or eyeballing captions. The .mkv stays the
# canonical recording; this is a compressed convenience copy you can keep around
# without eating the disk the raw recordings do.
#
# Video is re-encoded to H.265 (HEVC, CRF 24) — lossy but far smaller than the
# source, and playable in QuickTime/IINA on macOS (the hvc1 tag is what makes
# QuickTime recognize it).
#
# Output lands in the same per-recording folder ripa creates: <name>/<name>.mp4,
# next to <name>.mp3 and the parts/ tracks. Run ripa first (or after) and each
# recording ends up as one self-contained folder.
#
# Usage: convert_video.sh [directory]

INPUT_DIR="${1:-.}"
REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$REPO_DIR/bin/layout.sh"
# Absolute, because the card lookups below run from inside REPO_DIR.
if [ ! -d "$INPUT_DIR" ]; then
    echo "Error: directory not found: $INPUT_DIR"; exit 1
fi
INPUT_DIR="$(cd "$INPUT_DIR" && pwd)"

shopt -s nullglob
recordings=("$INPUT_DIR"/*.mkv "$INPUT_DIR"/*.mp4)
shopt -u nullglob

total=${#recordings[@]}
current=0

fmt_secs() {  # whole seconds -> H:MM:SS or M:SS
    local s=${1:-0} h m
    h=$((s / 3600)); m=$((s % 3600 / 60)); s=$((s % 60))
    if [ "$h" -gt 0 ]; then printf '%d:%02d:%02d' "$h" "$m" "$s"; else printf '%d:%02d' "$m" "$s"; fi
}

# Reads ffmpeg's -progress key=value stream and prints a timestamped line every
# 5%, plus one every 5 minutes even if the percentage hasn't moved. Plain lines,
# no carriage returns, so the overnight log stays readable and a stall shows as
# a gap in the timestamps.
#
# When a terminal is attached, a live bar is also drawn on /dev/tty, which
# bypasses ripo's log so the log keeps only the plain lines. RIPV_BAR=0 turns
# the bar off.
tty_ok() { [ "${RIPV_BAR:-1}" != 0 ] && { : > /dev/tty; } 2>/dev/null; }

draw_bar() {  # $1 pct, $2 done secs, $3 total secs, $4 speed, $5 eta secs
    local w=30 fill bar
    fill=$(( $1 * w / 100 )); [ "$fill" -gt "$w" ] && fill=$w
    bar=$(printf '%*s' "$fill" '' | tr ' ' '#')$(printf '%*s' $((w - fill)) '' | tr ' ' '-')
    printf '\r\033[K  [%s] %3d%%  %s / %s  %s%s' "$bar" "$1" "$(fmt_secs "$2")" "$(fmt_secs "$3")" \
        "${4:-?}" "${5:+  eta $(fmt_secs "$5")}" > /dev/tty
}

encode_progress() {
    local dur_us next=5 last_print t_us=0 speed="" key val pct eta bar=0
    dur_us=$(awk -v d="${1:-0}" 'BEGIN{printf "%d", d*1000000}')
    last_print=$(date +%s)
    tty_ok && bar=1
    while IFS='=' read -r key val; do
        case "$key" in
            out_time_us) [[ "$val" =~ ^[0-9]+$ ]] && t_us=$val ;;
            speed) speed=${val// /} ;;
            progress)
                [ "$val" = end ] && break
                [ "$dur_us" -gt 0 ] || continue
                pct=$((t_us * 100 / dur_us))
                eta=$(awk -v r="$((dur_us - t_us))" -v s="${speed%x}" \
                    'BEGIN{ if (s+0 > 0) printf "%d", r/1000000/s; else print "" }')
                [ "$bar" = 1 ] && draw_bar "$pct" $((t_us / 1000000)) $((dur_us / 1000000)) "$speed" "$eta"
                if [ "$pct" -ge "$next" ] || [ $(( $(date +%s) - last_print )) -ge 300 ]; then
                    [ "$bar" = 1 ] && printf '\r\033[K' > /dev/tty
                    printf '  [%s] %3d%%  %s / %s  speed %s%s\n' "$(date +%H:%M:%S)" "$pct" \
                        "$(fmt_secs $((t_us / 1000000)))" "$(fmt_secs $((dur_us / 1000000)))" \
                        "${speed:-?}" "${eta:+  eta $(fmt_secs "$eta")}"
                    last_print=$(date +%s)
                    while [ "$next" -le "$pct" ]; do next=$((next + 5)); done
                fi
                ;;
        esac
    done
    [ "$bar" = 1 ] && printf '\r\033[K' > /dev/tty
    cat > /dev/null  # drain anything left so ffmpeg never blocks on a full pipe
}

echo "Found $total recording(s) to render"
echo "Audio: card stereo mix if lined up, else master mix (Track 1) on 4-track files, else L=you R=caller"
echo "--------------------------"

for input_file in "${recordings[@]}"; do
    filename=$(rec_name "$input_file")
    current=$((current + 1))
    rec_dir="$INPUT_DIR/$filename"
    out="$rec_dir/${filename}.mp4"

    echo "[$current/$total] $filename"
    if [ -f "$out" ]; then
        if [ -f "$rec_dir/align.json" ] && [ "$rec_dir/align.json" -nt "$out" ]; then
            echo "  ↻  align.json is newer than the .mp4, rendering again"
        else
            echo "  ⏭  already rendered, skipping"; continue
        fi
    fi
    mkdir -p "$rec_dir"

    # Legacy files: downmix each voice track to mono (handles mono or stereo
    # tracks) and put you on the left, the caller on the right. Either way the
    # video is re-encoded to H.265 to shrink it. hvc1 tag keeps QuickTime happy;
    # +faststart moves the moov atom up for instant playback.
    n_tracks=$(ffprobe -v error -select_streams a -show_entries stream=index \
        -of csv=p=0 "$input_file" 2>/dev/null | grep -c .)
    card_in=(); extra_in=(); offset=""
    offset=$( cd "$REPO_DIR" && python3 -m casting_call.align offset "$rec_dir" 2>/dev/null )
    if [ -n "$offset" ]; then
        while IFS= read -r arg; do card_in+=("$arg"); done < <(
            cd "$REPO_DIR" && python3 -m casting_call.card input-args "$rec_dir" mix \
                --video "$input_file" )
    fi
    if [ "${#card_in[@]}" -gt 0 ]; then
        # card time = video time + offset: skip that much of the card, or delay
        # it when the card started after OBS. apad + -shortest ends it with the video.
        if awk -v o="$offset" 'BEGIN{exit !(o >= 0)}'; then
            card_in=(-ss "$offset" "${card_in[@]}"); afilt="apad"
        else
            afilt="adelay=$(awk -v o="$offset" 'BEGIN{printf "%d", -o*1000}'):all=1,apad"
        fi
        extra_in=("${card_in[@]}")
        # -map_chapters 0: ffmpeg reads the card's cue marks as chapters, in card
        # time, and would otherwise write them into the .mp4 as a data track.
        audio=(-filter_complex "[1:a:0]${afilt}[a]" -map "[a]" -shortest -map_chapters 0)
        source="card stereo mix (offset ${offset} s)"
    elif [ "${n_tracks:-0}" -ge 4 ]; then
        audio=(-map 0:a:0); source="OBS Track 1 (master mix)"
    elif [ "${n_tracks:-0}" -ge 2 ]; then
        audio=(-filter_complex "[0:a:0]aformat=channel_layouts=mono[l];[0:a:1]aformat=channel_layouts=mono[r];[l][r]join=inputs=2:channel_layout=stereo[a]" -map "[a]")
        source="legacy fold: you left, caller right"
    else
        audio=(-map "0:a:0?"); source="OBS Track 1"
    fi
    echo "  → Audio: $source"
    # Render beside the old file and swap on success, so a failed re-render
    # never costs the .mp4 that was already there.
    tmp_out="$rec_dir/.${filename}.rendering.mp4"
    dur=$(ffprobe -v error -show_entries format=duration -of csv=p=0 "$input_file" 2>/dev/null)
    echo "  [$(date +%H:%M:%S)] encoding $(fmt_secs "${dur%.*}") of video"
    t0=$(date +%s)
    ffmpeg -i "$input_file" "${extra_in[@]}" \
        -map 0:v:0 "${audio[@]}" \
        -c:v libx265 -crf 24 -preset medium -tag:v hvc1 \
        -c:a aac -b:a 160k \
        -movflags +faststart \
        "$tmp_out" -y -loglevel error -nostats -progress pipe:1 < /dev/null \
        | encode_progress "$dur"
    status=${PIPESTATUS[0]}
    echo "  [$(date +%H:%M:%S)] ffmpeg exited after $(fmt_secs $(( $(date +%s) - t0 )))"

    if [ "$status" -eq 0 ] && [ -s "$tmp_out" ] && mv -f "$tmp_out" "$out"; then
        in_size=$(du -h "$input_file" | cut -f1)
        out_size=$(du -h "$out" | cut -f1)
        echo "  ✓ Rendered → $out  ($in_size → $out_size)"
    else
        rm -f "$tmp_out"
        echo "  ✗ ffmpeg failed for $filename" >&2
    fi
done

echo ""
echo "Done. Each playable .mp4 is in its recording folder: $INPUT_DIR/<name>/<name>.mp4"
