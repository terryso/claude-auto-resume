#!/bin/bash

# Auto-resume script for Claude CLI tasks
# Depends only on standard shell commands and claude CLI

# Version information
VERSION="1.6.0-dev"

# Default prompt to use when resuming
DEFAULT_PROMPT="continue"
# Default is to start new session (no -c flag)
USE_CONTINUE_FLAG=false
# Custom command execution mode
EXECUTE_MODE=false
CUSTOM_COMMAND=""
# Test mode for simulating usage limits
TEST_MODE=false
TEST_WAIT_SECONDS=0
TEST_MESSAGE_TYPE="old"  # "old" for timestamp format, "new" for time format

# Cleanup function for graceful termination
cleanup_on_exit() {
    local exit_code=$?
    
    # Always perform cleanup, regardless of exit code
    cleanup_resources
    
    if [ $exit_code -ne 0 ]; then
        echo ""
        echo "[INFO] Script terminated (exit code: $exit_code)"
        echo "[HINT] Use --help to see usage examples"
    fi
}

# Interrupt handler for SIGINT (Ctrl+C)
interrupt_handler() {
    echo ""
    echo "[INFO] Script interrupted by user (Ctrl+C)"
    echo "[INFO] Cleaning up and exiting gracefully..."
    
    # Perform cleanup
    cleanup_resources
    
    # Exit with appropriate code for interrupted processes
    exit 130
}

# Global flag to prevent double cleanup
CLEANUP_DONE=false
CLAUDE_PID=""


# Cleanup resources and temporary state
cleanup_resources() {
    # Prevent double cleanup
    if [ "$CLEANUP_DONE" = true ]; then
        return
    fi
    
    # Kill any background processes if they exist
    if [ -n "${CLAUDE_PID:-}" ]; then
        echo "[INFO] Terminating Claude CLI process (PID: $CLAUDE_PID)..."
        kill $CLAUDE_PID 2>/dev/null
        # Wait a bit for graceful termination
        sleep 1
        # Force kill if still running
        kill -9 $CLAUDE_PID 2>/dev/null
    fi
    
    # Reset variables
    CLAUDE_PID=""
    
    # Mark cleanup as done
    CLEANUP_DONE=true
    
    # echo "[INFO] Cleanup completed"
}

# Set up signal handlers for graceful cleanup
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    trap cleanup_on_exit EXIT
    trap interrupt_handler INT TERM
fi

# Cross-platform timeout wrapper (GNU timeout not available on macOS)
portable_timeout() {
    local seconds="${1%s}"  # Strip trailing 's' if present
    shift
    if command -v timeout >/dev/null 2>&1; then
        timeout "$seconds" "$@"
    elif command -v gtimeout >/dev/null 2>&1; then
        gtimeout "$seconds" "$@"
    else
        # macOS/BSD fallback: run command in background with watchdog
        "$@" &
        local pid=$!
        (
            sleep "$seconds" &
            sleeper=$!
            trap 'kill "$sleeper" 2>/dev/null; exit 0' TERM INT
            wait "$sleeper" && kill "$pid" 2>/dev/null
        ) >/dev/null 2>&1 &
        local watcher=$!
        wait "$pid" 2>/dev/null
        local ret=$?
        kill "$watcher" 2>/dev/null
        wait "$watcher" 2>/dev/null 2>&1
        # Killed by signal means timeout occurred
        if [ $ret -ge 128 ]; then
            return 124
        fi
        return $ret
    fi
}

# Function to execute custom commands with proper error handling
execute_custom_command() {
    local command="$1"
    local start_time=$(date +%s)
    
    echo "⚠️  WARNING: About to execute custom command: '$command'"
    echo "⚠️  This command will be executed with full shell privileges."
    echo "⚠️  Press Ctrl+C within 5 seconds to cancel..."
    
    # 5-second countdown for user to cancel
    for i in 5 4 3 2 1; do
        printf "\rExecuting in %d seconds... " $i
        sleep 1
    done
    printf "\rExecuting custom command...                    \n"
    
    echo "Executing: $command"
    echo "===================="
    
    # Execute the command with proper error handling
    # Use eval to support complex commands with pipes and redirections
    eval "$command"
    local exit_code=$?
    
    local end_time=$(date +%s)
    local duration=$((end_time - start_time))
    
    echo "===================="
    echo "Command completed with exit code: $exit_code"
    echo "Execution time: ${duration} seconds"
    
    if [ $exit_code -eq 0 ]; then
        echo "✓ Custom command executed successfully."
    else
        echo "✗ Custom command failed with exit code: $exit_code"
        echo "[HINT] Check the command syntax and permissions."
        echo "[DEBUG] Command: $command"
    fi
    
    return $exit_code
}

