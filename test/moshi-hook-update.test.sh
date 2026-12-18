#!/usr/bin/env bash
# Unit tests for overlay/bin/moshi-hook-update. Stubs stand in for moshi-hook
# and systemctl, so nothing downloads and no real daemon restarts.
set -uo pipefail
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPT="$REPO/overlay/bin/moshi-hook-update"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/moshi-hook-update.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT

pass=0; failc=0
check() { if "$@"; then echo "PASS: $1"; pass=$((pass+1)); else echo "FAIL: $1"; failc=$((failc+1)); fi; }

mkdir -p "$TMP/bin"
# Fake moshi-hook: reports the version in $TMP/version; `update` writes
# $TMP/next into it (if present) and fails when $TMP/fail exists.
cat > "$TMP/bin/moshi-hook" <<EOF
#!/usr/bin/env bash
case "\$1" in
  --version) echo "moshi-hook version \$(cat "$TMP/version")" ;;
  update) [ -e "$TMP/fail" ] && exit 1; [ -e "$TMP/next" ] && mv "$TMP/next" "$TMP/version"; exit 0 ;;
esac
EOF
cat > "$TMP/bin/systemctl" <<EOF
#!/usr/bin/env bash
echo "\$*" >> "$TMP/systemctl.log"
EOF
chmod +x "$TMP/bin/"*

run() { rm -f "$TMP/systemctl.log"; MOSHI_HOOK="$TMP/bin/moshi-hook" PATH="$TMP/bin:$PATH" "$SCRIPT" >/dev/null 2>&1; }

test_restarts_when_version_changes() {
  echo 0.2.85 > "$TMP/version"; echo 0.4.81 > "$TMP/next"; rm -f "$TMP/fail"
  run && grep -qx -- '--user try-restart moshi-hook.service' "$TMP/systemctl.log"
}

test_no_restart_when_current() {
  echo 0.4.81 > "$TMP/version"; rm -f "$TMP/next" "$TMP/fail"
  run && [ ! -e "$TMP/systemctl.log" ]
}

test_failed_update_fails_without_restart() {
  echo 0.4.81 > "$TMP/version"; touch "$TMP/fail"
  ! run && [ ! -e "$TMP/systemctl.log" ]
}

check test_restarts_when_version_changes
check test_no_restart_when_current
check test_failed_update_fails_without_restart

echo "passed=$pass failed=$failc"
[ "$failc" -eq 0 ]
