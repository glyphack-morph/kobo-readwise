#!/usr/bin/env bash
# Runs one scenario inside the real KOReader (off screen) and prints its JSON
# result. Exit code: the scenario's (0 passed, 1 failed check, 2 Lua error,
# 3 scenario timeout), 124 when the hard timeout killed KOReader, 4 when no
# result was written, 5 for a bench problem.
#
#   bench/run.sh [options] bench/scenarios/<name>.lua
#     --home DIR      reuse this run folder (KOReader settings, books, plugin
#                     data persist between runs: a "restart" of KOReader)
#     --fixture NAME  start the stand-in server with fixtures/NAME.json
#     --no-server     do not start the stand-in, whatever the scenario says
#     --timeout SEC   hard timeout (default: scenario's, else 180)
#     --screen WxH    screen size (default 1264x1680, a Kobo Libra Colour)
#     --x11           use the X server on $DISPLAY (default :99) instead of
#                     SDL's offscreen driver
#     --quiet         print only the result, not where things are
#     --plugin DIR    test this koboreadwise.koplugin folder (for example an
#                     unzipped release) instead of the source next to bench/
#     --also DIR      load this other plugin folder too (may be repeated)
#
# A scenario asks for things in comment lines anywhere in it:
#   -- bench: server=basic        start the stand-in with fixtures/basic.json
#   -- bench: timeout=120
#   -- bench: also=ereader-dashboard   the plugin setup.sh put in work/also/
set -uo pipefail

# The real path, as on a Kobo: reached through a link, KOReader would keep two
# notes about one book (one per path), and Reset would not be offered.
BENCH="$(cd "$(dirname "$0")" && pwd -P)"
PROJECT="$(dirname "$BENCH")"
APP="$BENCH/koreader/lib/koreader"
PLUGIN="$PROJECT/koboreadwise.koplugin"

HOME_DIR="" FIXTURE="" NO_SERVER=0 TIMEOUT="" SCREEN="1264x1680" X11=0 QUIET=0 ALSO=()
while [ $# -gt 0 ]; do
    case "$1" in
        --home) HOME_DIR="$2"; shift 2 ;;
        --fixture) FIXTURE="$2"; shift 2 ;;
        --no-server) NO_SERVER=1; shift ;;
        --timeout) TIMEOUT="$2"; shift 2 ;;
        --screen) SCREEN="$2"; shift 2 ;;
        --x11) X11=1; shift ;;
        --quiet) QUIET=1; shift ;;
        --plugin) PLUGIN="$(realpath "$2")"; shift 2 ;;
        --also) ALSO+=("$(realpath "$2")"); shift 2 ;;
        -h|--help) sed -n '2,24p' "$0"; exit 0 ;;
        -*) echo "run: unknown option $1" >&2; exit 5 ;;
        *) break ;;
    esac
