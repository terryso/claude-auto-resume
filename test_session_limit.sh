#!/bin/bash
# Regression against the production script, without a real Claude or internet.
set -eu
DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$DIR/claude-auto-resume.sh"
export TZ=UTC LC_ALL=C
fail() { echo "FAIL: $*" >&2; exit 1; }

assert_epoch() {
    local msg="$1" now="$2" expected="$3" actual
    actual=$(parse_limit_message "$msg" "$now") || fail "$msg: parsing failed"
    [ "$actual" = "$expected" ] || fail "$msg: expected $expected, got $actual"
    printf 'PASS: %s -> %s\n' "$msg" "$actual"
}
assert_epoch "You've hit your 5-hour limit · resets 12:10pm (America/Denver)" 1796947200 1797016200
assert_epoch "You've hit your 5-hour limit, resets 8:50pm." 1796947200 1797022200
assert_epoch "You've hit your 5-hour limit · resets 10:30pm (Europe/Rome)." 1796947200 1797024600
# Hard-coded UTC epoch expectations, computed independently of date/TZ.
# 2026-12-11 00:00 UTC: New York still has Dec 10.
assert_epoch "You've hit your session limit · resets 8pm (America/New_York)" 1796947200 1796950800
assert_epoch "You've hit your session limit · resets 5:30am (Asia/Calcutta)" 1796947198 1796947200
assert_epoch "You've hit your session limit · resets 5:30am (Asia/Kolkata)" 1796947201 1797033600
assert_epoch "You've hit your limit · resets 4:20am (Europe/Warsaw)" 1796947200 1796959200
assert_epoch "You've hit your session limit · resets 08pm (America/New_York)" 1796947200 1796950800
assert_epoch "5-hour limit reached ∙ resets 12am" 1796947200 1796947200
assert_epoch "5-hour limit reached ∙ resets 12pm" 1796947200 1796990400
assert_epoch "Claude AI usage limit reached|1735776000" 1796947200 1735776000
assert_epoch $'warning: config\nClaude AI usage limit reached|1735776000\nother output' 1796947200 1735776000
# 2026-03-07 14:00Z (09:00 EST) -> tomorrow 08:00 EDT (12:00Z), not +24h.
assert_epoch "You've hit your session limit · resets 8am (America/New_York)" 1772892000 1772971200
for msg in "You've hit your session limit · resets 13am (Europe/Warsaw)" \
           "You've hit your session limit · resets 5:90am (Asia/Kolkata)" \
           "You've hit your session limit · resets 5am (Fake/Zone)" \
           "You've hit your session limit · resets 2:30am (America/New_York)" \
           "Claude AI usage limit reached|invalid"; do
    if parse_limit_message "$msg" 1772953140 >/dev/null 2>&1; then
        fail "accepted invalid message: $msg"
    fi
    echo "PASS: rejected $msg"
done

# E2E: fake only the dependencies, not production control flow. Virtual clock
# advances on sleep, so waiting and the post-reset 10s grace need no real delay.
mock_dir=$(mktemp -d)
export CLAUDE_AUTO_RESUME_CONFIG="$mock_dir/.env"
trap 'rm -rf "$mock_dir"' EXIT
export REAL_DATE="$(command -v date)" REAL_SLEEP="$(command -v sleep)"
export MOCK_CLOCK="$mock_dir/clock" MOCK_CALLS="$mock_dir/calls"
cat > "$mock_dir/date" <<'EOF'
#!/bin/bash
if [ "$#" -eq 1 ] && [ "$1" = +%s ]; then cat "$MOCK_CLOCK"; else exec "$REAL_DATE" "$@"; fi
EOF
cat > "$mock_dir/sleep" <<'EOF'
#!/bin/bash
# The BSD watchdog must run on real wall time, not the virtual wait clock.
if [ "$1" -ge 15 ]; then exec "$REAL_SLEEP" "$@"; fi
now=$(cat "$MOCK_CLOCK")
echo $((now + $1)) > "$MOCK_CLOCK"
EOF
cat > "$mock_dir/claude" <<'EOF'
#!/bin/bash
if [ "$1" = --version ]; then echo "2.1.347 (SENSITIVE)"; exit 0; fi
if [ "$1" = --help ]; then echo --dangerously-skip-permissions; exit 0; fi
if [ "$1" = -p ] && [ "$2" = check ]; then
    if [ "${EXPECT_DIAG:-}" = 1 ]; then
        [ "$*" = '-p check --output-format stream-json --verbose --no-session-persistence --tools  --disallowedTools mcp__*' ] || exit 99
        echo 'SENSITIVE' >&2
    fi
    if [ "${EXPECT_PLAIN:-}" = 1 ] && [ "$#" -ne 2 ]; then exit 98; fi
    if [ "${EXPECT_STREAM:-}" = 1 ] && [ "$*" != '-p check --output-format stream-json --verbose' ]; then exit 97; fi
    if [ "${MOCK_LEGACY:-}" = 1 ] && [ "$#" -gt 2 ]; then
        echo "error: unknown option '--output-format'" >&2
        exit 1
    fi
    echo check >> "$MOCK_CALLS"
    if [ "${MOCK_STREAM:-stdout}" = stderr ]; then printf '%s\n' "$MOCK_OUTPUT" >&2
    else printf '%s\n' "$MOCK_OUTPUT"; fi
    exit "$MOCK_RC"
