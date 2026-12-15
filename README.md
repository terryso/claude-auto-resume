# Claude Auto-Resume

[![BMAD](https://bmad-badge.vercel.app/terryso/claude-auto-resume.svg)](https://github.com/bmad-code-org/BMAD-METHOD)

A shell script utility that automatically resumes Claude CLI tasks when usage limits are lifted, or executes custom shell commands after waiting periods. It detects Claude usage restrictions, waits intelligently, and resumes task execution automatically.

English | [中文](README_zh.md)

### Claude/Codex 拼车服务

| 平台 | 类型 | 服务 | 扫码拼团 |
|:---|:---|:---|:---|
| **ctok.ai** | 🤝 合作伙伴 | <small>✅ Claude Code<br>✅ Codex CLI</small> | ![](https://i.v2ex.co/iBD4Qn0m.png) |

[![ko-fi](https://ko-fi.com/img/githubbutton_sm.svg)](https://ko-fi.com/F1F11HO935)

## ⚠️ SECURITY WARNING

**This script uses `--dangerously-skip-permissions` flag when executing Claude commands and can execute arbitrary shell commands**, which means:

- **Claude Code will execute tasks WITHOUT asking for permission**
- **Custom shell commands will execute WITHOUT user confirmation**
- **File operations, system commands, and code changes will run automatically**
- **Use ONLY in trusted environments and with trusted prompts/commands**
- **Review your prompt or command carefully before running this script**

**Recommended Usage:**
- Use in isolated development environments
- Avoid on production systems or with sensitive data
- Be specific with your prompts to limit scope of actions
- Consider the potential impact of automated execution

## Use Cases

This script is particularly useful when using Claude Code for development in the following scenarios:

1. **Task Interrupted by Usage Limits**: When your Claude Code shows `Claude usage limit reached.` but your task is not yet completely finished
2. **Automatic Task Resumption**: Simply run `claude-auto-resume` in your project's root directory, and when the usage limit is lifted, the script will automatically let Claude Code continue executing your previously unfinished task
3. **Custom Command Execution**: Execute any shell command after waiting for usage limits, useful for restarting services, running builds, or processing data

## Features

- 🔄 Automatically detects Claude CLI usage limits
- ⏰ Smart waiting with countdown display
- 🚀 Automatic task resumption
- 🔧 Custom command execution after wait periods
- 🛡️ Security warnings with cancellation options
- 🔗 Support for complex commands (pipes, redirections, operators)
- 🧪 Built-in test mode for development and validation
- 🖥️ Cross-platform support (Linux/macOS/Windows PowerShell)
- 📦 Zero external dependencies (only standard Unix tools required)

## Installation

Linux/macOS installation steps are identical to the original upstream repository and are kept unchanged below.

### method 1: using wget (Recommended)

```bash
wget -qO- https://raw.githubusercontent.com/terryso/claude-auto-resume/refs/heads/develop/claude-auto-resume.sh  | sudo tee /usr/local/bin/claude-auto-resume >/dev/null && sudo chmod +x /usr/local/bin/claude-auto-resume
```

### method 2: using Makefile

```bash
# Global installation
sudo make install

# Install to custom location
sudo make install PREFIX=/opt/local

# Uninstall
sudo make uninstall
```

### method 3: Manual Installation

```bash
# Copy to system path
sudo cp claude-auto-resume.sh /usr/local/bin/claude-auto-resume
sudo chmod +x /usr/local/bin/claude-auto-resume

# Or create symbolic link
sudo ln -s $(pwd)/claude-auto-resume.sh /usr/local/bin/claude-auto-resume
```

### method 4: Direct Usage (No Installation)

```bash
# Make script executable
chmod +x claude-auto-resume.sh

# Run directly
./claude-auto-resume.sh
```

### Windows (PowerShell)

These Windows steps are specific to this fork. Linux/macOS users should use the methods above.

```powershell
# From the repo root
$dest = Join-Path $env:USERPROFILE "bin"
New-Item -ItemType Directory -Force -Path $dest | Out-Null
Copy-Item .\claude-auto-resume.ps1, .\claude-auto-resume.cmd $dest
```

Ensure the destination folder is on your user PATH, then run:

```powershell
claude-auto-resume --help
```

Notes:
- The `.cmd` wrapper lets you run `claude-auto-resume` directly from PowerShell or CMD.
- The wrapper uses `pwsh` if available, otherwise falls back to Windows PowerShell.

## Usage

Windows uses the same command-line options and flags as Linux/macOS.

### Basic Usage

```bash
# Start new session with default prompt "continue"
claude-auto-resume

# Start new session with custom prompt
claude-auto-resume "implement user authentication"

# Start new session with custom prompt using flag
claude-auto-resume -p "write unit tests"

# Continue previous conversation with custom prompt
claude-auto-resume -c "please continue the previous task"

# Continue previous conversation with custom prompt using flag
claude-auto-resume -c -p "resume where we left off"

# Execute custom command after wait period
claude-auto-resume -e "npm run dev"

# Execute custom command with alias flag
claude-auto-resume --cmd "python app.py"

# Show help
claude-auto-resume --help
```

### Local Usage (Before Installation)

```bash
# Ensure script is executable
chmod +x claude-auto-resume.sh

# Start new session with default prompt
./claude-auto-resume.sh

# Start new session with custom prompt
./claude-auto-resume.sh "create login page"

# Continue previous conversation
./claude-auto-resume.sh -c "continue with the implementation"

# Execute custom command after wait period
./claude-auto-resume.sh -e "make build"
```

## How It Works

1. **Detect limits** with `claude -p check --output-format stream-json --verbose`. PowerShell reads JSON natively. Bash uses optional `jq` and runs a plain check when it is missing. Older CLIs that reject the flags fall back to text.
   - Prefer a rejected five-hour window's `resetsAt` (Unix seconds). A warning, an active overage or a weekly rejection alone does not trigger automatic execution. If the event lacks a usable reset, read the error text from the same probe.
2. **Parse Output**: Look for supported usage-limit messages, including:
   - `Claude AI usage limit reached|<timestamp>`
   - `5-hour limit reached ∙ resets 3am`
   - `You've hit your limit · resets 4:20am (Europe/Warsaw)`
   - `You've hit your session limit · resets 4:20am (Europe/Warsaw)`
   - `You've hit your 5-hour limit · resets 12:10pm (America/Denver)`
3. **Calculate Wait Time**: Calculate required wait time based on timestamp
   - When a timezone is included, calculate the next reset in that timezone (including minutes). Without one, use the machine timezone. Unknown zones fail explicitly.
   - On Windows, PowerShell 7 with ICU is recommended for general IANA timezone support. Windows PowerShell 5.1 has an explicit fallback for common zones, including New York, Kolkata/Calcutta, Warsaw and Paris.
4. **Display Countdown**: Show real-time remaining wait time
5. **Auto Resume**: Automatically execute either:
   - `claude --dangerously-skip-permissions -p "<custom-prompt>"` (new session, default)
   - `claude -c --dangerously-skip-permissions -p "<custom-prompt>"` (continue conversation with -c flag)
   - Custom shell command with `-e/--execute` or `--cmd` flags

## Command Line Options

- **No arguments**: Start new session with default prompt "continue"
- **Single argument**: Start new session with custom prompt (e.g., `claude-auto-resume "implement feature"`)
- **-p, --prompt**: Specify custom prompt with flag (e.g., `claude-auto-resume -p "write tests"`)
- **-c, --continue**: Continue previous conversation (adds -c flag to claude command)
- **-e, --execute**: Execute custom shell command after wait period (e.g., `claude-auto-resume -e "npm run dev"`)
- **--cmd**: Alias for -e/--execute (e.g., `claude-auto-resume --cmd "python app.py"`)
- **--test-mode**: [DEV] Simulate usage limit with specified wait time in seconds
- **-h, --help**: Show help message and usage examples
- **-v, --version**: Show version information
- **--check**: Show system check information

## Diagnose a limit without resuming

Run `./claude-auto-resume.sh --diagnose` or `.\claude-auto-resume.cmd --diagnose` on Windows in a trusted directory. Use the flag alone. It sends a real `check` prompt to Claude and may use quota. The probe requests no session persistence, disables built-in and MCP tools, and never passes the permission bypass flag. It does not wait for a reset, run your task, or post a report.

The command prints a single JSON object. Review it before sharing. It contains versions, platform, CLI exit code, detection format, limit type, status, reset epoch in seconds and current local UTC offset (`timezone`). It excludes raw output, credentials, prompts and session IDs. `parseSuccess` means that the parser found a usable reset time. A normal, unrestricted account can therefore return `false`. The diagnostic command exits successfully when it prints the report, even if the underlying CLI failed. Check `exitCode` and `status` in the JSON.

## Adapt to changed wording with your own error

If your version uses unfamiliar wording, create `~/.config/claude-auto-resume/.env` (Windows `$HOME\.config\claude-auto-resume\.env`). Paste **one five-hour limit error from your own CLI** after `LIMIT_EXAMPLE=` as plain UTF-8, without surrounding quotes. This is an illustration only.

```dotenv
LIMIT_EXAMPLE=Your usage window is full · available at 8:11pm (Europe/Warsaw)
```

Run `./claude-auto-resume.sh --check-example` or `.\claude-auto-resume.cmd --check-example` to validate it offline. No Claude account, network or quota is needed. A successful check confirms the syntax and timezone only. On the next normal run the script matches the exact text before the time and uses the **live** clock and zone. For example, a later `05:30 (Asia/Calcutta)` replaces both values. A live diagnostic reports `detectedFormat` as `example` when this fallback is used.

- Use a fixed prefix of at least eight characters followed by a single clock (`5am`, `5:30 PM`, `17:30`) and optionally `(Area/City)`. Without a zone the machine's local time applies. Only copy the error line. Omit terminal decorations, logs and secrets.
- Structured five-hour resets take priority. This fallback requires CLI exit 1 and rejects waits over five hours. Never use weekly, billing, authentication or context errors. Dates, countdowns, multiple clocks and changing prefixes are unsupported. A pasted example cannot verify what the error means.
- The file is read as data on each launch. The project directory's `.env` is ignored. A missing or invalid example leaves built-in detection available. Remove the line to disable the fallback.

## Session Types

### Start New Session (Default)
Uses `claude` without `-c` for fresh conversation:
```bash
claude-auto-resume                    # New session with "continue"
claude-auto-resume "new feature"      # New session with custom prompt
claude-auto-resume -p "write tests"   # New session with flag
```

### Continue Previous Conversation
Uses `claude -c` to continue the last conversation:
```bash
claude-auto-resume -c "keep going"           # Continue with custom prompt
claude-auto-resume -c -p "resume work"       # Continue with flag
```

### Execute Custom Commands
Execute any shell command after the wait period:
```bash
claude-auto-resume -e "npm run dev"                    # Start development server
claude-auto-resume --cmd "python app.py"               # Run Python application
claude-auto-resume -e "make build && ./app"            # Complex command with operators
claude-auto-resume -e "ls -la | grep '.js' | wc -l"    # Pipeline commands
claude-auto-resume -e "echo 'Step 1'; echo 'Step 2'"   # Multiple commands
```

### Development and Testing
Use the built-in test mode for development and validation:
```bash
claude-auto-resume --test-mode 5 -e "echo 'Test command'"    # Test with 5-second wait
claude-auto-resume --test-mode 10 --cmd "npm run test"       # Test build process
```

## Requirements

- **Claude CLI**: Must be installed and available in PATH
- **Standard Unix Tools**: `grep`, `date`, `sleep`, `awk` (usually pre-installed)
- **Windows**: PowerShell 5.1+ or PowerShell 7+ (when using the Windows script)

## Security Considerations

### Permission Bypass
This script uses `--dangerously-skip-permissions` to enable unattended operation. This means:

1. **No interactive prompts**: Claude will not ask for confirmation before executing commands
2. **Automatic execution**: File changes, system commands, and other operations run without user approval
3. **Trust requirement**: You must trust both the script and the prompt you provide

### Best Practices
- **Environment isolation**: Use only in development/testing environments
- **Prompt review**: Carefully craft prompts to limit scope (e.g., "continue implementing the login function in src/auth.js")
- **Command review**: Verify custom commands are safe and appropriate for your environment
- **Backup your work**: Ensure you have version control or backups before running
- **Monitor execution**: Check the output to understand what actions were taken
- **Limit scope**: Use specific prompts/commands rather than open-ended ones

## Error Handling

The script includes comprehensive error handling:

- **Exit Code 1**: Claude CLI execution failed
- **Exit Code 2**: Unable to extract valid resume timestamp
- **Exit Code 4**: Resume command execution failed

## Testing

```bash
# Syntax check
make test

# Or use bash directly
bash -n claude-auto-resume.sh
```

## Project Structure

```
claude-auto-resume/
├── claude-auto-resume.sh    # Main script
├── claude-auto-resume.ps1   # Windows PowerShell script
├── claude-auto-resume.cmd   # Windows wrapper
├── Makefile                 # Installation/uninstallation script
├── docs/                    # Project documentation
│   ├── architecture.md      # Architecture documentation
│   ├── prd.md              # Product requirements document
│   └── stories/            # User stories
├── CLAUDE.md               # Claude Code guide
├── README.md               # Project description (English)
└── README.zh.md            # Project description (中文)
```

## Roadmap

See our [Development Roadmap](docs/ROADMAP.md) for planned features and improvements, including:

- **Phase 1**: Core stability improvements (environment validation, error handling)
- **Phase 2**: Feature extensions (custom command execution, configuration options)
- **Phase 3**: User experience optimization (enhanced help, better time display)

## Contributing

1. Fork this repository
2. Create a feature branch (`git checkout -b feature/AmazingFeature`)
3. Commit your changes (`git commit -m 'Add some AmazingFeature'`)
4. Push to the branch (`git push origin feature/AmazingFeature`)
5. Create a Pull Request

Before contributing new features, please check our [roadmap](docs/ROADMAP.md) to ensure alignment with project goals.

## License

This project is licensed under the MIT License - see the [LICENSE](LICENSE) file for details

## Credits

- Original project and Bash implementation by terryso: https://github.com/terryso/claude-auto-resume
- Windows PowerShell port and Windows installation notes added in this fork

## Support

If you encounter issues or have suggestions:

1. Check existing [Issues](https://github.com/terryso/claude-auto-resume/issues)
2. Create a new Issue describing the problem
3. Or submit a Pull Request

## ⭐ Star History

[![Star History Chart](https://api.star-history.com/svg?repos=terryso/claude-auto-resume&type=Date)](https://www.star-history.com/#terryso/claude-auto-resume&Date)

---

**Note**: This tool depends on Claude CLI output format. If Claude CLI updates change the output format, the script may need to be updated.
