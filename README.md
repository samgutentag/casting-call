# casting-call

Turn call recordings into transcripts that know who said what, and how they said it.

I record my calls two ways at once. OBS writes a single `.mkv`: a master mix on Track 1,
my mic on Track 2, system audio (everything that isn't my mic or a marker: Chrome/Meet,
Slack, Zoom, Roam) on Track 3, and in-call markers on Track 4, plus the Meet window on
screen. The Zoom PodTrak P4next records the same channels to its microSD card as a
backup. Recordings from before 2026-10-08 have three tracks (mic, far side, markers)
and no master; `ripa` and `ripv` handle both.
This repo is everything that happens after the call ends. It started as "split the
tracks and run Whisper" and has grown into three capabilities that cover each way a
recording can be useful (or broken).

**New here or coming back cold?** Read the [user guide](docs/user-guide.html) in a
browser. Setting the rig up on a new machine is the [setup guide](docs/setup-guide.html).
The user guide is written to be read with zero prior knowledge, covers every command and
constant, and has animated diagrams of the three core mechanisms.

## One folder per call

Since 2026-12-07 every call gets its own folder, inside a day folder, inside an ISO
week folder. Drop the OBS `.mkv` and the P4next take folder (unrenamed is fine) into it,
name the folder after the meeting, and run `ripa` on it:

```
call_logs/2026-w49/2026-12-04/
  event-triage/                          <- you make this; name it after the meeting
    2026-12-04 11-03-03.mkv              <- OBS, as recorded
    261204_110245/                       <- P4next take, as pulled by ripcard (optional)
    event-triage/                        <- ripa writes this, named after the folder
      event-triage.txt  event-triage.mp3  markers/  markers.json  align.json  parts/
      event-triage.mp4                   <- ripv (or ripo overnight)
  event-triage.html                      <- the notes page (/process-transcript)
  event-triage-summary.json
```

Outputs are named after the call folder, not the OBS timestamp, and the notes page
sits beside the folder so the day folder reads as a list of meetings. The rule lives
in `bin/layout.sh` (for `ripa`, `ripv` and `ripo`) and
`casting_call.discover.page_path` (for the skill). A day folder of loose `.mkv` files,
an older dated call folder like `2026-10-20-ojus-interview/`, or a call folder that ends
up with two recordings (OBS restarted) keeps the old naming: `<stem>/<stem>.txt` and
`<stem>-call.html` next to the transcript.

The whole loop:

1. Record with OBS and the P4next running. Press pad A once right after starting both,
   so the card can be lined up with the video.
2. After the call: `ripcard` to pull the card take, then make the call folder and move
   the `.mkv` and the take folder into it.
3. `ripa <call folder>`, or leave it for `ripo` overnight.
4. `/process-transcript <call folder>` in Claude Code writes the notes page.
5. `python3 skills/process-transcript/browse.py` rebuilds the top `index.html`, the
   week pages and any missing day pages, so everything is one click from the index.

How the pieces connect, and how long each step takes as a waterfall chart:
[docs/pipeline.html](docs/pipeline.html).

`ripo` moves each `.mkv` to the Trash once its transcript, mp3 and a full-length mp4
exist. Text, frames and the mp4 stay.

## Where the audio comes from

Each piece of the transcript has a first choice and a fallback. A missing source drops
to the next one; nothing has to be set by hand.

| Piece | First choice | If that is missing or drops out | Last resort |
|---|---|---|---|
| Your words | OBS Track 2 | P4next `MIC1` fills the gap | none: the line is missing |
| The far side | OBS Track 3 | P4next `USB` fills the gap | Meet captions on screen, for gaps of a minute or more |
| Who is talking | Deepgram diarization, named from Meet caption labels | | `[Caller]` |
| Markers | OBS Track 4 | P4next `SOUND_PAD` rebuilds a silent track | none: the call is summarized without presses |
| Watch copy soundtrack | P4next stereo mix, once lined up | OBS master mix (Track 1) | |

Two whole-recorder cases:

- **No P4next take** (traveling, card full, forgot to pull it): `ripa` runs on the OBS
  tracks alone, with the Meet caption backup still on. This is how every recording
  before 2026-11-14 was made. Nothing about the call is lost unless OBS itself dropped
  audio, and then only the captions can stand in.
- **No OBS recording** (crashed, would not open): the card take alone becomes an
  audio-only call, with screenshots standing in for video. See
  [Audio-only calls](#audio-only-calls-obs-down).

A card take is only used if it sits in the call folder (or the day folder for the
older layout). The mounted card and the `ripcard` inbox are never read.

## The three capabilities

**1. Transcribe** (`ripa`). Separate the audio tracks, transcribe each with Deepgram
nova-3 (whisper-cpp on this Mac when there is no key or a request fails), and merge by
timestamp into `[h:mm:ss] [You] / [Caller]` lines. The far side is diarized, so Deepgram
splits it into speakers. When the recording has video of a Meet call, `ripa` then reads
Meet's caption speaker names (no roster) and names each Deepgram speaker whose caption
words clearly belong to one person, e.g. `[Corey Weathers]`. Two voices under one Meet
participant (a voice demo, a shared room) come out as `[Ed Charbeneau (second voice)]`.
The transcript's `# transcript you:` / `# transcript caller:` header lines say which
engine ran for each track.
Unsure lines stay `Caller`. The unnamed transcript is kept in `parts/pre-names.txt`, the
names and every line's votes in `parts/speaker-names.json`. Any label other than `You`
or `MARKER` is the far side.

**2. Attribute speakers** (`rips`). Meet's on-screen captions already say who is
speaking. Sample the video, OCR the caption band, fuzzy-match names against your local
roster, build a speaker timeline, and rewrite `Caller` lines with real names. Includes
an interactive review step for names it will not guess at.

**3. Recover from a dead channel.** When the far-end audio never made it to disk (it
happens; ask me how I know, twice), the captions burned into the video are the words.
`ripa` does this on its own for Google Meet: any far-side silence of a minute or more
gets its captions read, and if they show someone else talking, their words are spliced
into the transcript as `[Caller]` lines (original kept in `parts/pre-caption-splice.txt`).
It finds the caption panel by Meet's red end-call button, so the window can move
mid-call. Captions are only a backup; a call with working audio never touches them.
`ripcap` still stitches a whole recording from captions by hand, given a fixed region.

## Markers

One button, one marker. Pad A on the Zoom PodTrak P4next plays a short clip that says
"marker" onto the P4next's sound pads channel, which OBS records as Track 4. Press it
whenever a moment matters and it shows up in the transcript as `[0:12:34] [MARKER] marker`.
Nobody on the call hears it, and there is no syncing step, because all the tracks share
one clock.

| Button | Type | Press it when |
|---|---|---|
| P4next pad A | `marker` | anything on the call is worth coming back to |

For every press, `ripa` also saves:

- a full-resolution PNG of the screen at that instant, `<name>/markers/marker-HHMMSS.png`,
  taken from the `.mkv` before `ripo` trashes it
- a row in `<name>/markers.json` with the press time, type and frame path

The process-transcript skill reads those to summarize the conversation around each press
(`casting_call.digest` gives `marker` presses a 90 second window either side) and to show
the screen grab next to it.

Pad presses are found by silence detection alone; Whisper is not involved. Two presses
within 1.5 seconds count as one, and clicks shorter than 0.15 seconds are ignored.

### Older recordings

Calls recorded before 2026-11-14 used seven Stream Deck keys (`topic`, `action-me`,
`action-them`, `important`, `question`, `quote`, `video`), each a spoken clip that Whisper
identifies. `ripa` still reads them: it transcribes the first three presses, and any
Stream Deck phrase there switches the whole track to the old seven-type parsing.
`MARKER_MODE=single` or `MARKER_MODE=legacy` forces one or the other.

Clip generation and P4next pad setup are in the [setup guide](docs/setup-guide.html).

## Commands

| Alias | Script | Does |
|---|---|---|
| `ripa` | `extract_audio_stereo.sh` | extract + transcribe + patch far-side dropouts from Meet captions + auto-relabel if a timeline exists. `MARKER_TRACK=<n>` reads markers from track n for a misrouted recording; `MARKER_MODE=single\|legacy` forces the marker rig; `CAPTION_BACKUP=0` skips the caption check; `CAPTION_NAMES=0` skips naming the far side from caption names |
| `rips` | `extract_speakers.sh` | caption OCR → speaker timeline → relabel transcript |
| `ripcap` | `stitch_captions.sh` | captions → full transcript (dead-channel fallback) |
| `ripv` | `convert_video.sh` | re-encode to a smaller H.265 playable copy, audio is the master mix (legacy files: you=L / caller=R) |
| `ripo` | `overnight_rip.sh` | every `.mkv` under `~/Desktop/call_logs` that needs it: `ripa`, then `ripv`, then the `.mkv` to the Trash once mp3, txt and a full-length mp4 exist. `DRY_RUN=1` reports the plan and changes nothing |
| `ripcard` | `pull_card.sh` | with the P4next in USB File Transfer: copy new card takes to `~/Desktop/P4next-takes/` (`CARD_INBOX` overrides), skip silent MIC2-4, eject, then tell you to exit File Transfer |

The aliases live in my gutils shell config, not here. Every script works without them:
`bash bin/<script>.sh ...` from the repo root.

`ripa` runs its slow steps side by side: the three loudness-normalized tracks are
extracted by three ffmpeg processes at once, both tracks go to Deepgram at once, and
Meet caption frames are read in the background from the start. The caption read first
checks 40 frames spread over the call for Meet and skips the full read when Meet was
never on screen (a Roam or Zoom call). It ends with a table of step times and
the `/process-transcript` command to run next.

Styling is optional. With [gum](https://github.com/charmbracelet/gum) on the PATH and
`rich` importable (`pip install --break-system-packages rich`), `ripa` and `ripcard`
draw spinners, live status, progress bars and a summary table. Without them, or with
`RIPA_PLAIN=1`, they print plain text. `RIPA_PYTHON` picks the python3 for the helper
modules (a venv with rich, for example).

## P4next card takes

The P4next writes every channel to its microSD card as a backup of the OBS recording.
After a call: USB File Transfer on the P4next, `ripcard`, then exit File Transfer as soon
as it says so (in that mode the Mac hears no computer audio). File Transfer copies at
about 5 MB/s, so an hour-long take (about 3.7 GB) takes around 12 minutes; a USB-C microSD
card reader is much faster, and `ripcard` reads the card the same way there
(`CARD_VOLUME=/Volumes/<name>` if it mounts under another name). `ripcard` skips every take
listed in `~/Desktop/P4next-takes/.pulled`; a take missing from that list is copied again. Move the call's take
folder from `~/Desktop/P4next-takes/` into its call folder, next to the `.mkv`. No
renaming needed: an unrenamed `yymmdd_hhmmss/` take is paired with the recording that
starts within 10 minutes of it. (Renaming it to `<name>.card/` still works and skips the
time match.)

`ripa` reads the take where it sits, lines it up with the video from the pad presses
(`align.json`), fills any OBS dropout from it, writes a health line per track to
`parts/health.txt`, and `ripv` uses its stereo mix as the watch-video soundtrack. Press
pad A once right after starting both recorders. `ripo` links the take into its staging
folder too, so an overnight run gets the same backup.

## Audio-only calls (OBS down)

When OBS crashes or will not open, the P4next card still has the call. Copy the take's
files (at least `_MIC1.wav`, `_USB.wav`, `_SOUND_PAD.wav`; the stereo `<take>.wav` is
optional, MIC2 to MIC4 are ignored) into a call folder in the day folder, and drop the
call's screenshots in beside them:

```
call_logs/2026-w47/2026-11-20/
  2026-11-20-email-lifecycle/        <- rename before ripa; outputs are named after it
    261120_103044_MIC1.wav  261120_103044_USB.wav  261120_103044_SOUND_PAD.wav
    Screenshot 2026-11-20 at 10.41.07 AM.png ...
```

`ripa <day>` transcribes any folder holding a card take that no `.mkv` claims, with
no video: no caption names (the far side stays `[Caller]`), pad presses still become
markers, and each screenshot is placed on the call by its capture time (file name,
then EXIF, then file time). A screenshot within 60 s of a press becomes that press's
frame; the rest show up as their own marked moments. A take still copying is skipped
with a note; rerun once the copy finishes. Added screenshots later? Rerun only that
step: `python3 -m casting_call.shots <call_dir> <call_dir>/<name>.txt`. The P4next
clock is set by hand, so if screenshots land off, `CARD_CLOCK_OFFSET=<seconds the
P4next runs behind the Mac>` corrects it.

## Typical session

```bash
# ...record the call with OBS and the P4next, press pad A once...
ripcard                                            # pull the card take
mkdir ~/Desktop/call_logs/2026-w49/2026-12-04/event-triage
# move the .mkv and the take folder in, then:
ripa ~/Desktop/call_logs/2026-w49/2026-12-04/event-triage
# in Claude Code: /process-transcript <that folder>, then rebuild the browse pages:
python3 ~/Developer/casting-call/skills/process-transcript/browse.py
# only if you want roster-matched names instead of Meet caption names:
rips recording.mkv --region 120,1850,900,180 \
     --transcript recording/recording.txt          # put real names on the Caller lines
```

When the far-side audio drops on a Meet call, `ripa` patches it from the captions by
itself. For anything else (another app, or rebuilding a whole call from captions):

```bash
ripcap recording.mkv --region 120,1850,900,180     # words, from the captions
```

## Setup

```bash
brew install tesseract ffmpeg whisper-cpp
pip install --break-system-packages pillow numpy pytesseract pytest
```

Deepgram key: put `DEEPGRAM_API_KEY=...` in `.env` at the repo root (gitignored), or
export it. Without one, `ripa` uses whisper.

Whisper model, the fallback (`ripa` defaults to `ggml-large-v3.bin`; the error message tells you
which to fetch if it is missing):

```bash
mkdir -p ~/whisper-models
curl -o ~/whisper-models/ggml-large-v3.bin -L \
  'https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-large-v3.bin?download=true'
```

Roster (your real names stay local; the file is gitignored):

```bash
cp speakers_roster.example.json speakers_roster.json
# edit: set "self" to your name, list the people you call
```

The `/process-transcript` Claude Code skill lives in this repo. Link it once per machine:

```bash
ln -sfn ~/Developer/casting-call/skills/process-transcript ~/.claude/skills/process-transcript
```

## Repo shape

```
bin/               shell entry points (thin; the logic lives in the package)
  layout.sh        output naming shared by ripa, ripv and ripo
casting_call/      the Python package
  sample/locate/read/roster/timeline/transcript/review/coverage   speaker layer
  stitch.py        rolling-caption stitcher + CLI
  markers.py       marker-track phrases folded into the transcript
  digest.py        marker presses grouped into a per-call digest (JSON)
  discover.py      finds call transcripts and decides where each notes page goes
  card.py fill.py align.py   P4next take pairing, dropout fill, alignment
  tests/           pytest suite (fast, no fixtures on disk)
skills/process-transcript/   the /process-transcript skill (SKILL.md, render.py, report templates,
                             browse.py for the index, week and day pages)
docs/user-guide.html   the real documentation; start there
docs/setup-guide.html  building the OBS + P4next rig on a new machine, wiring included
docs/pipeline.html     how the pieces connect, and where the time goes
docs/superpowers/      dated design specs and plans (historical record)
```

Transcription uploads each track to Deepgram, every request with `mip_opt_out=true` so
the audio stays out of Deepgram's Model Improvement Program. `TRANSCRIBER=whisper ripa`
keeps the whole run on this Mac. Everything else runs locally, and anything the tool
cannot confidently attribute stays labeled `Caller` rather than being guessed.