fi
printf 'resume' >> "$MOCK_CALLS"
printf '|%s' "$@" >> "$MOCK_CALLS"
printf '\n' >> "$MOCK_CALLS"
echo 'mock resumed'
EOF
# Keep both network checks offline.
printf '#!/bin/sh\nexit 0\n' > "$mock_dir/ping"
chmod +x "$mock_dir/"{date,sleep,claude,ping}

run_case() {
    local label="$1" output="$2" rc="$3" stream="$4" expected_rc="$5" expected_line="$6" now="$7"
    shift 7
    : > "$MOCK_CALLS"
    printf '%s\n' "$now" > "$MOCK_CLOCK"
    local actual_rc=0 result
    result=$(PATH="$mock_dir:$PATH" MOCK_OUTPUT="$output" MOCK_RC="$rc" MOCK_STREAM="$stream" \
        portable_timeout 15 "$DIR/claude-auto-resume.sh" "$@" 2>&1) || actual_rc=$?
    [ "$actual_rc" -eq "$expected_rc" ] || fail "$label: exit $actual_rc, expected $expected_rc: $result"
    if [ -n "$expected_line" ]; then
        grep -Fxq "$expected_line" "$MOCK_CALLS" || fail "$label: resume arguments incorrect: $(cat "$MOCK_CALLS")"
        grep -q 'Task has been automatically resumed and completed' <<< "$result" || fail "$label: not resumed"
        grep -q 'Claude usage limit detected. Waiting until' <<< "$result" || fail "$label: no countdown"
        [ "$(wc -l < "$MOCK_CALLS" | tr -d ' ')" -eq 2 ] || fail "$label: unexpected call count"
        [ "$(cat "$MOCK_CLOCK")" -eq "$((now + 12))" ] || fail "$label: wrong wait duration"
    else
        [ "$(cat "$MOCK_CALLS")" = check ] || fail "$label: unexpected resume"
    fi
    echo "PASS: $label"
}
run_case 'Issue #27 New York, exit 1 stdout' \
  "You've hit your session limit · resets 8pm (America/New_York)" 1 stdout 0 \
  'resume|--dangerously-skip-permissions|-p|my custom prompt' 1796950798 'my custom prompt'
run_case 'Issue #27 Calcutta, exit 1 stderr' \
  "You've hit your session limit · resets 5:30am (Asia/Calcutta)" 1 stderr 0 \
  'resume|-c|--dangerously-skip-permissions|-p|continue work' 1796947198 -c 'continue work'
run_case 'legacy epoch, exit 1' "Claude AI usage limit reached|1796947200" 1 stdout 0 \
  'resume|--dangerously-skip-permissions|-p|test' 1796947198 test
run_case 'auth failure' 'Error: authentication failed' 1 stderr 1 '' 1796947198 test
run_case 'context limit' "You've hit your context limit. Try a shorter prompt." 1 stderr 1 '' 1796947198 test
run_case 'no limit' 'ok' 0 stdout 0 '' 1796947198 test
run_case 'invalid reset time' "You've hit your session limit · resets 5:90am (Asia/Calcutta)" 1 stdout 2 '' 1796947198 test
run_case 'invalid timezone' "You've hit your session limit · resets 5:30am (Fake/Zone)" 1 stdout 2 '' 1796947198 test
run_case 'old test mode' 'ok' 0 stdout 0 \
  'resume|--dangerously-skip-permissions|-p|test' 1796947198 --test-mode 2 test
run_case 'new test mode' 'ok' 0 stdout 0 \
  'resume|--dangerously-skip-permissions|-p|test' 1796947198 --test-mode 2 --test-new-format test

run_case '5-hour text with timezone' "You've hit your 5-hour limit · resets 5:30am (Asia/Calcutta)" 1 stdout 0 \
  'resume|--dangerously-skip-permissions|-p|test' 1796947198 test
