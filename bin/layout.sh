# Sourced by ripa, ripv and ripo so all three agree on where a recording's
# outputs live. Outputs always go in <dir>/<name>/<name>.*; only <name> varies.
#
# Call-folder layout (2026-12-07 on): <day YYYY-MM-DD>/<call-name>/<obs>.mkv,
# with the P4next take beside it. The outputs are named after the call folder,
# so <call-name>/<call-name>/<call-name>.txt, and the notes page lands beside the
# folder as <day>/<call-name>.html. Everything else (a day folder of loose .mkv
# files, an older dated call folder like 2026-10-20-ojus-interview/, or a call
# folder holding two recordings because OBS restarted) keeps the .mkv's own stem.
#
# The check reads the recording's real path, so ripo's staging symlink still
# names its outputs after the call folder the .mkv actually sits in.

rec_name() {  # $1 recording path -> prints the output name
    local stem real dir call day n
    stem=$(basename "$1"); stem="${stem%.*}"
    real=$(realpath "$1" 2>/dev/null || printf '%s' "$1")
    dir=$(dirname "$real"); call=$(basename "$dir"); day=$(basename "$(dirname "$dir")")
    if [[ "$day" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]] && [[ ! "$call" =~ ^[0-9] ]] \
        && [[ "$real" == *.mkv ]]; then
        n=$(find "$dir" -maxdepth 1 -name '*.mkv' | grep -c '')
        if [ "$n" -eq 1 ]; then printf '%s' "$call"; return; fi
    fi
    printf '%s' "$stem"
}
