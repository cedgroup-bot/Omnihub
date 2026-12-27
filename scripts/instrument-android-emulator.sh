#!/usr/bin/env bash
set -Eeuo pipefail

: "${ANDROID_HOME:?ANDROID_HOME must be set by android-emulator-runner}"
: "${GITHUB_WORKSPACE:?GITHUB_WORKSPACE must be set by GitHub Actions}"

EMULATOR_DIR="$ANDROID_HOME/emulator"
EMULATOR_BIN="$EMULATOR_DIR/emulator"
REAL_BIN="$EMULATOR_DIR/emulator.omnihub-real"
DIAG_DIR="$GITHUB_WORKSPACE/omnihub-emulator-diagnostics"

mkdir -p "$DIAG_DIR"
if [[ ! -x "$EMULATOR_BIN" ]]; then
  echo "::error::Android emulator executable is missing or not executable: $EMULATOR_BIN"
  exit 1
fi
if [[ -e "$REAL_BIN" ]]; then
  echo "::error::Refusing to replace an existing emulator instrumentation backup: $REAL_BIN"
  exit 1
fi

# The upstream action starts this executable with '&' and does not wait for it.
# Replace only this ephemeral runner's SDK entry point with a wrapper that
# remains alive until the real emulator exits and records its exact exit code.
if [[ -L "$EMULATOR_BIN" ]]; then
  # Preserve the resolved executable if the SDK entry point is a symlink.
  cp -L "$EMULATOR_BIN" "$REAL_BIN"
  chmod --reference="$EMULATOR_BIN" "$REAL_BIN"
  rm "$EMULATOR_BIN"
else
  mv "$EMULATOR_BIN" "$REAL_BIN"
fi
cat > "$EMULATOR_BIN" <<'WRAPPER'
#!/usr/bin/env bash
set +e
REAL_BIN="$(dirname "$0")/emulator.omnihub-real"
DIAG_DIR="\${GITHUB_WORKSPACE:?}/omnihub-emulator-diagnostics"
LOG_FILE="$DIAG_DIR/emulator-process.log"
STATUS_FILE="$DIAG_DIR/emulator-process-exit-status.txt"
mkdir -p "$DIAG_DIR"
REAL_PID=""

record_status() {
  local status="$1"
  {
    echo "emulator_wrapper_finished_at=$(date -Is)"
    echo "emulator_pid=$$"
    echo "emulator_exit_status=$status"
  } > "$STATUS_FILE.tmp"
  mv "$STATUS_FILE.tmp" "$STATUS_FILE"
}

forward_signal() {
  local signal="$1"
  if [[ -n "$REAL_PID" ]] && kill -0 "$REAL_PID" 2>/dev/null; then
    kill -s "$signal" "$REAL_PID" 2>/dev/null || true
  fi
  wait "$REAL_PID"
  local status=$?
  record_status "$status"
  exit "$status"
}

{
  echo "emulator_wrapper_started_at=$(date -Is)"
  echo "wrapper_pid=$$"
  echo "real_binary=$REAL_BIN"
  printf 'arguments='
  printf '%q ' "$@"
  echo
} >> "$LOG_FILE"

trap 'forward_signal TERM' TERM
trap 'forward_signal INT' INT
"$REAL_BIN" "$@" >> "$LOG_FILE" 2>&1 &
REAL_PID=$!
wait "$REAL_PID"
emulator_status=$?
trap - TERM INT
record_status "$emulator_status"
exit "$emulator_status"
WRAPPER
chmod +x "$EMULATOR_BIN"

{
  echo "instrumented_at=$(date -Is)"
  echo "emulator_home=$ANDROID_HOME"
  echo "original_binary=$REAL_BIN"
  echo "wrapper_binary=$EMULATOR_BIN"
  "$REAL_BIN" -version 2>&1 | head -n 5 || true
} > "$DIAG_DIR/emulator-instrumentation.txt"

echo "Installed temporary emulator process-exit wrapper."
