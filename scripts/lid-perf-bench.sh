#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
BASELINE="$ROOT_DIR/.validation/lid-perf-baseline.json"
RUN_DIR="$ROOT_DIR/.validation/runs/lid-perf-$(date -u +%Y%m%dT%H%M%SZ)"
RAW_LOG="$RUN_DIR/lid-perf-signposts.log"
RESULT_JSON="$RUN_DIR/lid-perf-results.json"
SKIP_UAT=0
INPUT_LOG=""
APP_LOG="${HOME}/Library/Logs/EnviousWispr/app.log"
APP_BUNDLE_ID="com.enviouswispr.app.dev"
DEV_APP_PATH="$ROOT_DIR/build/EnviousWispr Local.app"
DEV_APP_BINARY="$DEV_APP_PATH/Contents/MacOS/EnviousWispr"
# #1543: audio capture moved in-process. #1908: the ASR (transcription) engine did too,
# so no XPC helper remains at all.
LOG_PIPE="$RUN_DIR/lid-perf-signposts.pipe"
TAIL_PID=""
GREP_PID=""

usage() {
  cat <<'USAGE'
Usage: scripts/lid-perf-bench.sh [--baseline PATH] [--log-file PATH] [--app-log PATH] [--skip-uat]

Verifies the debug target, drives the 10-clip LID corpus through wispr_eyes,
captures lid_perf_signpost lines from the debug app log, then compares metrics
to baseline.
Agent sessions must claim the shared development app before a live run.
USAGE
}

cleanup_log_capture() {
  if [[ -n "$GREP_PID" ]]; then
    kill "$GREP_PID" >/dev/null 2>&1 || true
    wait "$GREP_PID" 2>/dev/null || true
    GREP_PID=""
  fi
  if [[ -n "$TAIL_PID" ]]; then
    kill "$TAIL_PID" >/dev/null 2>&1 || true
    wait "$TAIL_PID" 2>/dev/null || true
    TAIL_PID=""
  fi
  rm -f "$LOG_PIPE"
}

enable_app_file_logging() {
  if [[ ! -d "$DEV_APP_PATH" ]]; then
    echo "debug app bundle not found at $DEV_APP_PATH" >&2
    echo "Build and launch the debug dev app first, then rerun this script." >&2
    exit 2
  fi

  if [[ ! -x "$DEV_APP_BINARY" ]]; then
    echo "dev app bundle executable missing at $DEV_APP_PATH." >&2
    echo "Run scripts/build-dev-app.sh first, then rerun this script." >&2
    exit 2
  fi

  # #913 PR4: the dev bundle is built by the Tuist/Xcode engine (scripts/build-dev-app.sh),
  # which compiles the DEBUG-flagged `Dev` configuration so AppLogger file logging is
  # available. Verify it is the `.dev` bundle, and that no source file is newer than the
  # built binary (the freshness signal — replaces the old comparison against a separate
  # `swift build -c debug` output, which no longer exists post-migration).
  ACTUAL_ID="$(plutil -extract CFBundleIdentifier raw "$DEV_APP_PATH/Contents/Info.plist" 2>/dev/null || true)"
  if [[ "$ACTUAL_ID" != "$APP_BUNDLE_ID" ]]; then
    echo "lid-perf-bench needs the .dev bundle ($APP_BUNDLE_ID); found '${ACTUAL_ID:-unknown}' at $DEV_APP_PATH." >&2
    echo "Run scripts/build-dev-app.sh to build + launch the DEBUG-compiled Dev bundle, then rerun." >&2
    exit 2
  fi

  # Freshness inputs = app/XPC sources + resources (swift/entitlements/plist) AND
  # the build-config manifests (Project.swift / Tuist.swift / Package*), since a
  # change to any of those after the last build-dev-app.sh produces a stale bundle.
  STALE_INPUT="$(
    {
      find "$ROOT_DIR/Sources" -type f \
        \( -name '*.swift' -o -name '*.entitlements' -o -name '*.plist' \) \
        -newer "$DEV_APP_BINARY" -print -quit 2>/dev/null
      for f in Project.swift Tuist.swift Workspace.swift Package.swift Package.resolved; do
        [[ -e "$ROOT_DIR/$f" && "$ROOT_DIR/$f" -nt "$DEV_APP_BINARY" ]] && echo "$ROOT_DIR/$f"
      done
    } | head -1
  )"
  if [[ -n "$STALE_INPUT" ]]; then
    echo "dev app bundle is older than a build input (e.g. $STALE_INPUT)." >&2
    echo "Run scripts/build-dev-app.sh to rebuild the dev bundle, then rerun this script." >&2
    exit 2
  fi

  # Enumerate from the process table, then use AppKit to quit the verified PID.
  python3 - "$ROOT_DIR/Tests/RuntimeUAT" "$APP_BUNDLE_ID" "$DEV_APP_PATH" "$DEV_APP_BINARY" <<'PYQUIT'