run_case 'weekly text is not a session limit' "You've hit your weekly limit · resets Mon 12am" 1 stdout 1 '' 1796947198 test
run_case 'timeout beats partial response' "You've hit your 5-hour limit · resets 12am" 124 stdout 3 '' 1796947198 test
# Restrict PATH to standard tools. No jq, timeout or gtimeout here.
mkdir "$mock_dir/plain"
for tool in grep cat tr wc sed awk cut head; do
    ln -s "$(command -v "$tool")" "$mock_dir/plain/$tool"
done
ln -s "$REAL_DATE" "$mock_dir/plain/date"
ln -s "$REAL_SLEEP" "$mock_dir/plain/sleep"
PATH="$mock_dir/plain" EXPECT_PLAIN=1 run_case 'no jq, no GNU timeout' \
  "You've hit your 5-hour limit · resets 12am (UTC)" 1 stdout 0 \
  'resume|--dangerously-skip-permissions|-p|test' 1796947198 test
if command -v jq >/dev/null 2>&1; then
    MOCK_LEGACY=1 run_case 'unsupported flags use legacy check' "You've hit your 5-hour limit · resets 12am" 1 stdout 0 \
      'resume|--dangerously-skip-permissions|-p|test' 1796947198 test
    cases=$(jq -ce '.[]' "$DIR/test_usage_events.json")
    while IFS= read -r fixture; do
        label=$(jq -r '.name' <<< "$fixture")
        raw=$(jq -r '.lines[]' <<< "$fixture")
        rc=$(jq -r '.exit' <<< "$fixture")
        expected=$(jq -r '.expected' <<< "$fixture")
        resume=''
        if [ "$expected" = 0 ] && [ "$rc" = 1 ]; then
            resume='resume|--dangerously-skip-permissions|-p|test'
        fi
        EXPECT_STREAM=1 run_case "$label" "$raw" "$rc" stdout "$expected" "$resume" 1796947198 test
    done <<< "$cases"
else
    echo 'SKIP: install jq to run stream-json tests'
fi

# Only a version request and one bounded, non-resuming usage probe are allowed.
check_diagnostic() {
    local payload="$1" expected="$2" report
    : > "$MOCK_CALLS"
    echo 1796947198 > "$MOCK_CLOCK"
    report=$(PATH="$mock_dir:$PATH" MOCK_OUTPUT="$payload" MOCK_RC=1 EXPECT_DIAG=1 \
        "$DIR/claude-auto-resume.sh" --diagnose 2>&1) || fail 'diagnostic command'
    [ "$(cat "$MOCK_CALLS")" = check ] || fail 'diagnostic called resume or skipped probe'
    [ "$(cat "$MOCK_CLOCK")" = 1796947198 ] || fail 'diagnostic slept'
    [[ "$report" != *SENSITIVE* ]] || fail 'diagnostic leaked raw output'
    printf '%s\n' "$report" | jq -es "length == 1 and (.[0] | .exitCode == 1 and .claudeVersion == \"2.1.347\" and ($expected))" >/dev/null || fail "diagnostic: $expected"
    echo "PASS: diagnostic $expected"
}
if command -v jq >/dev/null 2>&1; then
    check_diagnostic '{"type":"rate_limit_event","session_id":"SENSITIVE","rate_limit_info":{"status":"rejected","rateLimitType":"five_hour","resetsAt":1796947200}}' \
      '.detectedFormat == "structured" and .resetsAt == 1796947200 and .parseSuccess and .limitType == "five_hour"'
    check_diagnostic "SENSITIVE You've hit your 5-hour limit · resets 5:30am (Asia/Calcutta)" \
      '.detectedFormat == "text" and .resetsAt == 1796947200 and .parseSuccess'
    check_diagnostic "Claude AI usage limit reached|1796947200 SENSITIVE" \
      '.detectedFormat == "legacy" and .parseSuccess'
    check_diagnostic "You've hit your session limit · resets 5am (SENSITIVE)" \
      '.status == "invalid_reset" and .resetsAt == null and .parseSuccess == false'
    check_diagnostic '{"type":"rate_limit_event","rate_limit_info":{"status":"rejected","rateLimitType":"seven_day","resetsAt":1796947200}}' \
      '.limitType == "seven_day" and .parseSuccess == false and .resetsAt == null'
    check_diagnostic '{"type":"rate_limit_event","rate_limit_info":{"status":"SENSITIVE","rateLimitType":"SENSITIVE"}}' \
      '.status == "probe_failed" and .limitType == "unknown"'