done
[ $# -eq 1 ] || { echo "usage: bench/run.sh [options] <scenario.lua>" >&2; exit 5; }
SCENARIO="$(realpath "$1")"
[ -f "$SCENARIO" ] || { echo "run: no such scenario: $1" >&2; exit 5; }
[ -x "$APP/luajit" ] || { echo "run: KOReader missing; run bench/setup.sh first" >&2; exit 5; }
[ -s "$BENCH/work/tls/ca.pem" ] || { echo "run: TLS files missing; run bench/setup.sh first" >&2; exit 5; }

# What the scenario asks for.
directive() { grep -oE -- "^-- bench:.*\b$1=[^ ]+" "$SCENARIO" | head -1 | sed -E "s/.*\b$1=([^ ]+).*/\1/"; }
[ -n "$FIXTURE" ] || FIXTURE="$(directive server)"
[ -n "$TIMEOUT" ] || TIMEOUT="$(directive timeout)"
[ -n "$TIMEOUT" ] || TIMEOUT=180
[ "$NO_SERVER" = 1 ] && FIXTURE=""
NEEDS="$(directive also)"
[ -z "$NEEDS" ] || ALSO+=("$BENCH/work/also/$NEEDS.koplugin")
for DIR in "${ALSO[@]}"; do
    [ -f "$DIR/main.lua" ] || { echo "run: no plugin in $DIR; run bench/setup.sh first" >&2; exit 5; }
done

NAME="$(basename "$SCENARIO" .lua)"
if [ -n "$HOME_DIR" ]; then
    RUN="$(mkdir -p "$HOME_DIR" && cd "$HOME_DIR" && pwd -P)"
else
    RUN="$BENCH/work/runs/$NAME-$(date +%Y%m%d-%H%M%S)-$$"
fi
mkdir -p "$RUN/home" "$RUN/ko/plugins" "$RUN/docs" "$RUN/out"
rm -f "$RUN/out/result.json"

# KOReader settings for a quiet start: no quickstart guide, file manager
# in the books folder, 300 dpi like the Kobo. Kept when the run folder is reused.
if [ ! -f "$RUN/ko/settings.reader.lua" ]; then
    cat > "$RUN/ko/settings.reader.lua" <<EOF
-- written by bench/run.sh
return {
    ["quickstart_shown_version"] = 999999999999,
    ["start_with"] = "filemanager",
    ["home_dir"] = "$RUN/docs",
    ["lastdir"] = "$RUN/docs",
    ["screen_dpi"] = 300,
    ["color_rendering"] = true,
}
EOF
fi
# The plugins are linked into this KOReader's user plugins folder.
ln -sfn "$PLUGIN" "$RUN/ko/plugins/koboreadwise.koplugin"
ln -sfn "$BENCH/benchdriver.koplugin" "$RUN/ko/plugins/benchdriver.koplugin"
for DIR in "${ALSO[@]}"; do
    ln -sfn "$DIR" "$RUN/ko/plugins/$(basename "$DIR")"
done

MOCK_PID="" KO_PID=""
cleanup() {
    if [ -n "$KO_PID" ] && kill -0 "$KO_PID" 2>/dev/null; then
        kill -TERM -- "-$KO_PID" 2>/dev/null; sleep 1; kill -KILL -- "-$KO_PID" 2>/dev/null
    fi
    if [ -n "$MOCK_PID" ] && kill -0 "$MOCK_PID" 2>/dev/null; then
        kill "$MOCK_PID" 2>/dev/null; wait "$MOCK_PID" 2>/dev/null
    fi
}
trap cleanup EXIT
trap 'exit 130' INT TERM

SERVER_ENV=()
if [ -n "$FIXTURE" ]; then
    rm -f "$RUN/out/server.json"
    python3 -I "$BENCH/mock_readwise.py" --fixture "$FIXTURE" --ready-file "$RUN/out/server.json" \
        > "$RUN/out/server.log" 2>&1 &
    MOCK_PID=$!
    for _ in $(seq 100); do [ -s "$RUN/out/server.json" ] && break; sleep 0.1; done
    [ -s "$RUN/out/server.json" ] || { echo "run: the stand-in did not start:" >&2; cat "$RUN/out/server.log" >&2; exit 5; }
    API_URL="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["api_url"])' "$RUN/out/server.json")"
    CONTROL_URL="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["control_url"])' "$RUN/out/server.json")"
    SERVER_ENV=(BENCH_SERVER_URL="$API_URL" BENCH_CONTROL_URL="$CONTROL_URL")
fi

VIDEO=offscreen
[ "$X11" = 1 ] && VIDEO=x11
W="${SCREEN%x*}" H="${SCREEN#*x}"
[ "$QUIET" = 1 ] || echo "run: $NAME in $RUN (server: ${FIXTURE:-none}, timeout ${TIMEOUT}s)" >&2

# KOReader with a clean environment: its own HOME and settings folder, never
# the user's. setsid makes it a process group we can kill as a whole.
(
    cd "$APP" || exit 5
    exec setsid env -i \
        PATH=/usr/local/bin:/usr/bin:/bin \
        HOME="$RUN/home" KO_HOME="$RUN/ko" XDG_DOCUMENTS_DIR="$RUN/docs" \
        LC_ALL=C.UTF-8 LANG=C.UTF-8 \
        DISPLAY="${DISPLAY:-:99}" SDL_VIDEODRIVER="$VIDEO" SDL_AUDIODRIVER=dummy \
        EMULATE_READER_W="$W" EMULATE_READER_H="$H" \
        BENCH_SCENARIO="$SCENARIO" BENCH_RESULT="$RUN/out/result.json" BENCH_OUT="$RUN/out" \
        BENCH_DOCS="$RUN/docs" BENCH_DIR="$BENCH" BENCH_PLUGIN_DIR="$PLUGIN" \
        BENCH_CA_FILE="$BENCH/work/tls/ca.pem" BENCH_TIMEOUT="$((TIMEOUT > 15 ? TIMEOUT - 10 : (TIMEOUT > 4 ? TIMEOUT - 3 : 1)))" \
        "${SERVER_ENV[@]}" \
        timeout -k 5 "$TIMEOUT" ./luajit reader.lua
) > "$RUN/out/koreader.log" 2>&1 &
KO_PID=$!
wait "$KO_PID"
KO_EXIT=$?
KO_PID_DONE="$KO_PID"
# Anything left in KOReader's process group goes.
kill -KILL -- "-$KO_PID_DONE" 2>/dev/null
KO_PID=""

if [ -s "$RUN/out/result.json" ]; then
    cat "$RUN/out/result.json"
    CODE="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1], encoding="utf-8", errors="replace")).get("exit_code") or 0)' "$RUN/out/result.json" 2>/dev/null)"
    [ -n "$CODE" ] || { echo "run: result.json is not valid JSON" >&2; CODE=4; }
else
    echo "run: no result (KOReader exit $KO_EXIT). Last lines of $RUN/out/koreader.log:" >&2
    tail -30 "$RUN/out/koreader.log" >&2
    if [ "$KO_EXIT" = 124 ] || [ "$KO_EXIT" = 137 ]; then CODE=124; else CODE=4; fi
fi
[ "$QUIET" = 1 ] || echo "run: exit $CODE; log $RUN/out/koreader.log" >&2
exit "$CODE"