import subprocess
import sys
import time
from pathlib import Path

from AppKit import NSRunningApplication
from Foundation import NSDate, NSRunLoop

uat_tools, bundle_id, bundle_path, binary = sys.argv[1:]
sys.path.insert(0, uat_tools)
from dev_control import Boundaries, CliError, require_mutation_ownership

boundaries = Boundaries()
expected = Path(binary)
try:
    require_mutation_ownership(boundaries)
except CliError as error:
    print(str(error), file=sys.stderr)
    sys.exit(error.exit_status)

if expected.resolve() != expected:
    sys.exit("The development app path leaves its worktree. No quit requested.")

instances = boundaries.instances()
if len(instances) > 1:
    sys.exit("More than one EnviousWispr process is running. No quit requested.")
if instances:
    pid, executable = next(iter(instances.items()))
    if Path(executable).resolve() != expected:
        sys.exit("A different EnviousWispr build is running. No quit requested.")
    app = NSRunningApplication.runningApplicationWithProcessIdentifier_(int(pid))
    url = app.executableURL() if app is not None else None
    path = url.path() if url is not None else None
    if not path or Path(path).resolve() != expected:
        sys.exit("Could not verify the running development app in AppKit.")
    if not app.terminate():
        sys.exit("Could not send Quit to this worktree's development app.")
    deadline = time.monotonic() + 10
    while not app.isTerminated() and time.monotonic() < deadline:
        NSRunLoop.currentRunLoop().runUntilDate_(NSDate.dateWithTimeIntervalSinceNow_(0.1))
    if not app.isTerminated():
        sys.exit("This worktree's development app did not quit.")

if boundaries.instances():
    sys.exit("An EnviousWispr process is still running. No launch requested.")

for key, value_type, value in [
    ("isDebugModeEnabled", "-bool", "true"),
    ("debugLogLevel", "-string", "info"),
]:
    subprocess.run(["defaults", "write", bundle_id, key, value_type, value], check=True)
subprocess.run(["open", bundle_path], check=True)
deadline = time.monotonic() + 10
while time.monotonic() < deadline:
    instances = boundaries.instances()
    if instances:
        if len(instances) != 1 or Path(next(iter(instances.values()))).resolve() != expected:
            sys.exit("Another EnviousWispr process appeared during launch. Benchmark stopped.")
        pid = int(next(iter(instances)))
        app = NSRunningApplication.runningApplicationWithProcessIdentifier_(pid)
        if app is not None and app.isFinishedLaunching():
            break
    NSRunLoop.currentRunLoop().runUntilDate_(NSDate.dateWithTimeIntervalSinceNow_(0.1))
else:
    sys.exit("This worktree's development app did not launch.")
PYQUIT
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --baseline)
      BASELINE="$2"
      shift 2
      ;;
    --log-file)
      INPUT_LOG="$2"
      shift 2
      ;;
    --app-log)
      APP_LOG="$2"
      shift 2
      ;;
    --skip-uat)
      SKIP_UAT=1
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "unknown argument: $1" >&2
      usage >&2
      exit 2
      ;;
  esac
done

mkdir -p "$RUN_DIR"
cd "$ROOT_DIR"

echo "==> Verifying debug target"
swift build -c debug

if [[ -n "$INPUT_LOG" ]]; then
  cp "$INPUT_LOG" "$RAW_LOG"
elif [[ "$SKIP_UAT" -eq 1 ]]; then
  echo "--skip-uat requires --log-file" >&2
  exit 2