fi
: > "$MOCK_CALLS"
if PATH="$mock_dir:$PATH" "$DIR/claude-auto-resume.sh" -e 'echo SENSITIVE' --diagnose >/dev/null 2>&1; then
    fail 'diagnose accepted other options'
fi
[ ! -s "$MOCK_CALLS" ] || fail 'mixed mode started Claude'
# The example is data only. Ignore unrelated keys, support CRLF and never
# reuse the example time or timezone for a different live response.
: > "$MOCK_CALLS"
printf '%s\r\n' 'OTHER=$(touch "$MOCK_CALLS.bad")' \
  'LIMIT_EXAMPLE=Your usage window is full · available at 8:11pm (Europe/Warsaw)' > "$CLAUDE_AUTO_RESUME_CONFIG"
PATH="$mock_dir:$PATH" "$DIR/claude-auto-resume.sh" --check-example || fail 'valid example'
[ ! -s "$MOCK_CALLS" ] && [ ! -e "$MOCK_CALLS.bad" ] || fail 'offline example ran a command'
live='Your usage window is full · available at 5:30am (Asia/Calcutta)'
run_case 'example uses live clock and zone' "$live" 1 stderr 0 'resume|--dangerously-skip-permissions|-p|test' 1796947198 test
run_case 'successful plain text cannot trigger sample' "$live" 0 stdout 0 '' 1796947198 test
run_case 'changed prefix' "Other $live" 1 stdout 1 '' 1796947198 test
run_case 'example too far ahead' 'Your usage window is full · available at 17:30 (UTC)' 1 stdout 2 '' 1796947198 test
run_case 'example has invalid live zone' 'Your usage window is full · available at 12am (Fake/Zone)' 1 stdout 2 '' 1796947198 test
run_case 'example rejects ambiguous live clock' 'Your usage window is full · available at 3pm or 12am' 1 stdout 2 '' 1796947198 test
PATH="$mock_dir/plain" EXPECT_PLAIN=1 run_case 'example 24-hour clock without jq' \
  'Your usage window is full · available at 00:00 (UTC)' 1 stdout 0 'resume|--dangerously-skip-permissions|-p|test' 1796947198 test
if command -v jq >/dev/null 2>&1; then
    check_diagnostic "$live" '.detectedFormat == "example" and .resetsAt == 1796947200 and .parseSuccess'
    check_diagnostic "$(printf '%s\n%s' '{"type":"rate_limit_event","rate_limit_info":{"status":"rejected","rateLimitType":"seven_day"}}' "$live")" \
        '.limitType == "seven_day" and .parseSuccess == false'
fi
printf '%s\n' 'LIMIT_EXAMPLE=Window * $(touch "$MOCK_CALLS.bad") free at 17:30 (UTC)' > "$CLAUDE_AUTO_RESUME_CONFIG"
"$DIR/claude-auto-resume.sh" --check-example || fail 'literal text'
[ ! -e "$MOCK_CALLS.bad" ] || fail 'executed example'
run_case 'example treats glob literally' 'Window any free at 12am (UTC)' 1 stdout 1 '' 1796947198 test
for bad in 'Weekly limit resets 3am' 'Please try later' 'Full until 3pm or 4pm' 'Free again at 24:00' 'Free again at 8pm (Fake/Zone)'; do
    printf 'LIMIT_EXAMPLE=%s\n' "$bad" > "$CLAUDE_AUTO_RESUME_CONFIG"
    if "$DIR/claude-auto-resume.sh" --check-example >/dev/null 2>&1; then fail "accepted $bad"; fi
done
run_case 'invalid example leaves default detection intact' "You've hit your session limit · resets 12am (UTC)" 1 stdout 0 'resume|--dangerously-skip-permissions|-p|test' 1796947198 test


# Exercise the production BSD watchdog branch even on Linux.
(
    command() {
        if [ "$1" = -v ] && { [ "$2" = timeout ] || [ "$2" = gtimeout ]; }; then
            return 1
        fi
        builtin command "$@"
    }
    status=0
    result=$(portable_timeout 3 bash -c 'printf mock; exit 1') || status=$?
    [ "$status" -eq 1 ] && [ "$result" = mock ] || fail "BSD watchdog lost CLI exit 1/output"
    status=0
    portable_timeout 1 sleep 3 || status=$?
    [ "$status" -eq 124 ] || fail "BSD watchdog timeout returned $status"
    echo 'PASS: BSD watchdog preserves CLI exit 1 and enforces timeout'
)
echo 'All deterministic session limit regressions passed.'