# Read NDJSON without matching arbitrary tool output, prompts or metadata.
# Only an exhausted five-hour window should trigger automatic execution.
decode_usage_check() {
    jq -Rrs --argjson now "$1" '
        def epoch: type == "number" and . == floor and . >= $now and . <= ($now + 18000);
        def error_text:
            if .is_error == true or (.subtype != null and .subtype != "success")
            then [.result, .errors[]?] | map(select(type == "string")) | join("\n")
            else "" end;
        [split("\n")[] | select(length > 0) |
            if test("^\\s*[\\[{]") then (try fromjson catch empty) | objects
            else {plain: .} end] as $rows |
        ([$rows[] | select(.type == "result")] | last) as $result |
        ([$rows[] | select(.type == "rate_limit_event") | .rate_limit_info | objects] | last) as $info |
        ($info.unifiedWindows.five_hour // {}) as $five |
        # Internal header, generated only from whitelisted labels.
        (if ($info.status | type) == "string" and (["allowed","allowed_warning","rejected"] | index($info.status)) != null
         then $info.status else "unknown" end) as $status |
        (if ($info.rateLimitType | type) == "string" and (["five_hour","seven_day","seven_day_opus","seven_day_sonnet","overage"] | index($info.rateLimitType)) != null
         then $info.rateLimitType else "unknown" end) as $kind |
        "none \($status) \($kind)" as $header |
        ([$result | error_text] + [$rows[].plain // empty] | join("\n")) as $fallback |
        if $result.is_error == false and $result.subtype == "success" then $header
        elif $info.isUsingOverage == true or
             ($info.rateLimitType == "five_hour" and ($status == "allowed" or $status == "allowed_warning")) then $header
        elif $info.status == "rejected" and
            ($info.rateLimitType == "five_hour" or
             ($info.rateLimitType == null and $five.status == "rejected")) then
            ([($info | select(.rateLimitType == "five_hour") | .resetsAt),
              ($five | select(.status == "rejected") | .resetsAt)] | map(select(epoch)) | first) as $ts |
            if $ts then "structured rejected five_hour", "Claude AI usage limit reached|\($ts)"
            else $header, $fallback end
        elif $info.status == "rejected" and ($info.isUsingOverage or
            ($info.rateLimitType // "" | test("^(seven_day|overage)"))) then $header
        else $header, $fallback end
    '
}

# Prefer one structured probe. Legacy clients rejecting the flags have not
# submitted a prompt, so only that specific failure permits a plain retry.
run_usage_check() {
    local raw decoded
    CHECK_FORMAT=none CHECK_STATUS=unknown CHECK_KIND=unknown
    if command -v jq >/dev/null 2>&1; then
        raw=$(portable_timeout 300 claude -p check --output-format stream-json --verbose "$@" 2>&1)
        RET_CODE=$?
        if [ "$RET_CODE" -eq 0 ] || [ "$RET_CODE" -eq 124 ] ||
           ! printf '%s\n' "$raw" | grep -Eiq "^(error: )?(unknown|unsupported|invalid) (option|argument|value).*(--output-format|stream-json|--verbose)"; then
            decoded=$(printf '%s\n' "$raw" | decode_usage_check "$(date +%s)") || return 2
            read -r CHECK_FORMAT CHECK_STATUS CHECK_KIND <<< "$decoded"
            CLAUDE_OUTPUT=""
            if [[ "$decoded" == *$'\n'* ]]; then CLAUDE_OUTPUT="${decoded#*$'\n'}"; fi
            if [ -n "$raw" ] && [ -z "$CLAUDE_OUTPUT" ]; then
                CLAUDE_OUTPUT="No actionable five-hour limit in CLI events."
            fi
            return 0
        fi
    fi
    CLAUDE_OUTPUT=$(portable_timeout 300 claude -p check "$@" 2>&1)
    RET_CODE=$?
    return 0
}

# Return only the first recognized line, ignoring unrelated CLI diagnostics.
detect_limit_message() {
    local matches
    matches=$(printf '%s\n' "$1" | grep -Eiv 'weekly|monthly|daily|7.day|context limit' | grep -iE '(Claude AI usage limit reached\||([0-9]+-hour|usage) limit reached.*resets|hit your ((session|5-hour) )?limit.*resets)') || return 1
    printf '%s\n' "${matches%%$'\n'*}"
}

# Parse a single clock at the end of a line. The user's text never becomes
# a regex, a shell command, or the source of the actual wait time.
split_example() {
    local pattern='^(.+[^0-9:])([0-9]{1,2})(:([0-9]{2}))?[[:space:]]*([aApP][mM])?([[:space:]]*\([A-Za-z0-9_+./-]+\))?[.]?[[:space:]]*$'
    local hour minute period zone
    [[ "$1" =~ $pattern ]] || return 1
    MATCH_PREFIX="${BASH_REMATCH[1]}"
    hour=$((10#${BASH_REMATCH[2]}))
    minute="${BASH_REMATCH[4]:-}"
    period="${BASH_REMATCH[5]:-}"
    zone="${BASH_REMATCH[6]:-}"
    if [ -z "$period" ]; then
        [ -n "$minute" ] && [ "$hour" -lt 24 ] || return 1
        period=am
        if [ "$hour" -ge 12 ]; then period=pm; fi
        hour=$(((hour + 11) % 12 + 1))
    fi
    MATCH_RESET="5-hour limit reached resets $hour:${minute:-00}$period$zone"
}

load_example() {
    local file="${CLAUDE_AUTO_RESUME_CONFIG:-$HOME/.config/claude-auto-resume/.env}"
    local line sample="" found=false MATCH_PREFIX MATCH_RESET
    EXAMPLE_PREFIX=""
    [ -f "$file" ] && [ -r "$file" ] || return 1
    while IFS= read -r line || [ -n "$line" ]; do
        line="${line#$'\xef\xbb\xbf'}"
        [[ "$line" == LIMIT_EXAMPLE=* ]] || continue
        [ "$found" = false ] || return 1
        found=true
        sample="${line#LIMIT_EXAMPLE=}"
        sample="${sample%$'\r'}"
    done < "$file"
    split_example "$sample" || return 1
    [ "${#MATCH_PREFIX}" -ge 8 ] || return 1
    if printf '%s\n' "$MATCH_PREFIX" | grep -Eiq 'week|daily|monthly|7.day|overage|context|token|auth|tomorrow| (in|on) +$|[0-9](:[0-9]|[[:space:]]*(am|pm))|[0-9]{4}-[0-9]|每周|本周|每月|每日|明天'; then
        return 1
    fi
    parse_limit_message "$MATCH_RESET" >/dev/null 2>&1 || return 1
    EXAMPLE_PREFIX="$MATCH_PREFIX"
}

resolve_usage_message() {
    local line MATCH_PREFIX MATCH_RESET
    if [ "$2" -eq 1 ] && [ -n "$EXAMPLE_PREFIX" ] && [[ "$1" != "Claude AI usage limit reached|"* ]]; then
        while IFS= read -r line; do
            [[ "$line" == "$EXAMPLE_PREFIX"* ]] || continue
            if split_example "$line" && [ "$MATCH_PREFIX" = "$EXAMPLE_PREFIX" ]; then
                printf 'example %s\n' "$MATCH_RESET"
            else
                printf 'example 5-hour limit reached resets invalid\n'
            fi
            return 0
        done <<< "$1"
    fi
    detect_limit_message "$1"
}

# Convert a local wall-clock time to epoch seconds in the selected TZ.
reset_date_timestamp() {
    local day="$1" clock="$2" timestamp actual
    if date --version >/dev/null 2>&1; then
        timestamp=$(date -d "$day $clock" +%s) || return 2
        actual=$(date -d "@$timestamp" '+%Y-%m-%d %H:%M:%S') || return 2
    else
        timestamp=$(date -j -f '%Y-%m-%d %H:%M:%S' "$day $clock" +%s) || return 2
        actual=$(date -r "$timestamp" '+%Y-%m-%d %H:%M:%S') || return 2
    fi
    # Reject normalized or nonexistent wall-clock times (e.g. DST spring gap).
    [[ "$actual" = "$day $clock" ]] || return 2
    printf '%s\n' "$timestamp"
}

parse_limit_message() (
    # Limit-message keywords are case-insensitive; keep shell options local.
    shopt -s nocasematch
    local message now_timestamp reset_hour reset_minute reset_period output_tz
    local today tomorrow clock resume_timestamp
    local old_pattern='Claude AI usage limit reached\|([0-9]+)([[:space:]]|$)'
    local time_pattern='resets[[:space:]]+([0-9]{1,2})(:([0-9]{2}))?[[:space:]]*([aApP][mM])([[:space:]]*\(([^()]*)\))?([[:space:].,]|$)'

    message=$(detect_limit_message "$1") || message=""
    if [ -z "$message" ]; then
        echo "[ERROR] Unrecognized Claude usage limit message." >&2
        return 2
    fi
    if [[ "$message" == *"Claude AI usage limit reached|"* ]]; then
        if [[ "$message" =~ $old_pattern ]]; then
            resume_timestamp="${BASH_REMATCH[1]}"
            # A normal Unix epoch fits in Bash arithmetic, without octal prefixes.
            if [[ "$resume_timestamp" =~ ^[1-9][0-9]{0,11}$ ]]; then
                printf '%s\n' "$resume_timestamp"
                return 0
            fi
        fi
        echo "[ERROR] Invalid legacy usage-limit timestamp: $message" >&2
        return 2
    fi

    if ! [[ "$message" =~ $time_pattern ]]; then
        echo "[ERROR] Invalid reset time: $message" >&2
        return 2
    fi
    reset_hour=$((10#${BASH_REMATCH[1]}))
    reset_minute=$((10#${BASH_REMATCH[3]:-0}))
    reset_period="${BASH_REMATCH[4]}"
    output_tz="${BASH_REMATCH[6]:-}"
    if [ "$reset_hour" -lt 1 ] || [ "$reset_hour" -gt 12 ] || [ "$reset_minute" -gt 59 ]; then
        echo "[ERROR] Reset time outside 12-hour clock range: $message" >&2
        return 2
    fi
    reset_hour=$((reset_hour % 12))
    case "$reset_period" in [pP][mM]) reset_hour=$((reset_hour + 12));; esac
    printf -v clock '%02d:%02d:00' "$reset_hour" "$reset_minute"

    if [ -n "$output_tz" ]; then
        # Some trimmed tzdata distributions omit the legacy IANA alias.
        case "$output_tz" in Asia/Calcutta) output_tz=Asia/Kolkata;; esac
        # Do not let libc silently interpret an unknown IANA zone as UTC.
        if [[ "$output_tz" == /* || "$output_tz" == *..* ]] ||
           [ ! -f "${TZDIR:-/usr/share/zoneinfo}/$output_tz" ]; then
            echo "[ERROR] Unknown reset timezone (or missing tzdata): $output_tz" >&2
            return 2
        fi
        local TZ="$output_tz"
        export TZ
    elif [[ "$message" == *"("* ]]; then
        echo "[ERROR] Invalid reset timezone: $message" >&2
        return 2
    fi

    # The optional reference epoch makes tests deterministic. Calendar dates
    # must be derived in the message TZ, never from the host's date.
    now_timestamp=${2:-$(date +%s)}
    if date --version >/dev/null 2>&1; then
        today=$(date -d "@$now_timestamp" +%Y-%m-%d) || return 2
    else
        today=$(date -r "$now_timestamp" +%Y-%m-%d) || return 2
    fi
    resume_timestamp=$(reset_date_timestamp "$today" "$clock") || {
        echo "[ERROR] Cannot convert reset time: $today $clock" >&2
        return 2
    }
    if [ "$now_timestamp" -gt "$resume_timestamp" ]; then
        if date --version >/dev/null 2>&1; then
            tomorrow=$(date -d "$today +1 day" +%Y-%m-%d) || return 2
        else
            tomorrow=$(date -r "$now_timestamp" -v+1d +%Y-%m-%d) || return 2
        fi
        resume_timestamp=$(reset_date_timestamp "$tomorrow" "$clock") || {
            echo "[ERROR] Cannot convert reset time: $tomorrow $clock" >&2
            return 2
        }
    fi
    if [[ "$message" == "example 5-hour "* ]] && [ "$resume_timestamp" -gt "$((now_timestamp + 18000))" ]; then
        echo "[ERROR] Example match exceeds the five-hour window." >&2
        return 2
    fi
    printf '%s\n' "$resume_timestamp"
)

# Function to check network connectivity
check_network_connectivity() {
    # Try multiple connectivity checks for better reliability
    local connectivity_failed=true
    
    # Method 1: Ping Google DNS (most reliable for basic connectivity)
    if ping -c 1 -W 3 8.8.8.8 >/dev/null 2>&1; then
        connectivity_failed=false
    # Method 2: Try alternative DNS server
    elif ping -c 1 -W 3 1.1.1.1 >/dev/null 2>&1; then
        connectivity_failed=false
    # Method 3: Try reaching a major website if ping is blocked
    elif command -v curl >/dev/null 2>&1 && curl -s --max-time 5 --connect-timeout 3 https://www.google.com >/dev/null 2>&1; then
        connectivity_failed=false
    # Method 4: Try wget as fallback if curl unavailable
    elif command -v wget >/dev/null 2>&1 && wget -q --timeout=5 --tries=1 -O /dev/null https://www.google.com 2>/dev/null; then
        connectivity_failed=false
    fi
    
    if [ "$connectivity_failed" = true ]; then
        echo "[ERROR] Network connectivity check failed."
        echo "[HINT] Claude CLI requires internet connection to function properly."
        echo "[SUGGESTION] Please check your internet connection and try again."
        echo "[DEBUG] Tested: ping 8.8.8.8, ping 1.1.1.1, and HTTPS connectivity"
        return 3
    fi
    
    return 0
}

# Function to validate Claude CLI environment
validate_claude_cli() {
    # Check if Claude CLI is installed and accessible
    if ! command -v claude &> /dev/null; then
        echo "[ERROR] Claude CLI not found. Please install Claude CLI first."
        echo "[SUGGESTION] Visit https://claude.ai/code for installation instructions."
        echo "[DEBUG] Searched PATH for 'claude' command"
        exit 1
    fi
    
    # Check if --dangerously-skip-permissions flag is supported
    if ! claude --help | grep -q "dangerously-skip-permissions"; then
        echo "[WARNING] Your Claude CLI version may not support --dangerously-skip-permissions flag."
        echo "[SUGGESTION] This script requires a recent version of Claude CLI. Please consider updating."
        echo "[DEBUG] Run 'claude --help' to see available options"
        echo "The script will continue but may fail during execution."
    fi
}

# Emit only fixed labels, validated numbers and the local UTC offset. Never
# print a raw CLI line, exception, path, prompt or arbitrary environment value.
diagnose_usage() {
    local version=unknown platform=unknown offset=unknown probe_version msg ts=null ok=false
    local format=none status=unknown kind=unknown code=127
    case "$(uname -s)" in Darwin) platform=darwin;; Linux) platform=linux;; esac
    offset=$(date +%z)
    [[ "$offset" =~ ^[+-][0-9]{4}$ ]] || offset=unknown
    if command -v claude >/dev/null 2>&1; then
        probe_version=$(portable_timeout 10 claude --version 2>/dev/null)
        if [[ "$probe_version" =~ ^v?([0-9]{1,4}\.[0-9]{1,4}\.[0-9]{1,4})([[:space:]]|$) ]]; then
            version="${BASH_REMATCH[1]}"
        fi
        if run_usage_check --no-session-persistence --tools "" --disallowedTools 'mcp__*'; then
            code=$RET_CODE
            format=$CHECK_FORMAT
            status=$CHECK_STATUS
            kind=$CHECK_KIND
            if [ "$code" -eq 124 ]; then
                status=timeout
            elif msg=$(resolve_usage_message "$CLAUDE_OUTPUT" "$RET_CODE"); then
                if [ "$format" != structured ]; then
                    format=text
                    case "$msg" in "example 5-hour "*) format=example;; *"Claude AI usage limit reached|"*) format=legacy;; esac
                fi
                if ts=$(parse_limit_message "$msg"); then
                    ok=true
                    status=rejected
                    if [[ "$msg" =~ (session|5-hour) ]]; then kind=five_hour; fi
                else
                    ts=null
                    status=invalid_reset
                fi
            elif [ "$status" = unknown ]; then
                if [ "$code" -eq 0 ] && [ -n "$CLAUDE_OUTPUT" ]; then status=no_limit_detected
                else status=probe_failed; fi
            fi
        else
            code=$RET_CODE
            status=probe_failed
        fi
    else
        status=cli_unavailable
    fi
    printf '{"scriptVersion":"%s","claudeVersion":"%s","platform":"%s","exitCode":%s,"detectedFormat":"%s","limitType":"%s","status":"%s","resetsAt":%s,"timezone":"%s","parseSuccess":%s}\n' \
        "$VERSION" "$version" "$platform" "$code" "$format" "$kind" "$status" "$ts" "$offset" "$ok"
}

# Function to show help
show_help() {
    cat << EOF
Usage: claude-auto-resume [OPTIONS] [PROMPT]

Automatically resume Claude CLI tasks after usage limits are lifted.

OPTIONS:
    -p, --prompt PROMPT    Custom prompt (default: "continue")
    -c, --continue        Continue previous conversation
    -e, --execute COMMAND  Execute custom command after usage limit wait period
    --cmd COMMAND         Execute custom command after usage limit wait period (alias for -e)
    -h, --help           Show this help
    -v, --version        Show version information
    --check              Show system check information
    --check-example      Validate the local LIMIT_EXAMPLE offline and exit
    --diagnose           Probe Claude (may use quota), print redacted JSON and exit
    --test-mode SECONDS   [DEV] Simulate usage limit with specified wait time in seconds
    --test-new-format     [DEV] Use with --test-mode to simulate new format messages

EXAMPLES:
    claude-auto-resume "implement feature"
    claude-auto-resume -c "continue task"
    claude-auto-resume -p "write tests"
    claude-auto-resume -e "npm run dev"     # Executes after usage limit wait
    claude-auto-resume --cmd "python app.py"  # Executes after usage limit wait
    claude-auto-resume --test-mode 10 -e "echo test"  # [DEV] Test with 10s wait
    claude-auto-resume --test-mode 5 --test-new-format "continue"  # [DEV] Test new format

⚠️  Uses --dangerously-skip-permissions. Use only in trusted environments.
⚠️  Custom command execution allows arbitrary shell commands. Use with caution.

EOF
}

if [[ "${BASH_SOURCE[0]}" != "$0" ]]; then
    return 0
fi

load_example || EXAMPLE_PREFIX=""

# Diagnostics are mutually exclusive with every execution mode.
for option in "$@"; do
    if [ "$option" = --check-example ]; then
        if [ "$#" -ne 1 ] || [ -z "$EXAMPLE_PREFIX" ]; then
            echo "[ERROR] Use --check-example alone with one valid LIMIT_EXAMPLE ending in a reset clock and optional (Area/City)." >&2
            exit 2
        fi
        echo "LIMIT_EXAMPLE accepted offline. Only the live clock and timezone will be used."
        exit 0
    fi
    if [ "$option" = --diagnose ]; then
        if [ "$#" -ne 1 ]; then echo "[ERROR] Use --diagnose alone." >&2; exit 2; fi
        diagnose_usage 2>/dev/null
        exit 0
    fi
done

# Parse command line arguments
CUSTOM_PROMPT="$DEFAULT_PROMPT"

while [[ $# -gt 0 ]]; do
    case $1 in
        -p|--prompt)
            if [ -z "$2" ]; then
                echo "[ERROR] Option $1 requires a prompt argument."
                echo "[HINT] Provide a prompt after $1 flag."
                echo "[SUGGESTION] Example: claude-auto-resume $1 'continue with task'"
                exit 1
            fi
            CUSTOM_PROMPT="$2"
            shift 2
            ;;
        -c|--continue)
            USE_CONTINUE_FLAG=true
            shift
            ;;
        -e|--execute|--cmd)
            if [ -z "$2" ]; then
                echo "[ERROR] Option $1 requires a command argument."
                echo "[HINT] Provide a command to execute after $1 flag."
                echo "[SUGGESTION] Example: claude-auto-resume $1 'npm run dev'"
                exit 1
            fi
            EXECUTE_MODE=true
            CUSTOM_COMMAND="$2"
            shift 2
            ;;
        -h|--help)
            show_help
            exit 0
            ;;
        -v|--version)
            echo "claude-auto-resume v${VERSION}"
            exit 0
            ;;
        --test-mode)
            if [ -z "$2" ] || ! [[ "$2" =~ ^[0-9]+$ ]]; then
                echo "[ERROR] Option $1 requires a valid number of seconds."
                echo "[HINT] Provide number of seconds to simulate wait period."
                echo "[SUGGESTION] Example: claude-auto-resume --test-mode 10 -e 'echo test'"
                exit 1
            fi
            TEST_MODE=true
            TEST_WAIT_SECONDS="$2"
            shift 2
            ;;
        --test-new-format)
            TEST_MESSAGE_TYPE="new"
            shift
            ;;
        --check)
            # Display comprehensive system check information
            echo "claude-auto-resume v${VERSION} - System Check"
            echo "================================================"
            echo ""
            
            # Script version
            echo "Script Information:"
            echo "  Version: ${VERSION}"
            echo "  Location: $(realpath "$0")"
            echo ""
            
            # Claude CLI check
            echo "Claude CLI Information:"
            if command -v claude &> /dev/null; then
                echo "  Status: Available"
                echo "  Location: $(which claude)"
                
                # Try to get Claude CLI version
                CLAUDE_VERSION=$(claude --version 2>/dev/null || echo "Unknown")
                echo "  Version: ${CLAUDE_VERSION}"
                
                # Check for dangerously-skip-permissions support
                if claude --help | grep -q "dangerously-skip-permissions"; then
                    echo "  --dangerously-skip-permissions: Supported"
                else
                    echo "  --dangerously-skip-permissions: Not supported"
                fi
            else
                echo "  Status: Not found"
                echo "  [ERROR] Claude CLI not found in PATH"
            fi
            echo ""
            
            # System compatibility
            echo "System Compatibility:"
            echo "  OS: $(uname -s)"
            echo "  Architecture: $(uname -m)"
            echo "  Shell: $SHELL"
            echo ""
            
            # Network utilities check
            echo "Network Utilities:"
            echo "  ping: $(command -v ping &> /dev/null && echo "Available" || echo "Not found")"
            echo "  curl: $(command -v curl &> /dev/null && echo "Available" || echo "Not found")"
            echo "  wget: $(command -v wget &> /dev/null && echo "Available" || echo "Not found")"
            echo ""
            
            # Environment validation
            echo "Environment Validation:"
            if command -v claude &> /dev/null; then
                echo "  Claude CLI: ✓ Available"
            else
                echo "  Claude CLI: ✗ Not found"
            fi
            
            # Network connectivity check
            echo -n "  Network connectivity: "
            if check_network_connectivity &> /dev/null; then
                echo "✓ Connected"
            else
                echo "✗ Failed"
            fi
            
            exit 0
            ;;
        -*)
            echo "Unknown option: $1"
            show_help
            exit 1
            ;;
        *)
            # If no flag specified, treat as prompt argument
            CUSTOM_PROMPT="$1"
            shift
            ;;
    esac
done

# Validate command-line arguments
if [ "$EXECUTE_MODE" = true ] && [ "$USE_CONTINUE_FLAG" = true ]; then
    echo "[ERROR] Cannot use both custom command execution (-e/--execute/--cmd) and continue flag (-c/--continue)."
    echo "[HINT] Choose either Claude conversation continuation or custom command execution."
    echo "[SUGGESTION] Use 'claude-auto-resume --help' to see usage examples."
    exit 1
fi

if [ "$EXECUTE_MODE" = true ] && [ -z "$CUSTOM_COMMAND" ]; then
    echo "[ERROR] Custom command cannot be empty when using execute mode."
    echo "[HINT] Provide a command to execute after -e/--execute/--cmd flag."
    echo "[SUGGESTION] Example: claude-auto-resume -e 'npm run dev'"
    exit 1
fi

# Validate Claude CLI environment before proceeding (skip if in execute mode)
if [ "$EXECUTE_MODE" = false ]; then
    validate_claude_cli
fi

# Check network connectivity before proceeding
echo "Checking network connectivity..."
if ! check_network_connectivity; then
    exit 3
fi
echo "Network connectivity confirmed."

# Probe only once unless the CLI rejects stream-json flags.
if [ "$EXECUTE_MODE" = true ] && ! command -v claude >/dev/null 2>&1; then
    echo "[WARNING] Claude CLI not found. Skipping usage limit check in execute mode."
    CLAUDE_OUTPUT=""
    RET_CODE=0
else
    echo "Executing Claude CLI command..."
    echo "[INFO] This check may take 1-2 minutes depending on network conditions..."
    run_usage_check || { echo "[ERROR] Could not read usage events." >&2; exit 2; }
fi

# Check for timeout scenario (exit code 124 from timeout command)
if [ $RET_CODE -eq 124 ]; then
    if [ "$EXECUTE_MODE" = true ]; then
        echo "[WARNING] Claude CLI operation timed out after 300 seconds in execute mode."
        exit 3
    else
        echo "[ERROR] Claude CLI operation timed out after 300 seconds."
        echo "[HINT] This may indicate network issues or Claude service problems."
        echo "[SUGGESTION] Try again in a few minutes, or check Claude service status."
        echo "[DEBUG] Command executed: timeout 300s claude -p 'check'"
        exit 3
    fi
fi

# Check for empty or malformed output
if [ -z "$CLAUDE_OUTPUT" ] && [ $RET_CODE -eq 0 ] && [ "$EXECUTE_MODE" = false ]; then
    echo "[ERROR] Claude CLI returned empty output unexpectedly."
    echo "[HINT] This may indicate Claude CLI installation or configuration issues."
    echo "[SUGGESTION] Try running 'claude --help' to verify CLI is working properly."
    echo "[DEBUG] Command succeeded but returned no output"
    exit 5
fi

# Classify before treating exit code 1 as a generic CLI failure.
# Old format: Claude AI usage limit reached|<timestamp>
# New format: 5-hour limit reached ∙ resets 3am
# Newest formats: You've hit your limit · resets 2am (Europe/Paris)
#                 You've hit your session limit · resets 4:20am (Europe/Warsaw)
#                 You've hit your 5-hour limit · resets 12:10pm (America/Denver)
LIMIT_MSG=$(resolve_usage_message "$CLAUDE_OUTPUT" "$RET_CODE") || LIMIT_MSG=""

# Test mode: simulate usage limit
if [ "$TEST_MODE" = true ]; then
  echo "[TEST MODE] Simulating usage limit with ${TEST_WAIT_SECONDS} seconds wait time..."
  if [ "$TEST_MESSAGE_TYPE" = "new" ]; then
    # Calculate future time for new format simulation
    future_timestamp=$(($(date +%s) + TEST_WAIT_SECONDS))
    if date --version >/dev/null 2>&1; then
      # GNU date (Linux)
      future_time=$(date -d "@$future_timestamp" "+%-I:%M%p" | tr '[:upper:]' '[:lower:]')
    else
      # BSD date (macOS) - handle the format conversion
      future_hour=$(date -r $future_timestamp "+%I")
      future_minute=$(date -r $future_timestamp "+%M")
      future_period=$(date -r $future_timestamp "+%p" | tr '[:upper:]' '[:lower:]')
      # Remove leading zero from hour
      future_hour=$(echo $future_hour | sed 's/^0//')
      future_time="${future_hour}:${future_minute}${future_period}"
    fi
    CLAUDE_OUTPUT="5-hour limit reached ∙ resets ${future_time}"
    LIMIT_MSG="$CLAUDE_OUTPUT"
  else
    # Old format with simulated timestamp
    future_timestamp=$(($(date +%s) + TEST_WAIT_SECONDS))
    CLAUDE_OUTPUT="Claude AI usage limit reached|${future_timestamp}"
    LIMIT_MSG="$CLAUDE_OUTPUT"
  fi
fi

if [ -n "$LIMIT_MSG" ]; then
  # Enter usage limit handling logic
  if [ "$TEST_MODE" = true ]; then
    # Test mode: use custom wait time
    NOW_TIMESTAMP=$(date +%s)
    RESUME_TIMESTAMP=$((NOW_TIMESTAMP + TEST_WAIT_SECONDS))
    WAIT_SECONDS=$TEST_WAIT_SECONDS
  else
    # Normal mode: extract timestamp from Claude output using unified parser
    if ! RESUME_TIMESTAMP=$(parse_limit_message "$LIMIT_MSG") ||
       ! [[ "$RESUME_TIMESTAMP" =~ ^[0-9]+$ ]]; then
      echo "[ERROR] Unable to determine a valid reset time. Not resuming." >&2
      exit 2
    fi
    NOW_TIMESTAMP=$(date +%s)
    WAIT_SECONDS=$((RESUME_TIMESTAMP - NOW_TIMESTAMP))
  fi
  if [ $WAIT_SECONDS -le 0 ]; then
    echo "Resume time has arrived. Retrying now."
  else
    # Only format time if WAIT_SECONDS is positive
    if [ $WAIT_SECONDS -gt 0 ]; then
      # Format time compatible with Linux and macOS
      if date --version >/dev/null 2>&1; then
        # GNU date (Linux)
        RESUME_TIME_FMT=$(date -d "@$RESUME_TIMESTAMP" "+%Y-%m-%d %H:%M:%S")
      else
        # BSD date (macOS)
        RESUME_TIME_FMT=$(date -r $RESUME_TIMESTAMP "+%Y-%m-%d %H:%M:%S")
      fi
      if [ -z "$RESUME_TIME_FMT" ] || [[ "$RESUME_TIME_FMT" == *"?"* ]]; then
        echo "Claude usage limit detected. Waiting for $WAIT_SECONDS seconds (failed to format resume time, raw timestamp: $RESUME_TIMESTAMP)..."
      else
        echo "Claude usage limit detected. Waiting until $RESUME_TIME_FMT..."
      fi
      # Live countdown (interruptible with Ctrl+C)
      while [ $WAIT_SECONDS -gt 0 ]; do
        printf "\rResuming in %02d:%02d:%02d..." $((WAIT_SECONDS/3600)) $(( (WAIT_SECONDS%3600)/60 )) $((WAIT_SECONDS%60))
        # Sleep is interruptible by signal handlers
        sleep 1
        NOW_TIMESTAMP=$(date +%s)
        WAIT_SECONDS=$((RESUME_TIMESTAMP - NOW_TIMESTAMP))
      done
      printf "\rResume time has arrived. Retrying now.           \n"
    else
      echo "Claude usage limit detected. Waiting (failed to format resume time, raw timestamp: $RESUME_TIMESTAMP)..."
      # Sleep is interruptible by signal handlers
      sleep $WAIT_SECONDS
    fi
  fi

  # Brief pause before resuming (interruptible)
  sleep 10
  
  # Re-check network connectivity before resuming (skip in execute mode)
  if [ "$EXECUTE_MODE" = false ]; then
    echo "Re-checking network connectivity before resuming..."
    if ! check_network_connectivity; then
      echo "[ERROR] Network connectivity lost during wait period."
      echo "[SUGGESTION] Please check your internet connection and run the script again."
      exit 3
    fi
  fi
  
  # Execute the appropriate command based on mode
  if [ "$EXECUTE_MODE" = true ]; then
    echo "Executing custom command after wait period..."
    execute_custom_command "$CUSTOM_COMMAND"
    RET_CODE2=$?
    
    if [ $RET_CODE2 -ne 0 ]; then
      echo "[ERROR] Custom command failed with exit code: $RET_CODE2"
      echo "[HINT] Check the command syntax and permissions."
      echo "[DEBUG] Command: $CUSTOM_COMMAND"
      exit 4
    fi
    echo "Custom command has been executed successfully."
  else
    if [ "$USE_CONTINUE_FLAG" = true ]; then
      echo "Automatically continuing previous Claude conversation with prompt: '$CUSTOM_PROMPT'"
      CLAUDE_PID=""
      CLAUDE_OUTPUT2=$(claude -c --dangerously-skip-permissions -p "$CUSTOM_PROMPT" 2>&1)
      RET_CODE2=$?
      CLAUDE_PID=""
    else
      echo "Automatically starting new Claude session with prompt: '$CUSTOM_PROMPT'"
      CLAUDE_PID=""
      CLAUDE_OUTPUT2=$(claude --dangerously-skip-permissions -p "$CUSTOM_PROMPT" 2>&1)
      RET_CODE2=$?
      CLAUDE_PID=""
    fi
    
    if [ $RET_CODE2 -ne 0 ]; then
      echo "[ERROR] Claude CLI failed after resume."
      echo "[HINT] This may indicate authentication issues or service problems."
      echo "[SUGGESTION] Try running 'claude --help' to verify CLI is working properly."
      echo "[DEBUG] Exit code: $RET_CODE2"
      echo "[DEBUG] Output: $CLAUDE_OUTPUT2"
      exit 4
    fi
    echo "Task has been automatically resumed and completed."
    printf "CLAUDE_OUTPUT: \n"
    echo "$CLAUDE_OUTPUT2"
  fi
  exit 0
fi

# 3. If not usage limit, but CLI failed, show error
if [ $RET_CODE -ne 0 ]; then
  echo "[ERROR] Claude CLI execution failed."
  echo "[HINT] This may indicate authentication, network, or service issues."
  echo "[SUGGESTION] Check your Claude CLI authentication and try again."
  echo "[DEBUG] Exit code: $RET_CODE"
  echo "[DEBUG] Command executed: claude -p 'check'"
  echo "[DEBUG] No supported reset time found in the CLI response."
  exit 1
fi

# 4. Handle execute mode when no usage limit is detected
if [ "$EXECUTE_MODE" = true ]; then
  echo "No usage limit detected. Custom command will only execute after a usage limit wait period."
  echo "Since there is no usage limit, the custom command will not be executed."
  echo "Use claude-auto-resume in execute mode only when you expect usage limits."
  exit 0
fi

echo "No waiting required. Task completed."
exit 0