else
  enable_app_file_logging

  echo "==> Capturing signpost logs"
  mkdir -p "$(dirname "$APP_LOG")"
  touch "$APP_LOG"
  : > "$RAW_LOG"
  rm -f "$LOG_PIPE"
  mkfifo "$LOG_PIPE"
  tail -n 0 -F "$APP_LOG" > "$LOG_PIPE" &
  TAIL_PID=$!
  grep --line-buffered 'lid_perf_signpost' < "$LOG_PIPE" > "$RAW_LOG" &
  GREP_PID=$!
  trap cleanup_log_capture EXIT
  sleep 1

  echo "==> Running 10-clip corpus through wispr_eyes (Mac voice for English, Azure for the rest)"
  RUN_DIR="$RUN_DIR" python3 - <<'PY'
import os
import sys
from pathlib import Path

root = Path.cwd()
sys.path.insert(0, str(root / "Tests" / "RuntimeUAT"))
sys.path.insert(0, str(root / "scripts/eval"))
from tts_corpus import synth
import wispr_eyes
from dev_control import Boundaries

expected = root / "build/EnviousWispr Local.app/Contents/MacOS/EnviousWispr"
boundaries = Boundaries()
find_app_pid = wispr_eyes.find_app_pid

def find_benchmark_app(app_name):
    if app_name != "EnviousWispr":
        return find_app_pid(app_name)
    if expected.resolve() != expected:
        raise SystemExit("The development app path leaves its worktree.")
    instances = boundaries.instances()
    if len(instances) != 1:
        raise SystemExit("Expected this worktree's EnviousWispr as the sole running instance.")
    pid, executable = next(iter(instances.items()))
    if Path(executable).resolve() != expected:
        raise SystemExit("A different EnviousWispr build is running.")
    return int(pid)

wispr_eyes.find_app_pid = find_benchmark_app

corpus = [
    ("short", "en", "pick up Emma", "Emma"),
    ("short", "es", "llego tarde", "tarde"),
    ("short", "ja", "kaigi made matte", "kaigi"),
    ("short", "hi", "ghar jaldi aao", "ghar"),
    ("short", "en", "call me soon", "call"),
    ("normal", "en", "please pick up Emma from school today because my call runs late", "Emma"),
    ("normal", "es", "por favor compra leche pan y fruta antes de volver a casa", "leche"),
    ("normal", "ja", "ashita no kaigi no mae ni shiryou wo kakunin shite kudasai", "kaigi"),
    ("normal", "hi", "kal subah school ke liye jersey aur snack pack kar dena", "school"),
    ("normal", "en", "can we reschedule the pediatrician appointment to next Thursday afternoon", "appointment"),
]

# An English voice would corrupt language identification. Run through `get-key launch`.
AZURE_VOICES = {"es": "es-ES-ElviraNeural", "ja": "ja-JP-NanamiNeural", "hi": "hi-IN-SwaraNeural"}
if not (os.environ.get("AZURE_SPEECH_KEY") and os.environ.get("AZURE_SPEECH_REGION")):
    raise SystemExit("AZURE_SPEECH_KEY / AZURE_SPEECH_REGION not set")

failures = []
for index, (kind, lang, sentence, expect) in enumerate(corpus, start=1):
    print(f"clip {index}/10 kind={kind} lang={lang}")
    if lang == "en":
        audio_path = wispr_eyes.tts(sentence)
    else:
        audio_path = str(Path(os.environ["RUN_DIR"]) / f"{index:02d}.wav")
        synth(sentence, Path(audio_path), "azure", "", AZURE_VOICES[lang],
              os.environ["AZURE_SPEECH_KEY"].strip(), os.environ["AZURE_SPEECH_REGION"].strip())
    ok = wispr_eyes.test_recording(audio=audio_path, expect=expect, timeout=45.0)
    if not ok:
        failures.append(f"{index:02d}-{kind}-{lang}")

if failures:
    print("failed clips: " + ", ".join(failures), file=sys.stderr)
    raise SystemExit(1)
PY

  cleanup_log_capture
  trap - EXIT
fi

echo "==> Comparing perf metrics"
python3 "$ROOT_DIR/scripts/lid-perf-bench.py" \
  --log "$RAW_LOG" \
  --baseline "$BASELINE" \
  --output-json "$RESULT_JSON"

echo "wrote $RESULT_JSON"
