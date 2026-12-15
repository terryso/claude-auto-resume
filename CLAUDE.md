# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Project Overview

This is a shell script utility called `claude-auto-resume.sh` that automatically resumes Claude CLI tasks after usage limits are lifted. The script monitors for Claude usage limits, waits for the restriction period to end, and then automatically continues the task.

**⚠️ SECURITY NOTE**: This script uses `--dangerously-skip-permissions` flag, which bypasses all safety prompts and allows Claude to execute commands automatically without user confirmation. Use only in trusted environments.

## Installation

### Method 1: Using Makefile (Recommended)
```bash
# Install globally
sudo make install

# Install to custom location
sudo make install PREFIX=/opt/local

# Uninstall
sudo make uninstall
```

### Method 2: Manual Installation
```bash
# Copy to system path
sudo cp claude-auto-resume.sh /usr/local/bin/claude-auto-resume
sudo chmod +x /usr/local/bin/claude-auto-resume

# Or create symlink
sudo ln -s $(pwd)/claude-auto-resume.sh /usr/local/bin/claude-auto-resume
```

### Method 3: Direct Usage
```bash
# Make executable and run directly
chmod +x claude-auto-resume.sh
./claude-auto-resume.sh
```

## Key Commands

- `claude-auto-resume` - Start new session with default prompt "continue"
- `claude-auto-resume "custom prompt"` - Start new session with custom prompt
- `claude-auto-resume -p "prompt"` - Start new session with custom prompt using flag
- `claude-auto-resume -c "continue task"` - Continue previous conversation with custom prompt
- `claude-auto-resume -c -p "prompt"` - Continue previous conversation with custom prompt using flag
- `claude-auto-resume --check-example` - Validate a user-supplied LIMIT_EXAMPLE offline. Never source the file or use a project .env.
- `claude-auto-resume --diagnose` - Run a real, tool-disabled check and print a redacted JSON report without waiting or resuming. Use mocks in tests.
- `claude-auto-resume --help` - Show help and usage examples
- `./claude-auto-resume.sh` - Execute the script locally
- `chmod +x claude-auto-resume.sh` - Make the script executable
- `make test` - Run syntax and offline regression tests

## Architecture

The project follows a single-file architecture:
- **claude-auto-resume.sh**: Main script containing all logic
- **Makefile**: Simple installation/uninstallation script
- **docs/**: Documentation including PRD, architecture, and user stories

### Core Logic Flow
1. Parses command line arguments for custom prompt and session type (new vs continue)
2. Requests stream-json with --verbose when jq or PowerShell is available. Prefer the rejected five_hour reset epoch, then parse supported CLI errors.
3. Parses output for usage limit messages such as `Claude AI usage limit reached|<timestamp>`, `5-hour limit reached ∙ resets 3am`, `You've hit your limit · resets 4:20am (Europe/Warsaw)`, and `You've hit your session limit · resets 4:20am (Europe/Warsaw)`
4. Calculates wait time from timestamp
5. Displays countdown timer and waits
6. Automatically runs either:
   - `claude --dangerously-skip-permissions -p '<custom-prompt>'` (new session, default)
   - `claude -c --dangerously-skip-permissions -p '<custom-prompt>'` (continue conversation with -c flag)

### Dependencies
- Standard Unix utilities: `grep`, `date`, `sleep`, `awk`
- `claude` CLI tool (must be installed and in PATH)
- Cross-platform compatibility (Linux/macOS date command differences handled)

## Error Handling

The script includes robust error handling for:
- Invalid timestamp extraction (exit code 2)
- Claude CLI execution failures (exit code 1)
- Resume command failures (exit code 4)
- Cross-platform date formatting differences

## Testing

Run `make test` for Bash syntax, fixed-clock parser tests and offline mock-CLI integration tests. Run `pwsh -NoProfile -File test_message_formats.ps1` (or Windows PowerShell 5.1 with `powershell -NoProfile -File test_message_formats.ps1`) for PowerShell parser and mocked main-path tests. The regression workflow runs Linux, macOS and both Windows PowerShell editions. Live Claude authentication and actual service behaviour still require manual testing.
