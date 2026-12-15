#!/usr/bin/env pwsh
<#!
.SYNOPSIS
  Auto-resume script for Claude CLI tasks (PowerShell port)
#>

$ErrorActionPreference = 'Stop'

$VERSION = '1.6.0-dev'
$DEFAULT_PROMPT = 'continue'
$USE_CONTINUE_FLAG = $false
$EXECUTE_MODE = $false
$CUSTOM_COMMAND = ''
$TEST_MODE = $false
$TEST_WAIT_SECONDS = 0

$script:CLEANUP_DONE = $false
$script:CLAUDE_PROCESS = $null

function Cleanup-Resources {
  if ($script:CLEANUP_DONE) { return }
  if ($script:CLAUDE_PROCESS -and -not $script:CLAUDE_PROCESS.HasExited) {
    try { $script:CLAUDE_PROCESS.Kill() } catch {}
    Start-Sleep -Seconds 1
    try { if (-not $script:CLAUDE_PROCESS.HasExited) { $script:CLAUDE_PROCESS.Kill() } } catch {}
  }
  $script:CLAUDE_PROCESS = $null
  $script:CLEANUP_DONE = $true
}

function On-CtrlC {
  Write-Host ""
  Write-Host "[INFO] Script interrupted by user (Ctrl+C)"
  Write-Host "[INFO] Cleaning up and exiting gracefully..."
  Cleanup-Resources
  exit 130
}

function Show-Help {
@"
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

EXAMPLES:
    claude-auto-resume "implement feature"
    claude-auto-resume -c "continue task"
    claude-auto-resume -p "write tests"
    claude-auto-resume -e "npm run dev"     # Executes after usage limit wait
    claude-auto-resume --cmd "python app.py"  # Executes after usage limit wait
    claude-auto-resume --test-mode 10 -e "echo test"  # [DEV] Test with 10s wait

WARNING: Uses --dangerously-skip-permissions. Use only in trusted environments.
WARNING: Custom command execution allows arbitrary shell commands. Use with caution.
"@ | Write-Host
}

function Check-NetworkConnectivity {
  try {
    if (Test-Connection -ComputerName 8.8.8.8 -Count 1 -Quiet -ErrorAction SilentlyContinue) { return $true }
    if (Test-Connection -ComputerName 1.1.1.1 -Count 1 -Quiet -ErrorAction SilentlyContinue) { return $true }
  } catch {}
  try {
    $null = Invoke-WebRequest -Uri 'https://www.google.com' -UseBasicParsing -TimeoutSec 5
    return $true
  } catch {}
  return $false
}

function Validate-ClaudeCLI {
  $cmd = Get-Command claude -ErrorAction SilentlyContinue
  if (-not $cmd) {
    Write-Host "[ERROR] Claude CLI not found. Please install Claude CLI first."
    Write-Host "[SUGGESTION] Visit https://claude.ai/code for installation instructions."
    Write-Host "[DEBUG] Searched PATH for 'claude' command"
    exit 1
  }
  try {
    $help = & claude --help 2>$null
    if ($help -notmatch 'dangerously-skip-permissions') {
      Write-Host "[WARNING] Your Claude CLI version may not support --dangerously-skip-permissions flag."
      Write-Host "[SUGGESTION] This script requires a recent version of Claude CLI. Please consider updating."
      Write-Host "[DEBUG] Run 'claude --help' to see available options"
      Write-Host "The script will continue but may fail during execution."
    }
  } catch {
    Write-Host "[WARNING] Unable to check claude --help. Continuing."
  }
}

function Invoke-ProcessWithTimeout {
  param(
    [string]$FilePath,
    [string[]]$Arguments,
    [int]$TimeoutSeconds = 300
  )

  $psi = New-Object System.Diagnostics.ProcessStartInfo
  $psi.FileName = $FilePath
  if ($null -ne $psi.ArgumentList) {
    foreach ($item in $Arguments) { $psi.ArgumentList.Add($item) }
  } else {
    # Windows PowerShell 5.1 lacks ArgumentList. Escape backslashes before
    # embedded quotes and double trailing backslashes inside quoted arguments.
    $psi.Arguments = (($Arguments | ForEach-Object {
      '"' + ($_ -replace '(\\*)"', '$1$1\"' -replace '(\\+)$', '$1$1') + '"'
    }) -join ' ')
  }
  $psi.RedirectStandardOutput = $true
  $psi.RedirectStandardError = $true
  $psi.StandardOutputEncoding = [Text.Encoding]::UTF8
  $psi.StandardErrorEncoding = [Text.Encoding]::UTF8
  $psi.UseShellExecute = $false
  $psi.CreateNoWindow = $true

  $p = New-Object System.Diagnostics.Process
  $p.StartInfo = $psi
  $null = $p.Start()
  $script:CLAUDE_PROCESS = $p

  # Drain both pipes while the process runs. Verbose NDJSON can fill a pipe.
  $stdout = $p.StandardOutput.ReadToEndAsync()
  $stderr = $p.StandardError.ReadToEndAsync()
  if ($TimeoutSeconds -le 0) {
    $p.WaitForExit()
  } elseif (-not $p.WaitForExit($TimeoutSeconds * 1000)) {
    try { $p.Kill() } catch {}
    return @{ ExitCode = 124; Output = '' }
  }
  $outputText = $stdout.GetAwaiter().GetResult()
  $errorText = $stderr.GetAwaiter().GetResult()
  if ($errorText) { $outputText += "`n" + $errorText }
  return @{ ExitCode = $p.ExitCode; Output = $outputText }
}

function Execute-CustomCommand {
  param([string]$Command)

  Write-Host "WARNING: About to execute custom command: '$Command'"
  Write-Host "WARNING: This command will be executed with full shell privileges."
  Write-Host "WARNING: Press Ctrl+C within 5 seconds to cancel..."
  for ($i = 5; $i -ge 1; $i--) {
    Write-Host -NoNewline ("`rExecuting in {0} seconds... " -f $i)
    Start-Sleep -Seconds 1
  }
  Write-Host "`rExecuting custom command...                    "

  $start = Get-Date
  Write-Host "Executing: $Command"
  Write-Host "===================="

  $proc = Start-Process -FilePath 'cmd.exe' -ArgumentList @('/c', $Command) -Wait -PassThru
  $exitCode = $proc.ExitCode

  $duration = (Get-Date) - $start
  Write-Host "===================="
  Write-Host "Command completed with exit code: $exitCode"
  Write-Host ("Execution time: {0} seconds" -f [int]$duration.TotalSeconds)

  if ($exitCode -eq 0) {
    Write-Host "Custom command executed successfully."
  } else {
    Write-Host "Custom command failed with exit code: $exitCode"
    Write-Host "[HINT] Check the command syntax and permissions."
    Write-Host "[DEBUG] Command: $Command"
  }

  return $exitCode
}

# Inspect only the latest rate event, terminal error and non-JSON diagnostics.
function ConvertFrom-UsageCheck {
  param([string]$Raw, [long]$Now, $Diagnostic)
  $info = $null
  $result = $null
  $plain = @()
  foreach ($line in ($Raw -split '\r?\n')) {
    if ($line -notmatch '^\s*[\[{]') { $plain += $line; continue }
    try { $event = ConvertFrom-Json -InputObject $line -ErrorAction Stop }
    catch { continue }
    if ($event.type -eq 'rate_limit_event') { $info = $event.rate_limit_info }
    if ($event.type -eq 'result') { $result = $event }
  }
  if ($null -ne $Diagnostic) {
    if ($info.status -is [string] -and $info.status -cmatch '\A(allowed|allowed_warning|rejected)\z') {
      $Diagnostic.status = $info.status
    }
    if ($info.rateLimitType -is [string] -and $info.rateLimitType -cmatch '\A(five_hour|seven_day|seven_day_opus|seven_day_sonnet|overage)\z') {
      $Diagnostic.limitType = $info.rateLimitType
    }
  }
  if ($result.is_error -eq $false -and $result.subtype -eq 'success') { return '' }
  if ($info.isUsingOverage -eq $true -or
      ($info.rateLimitType -eq 'five_hour' -and $info.status -in @('allowed', 'allowed_warning'))) { return '' }
  if ($info.status -eq 'rejected') {
    if ($info.rateLimitType -match '^(seven_day|overage)') { return '' }
    $five = $info.unifiedWindows.five_hour
    $candidates = @()
    if ($info.rateLimitType -eq 'five_hour') { $candidates += $info.resetsAt }
    if ((!$info.rateLimitType -or $info.rateLimitType -eq 'five_hour') -and $five.status -eq 'rejected') {
      $candidates += $five.resetsAt
    }
    foreach ($ts in $candidates) {
      if (($ts -is [int] -or $ts -is [long]) -and $ts -ge $Now -and $ts -le ($Now + 18000)) {
        if ($null -ne $Diagnostic) {
          $Diagnostic.detectedFormat = 'structured'
          $Diagnostic.limitType = 'five_hour'
        }
        return "Claude AI usage limit reached|$ts"
      }
    }
  }
  if ($result.is_error -eq $true -or ($result.subtype -and $result.subtype -ne 'success')) {
    $plain = @($result.result) + @($result.errors) + $plain
  }
  return (($plain | Where-Object { $_ -is [string] }) -join "`n")
}

function Invoke-UsageCheck {
  param($Diagnostic)
  $extra = @()
  if ($null -ne $Diagnostic) {
    $extra = @('--no-session-persistence', '--tools', '', '--disallowedTools', 'mcp__*')
  }
  $res = Invoke-ProcessWithTimeout -FilePath 'claude' -Arguments (@('-p','check','--output-format','stream-json','--verbose') + $extra) -TimeoutSeconds 300
  if ($res.ExitCode -ne 0 -and $res.ExitCode -ne 124 -and
      $res.Output -match '(?im)^(error: )?(unknown|unsupported|invalid) (option|argument|value).*(--output-format|stream-json|--verbose)') {
    return Invoke-ProcessWithTimeout -FilePath 'claude' -Arguments (@('-p','check') + $extra) -TimeoutSeconds 300
  }
  if ($res.Output) {
    $res.Output = ConvertFrom-UsageCheck -Raw $res.Output -Now (Get-CurrentEpoch) -Diagnostic $Diagnostic
    if (-not $res.Output) { $res.Output = 'No actionable five-hour limit in CLI events.' }
  }
  return $res
}

# Parse only the clock and optional zone. Compare the rest of each line
# literally. Never evaluate, interpolate or run the contents of the file.
function Split-LimitExample {
  param([string]$Line)
  if ($Line -notmatch '^(.+[^0-9:])([0-9]{1,2})(?::([0-9]{2}))?\s*(am|pm)?(\s*\([A-Za-z0-9_+./-]+\))?\.?\s*$') { return }
  $hour = [int]$Matches[2]
  $minute = $Matches[3]
  $period = $Matches[4]
  $zone = $Matches[5]
  if (!$period) {
    if (!$minute -or $hour -ge 24) { return }
    $period = if ($hour -ge 12) { 'pm' } else { 'am' }
    $hour = ($hour + 11) % 12 + 1
  }
  if (!$minute) { $minute = '00' }
  return @{ Prefix = $Matches[1]; Reset = "5-hour limit reached resets ${hour}:$minute$period$zone" }
}

function Read-LimitExample {
  $file = $env:CLAUDE_AUTO_RESUME_CONFIG
  if (!$file) { $file = Join-Path $HOME '.config/claude-auto-resume/.env' }
  try {
    if (!(Test-Path -LiteralPath $file -PathType Leaf)) { return }
    $lines = @(Get-Content -LiteralPath $file -Encoding UTF8 | Where-Object { $_.StartsWith('LIMIT_EXAMPLE=', [StringComparison]::Ordinal) })
    if ($lines.Count -ne 1) { return }
    $sample = Split-LimitExample -Line ($lines[0].Substring('LIMIT_EXAMPLE='.Length))
    if (!$sample -or $sample.Prefix.Length -lt 8) { return }
    if ($sample.Prefix -match 'week|daily|monthly|7.day|overage|context|token|auth|tomorrow| (in|on) +$|[0-9](:[0-9]|\s*(am|pm))|[0-9]{4}-[0-9]|\u6bcf\u5468|\u672c\u5468|\u6bcf\u6708|\u6bcf\u65e5|\u660e\u5929') { return }
    $null = Extract-NewFormatTimestamp -ClaudeOutput $sample.Reset
    return $sample.Prefix
  } catch { return }
}

function Resolve-UsageMessage {
  param([string]$ClaudeOutput, [int]$ExitCode)
  if ($ExitCode -eq 1 -and $script:ExamplePrefix -and !$ClaudeOutput.StartsWith('Claude AI usage limit reached|')) {
    foreach ($line in ($ClaudeOutput -split '\r?\n')) {
      if (!$line.StartsWith($script:ExamplePrefix, [StringComparison]::Ordinal)) { continue }
      $live = Split-LimitExample $line
      if ($live -and $live.Prefix.Equals($script:ExamplePrefix, [StringComparison]::Ordinal)) {
        return "example $($live.Reset)"
      }
      return 'example 5-hour limit reached resets invalid'
    }
  }
  return Get-LimitMessage -ClaudeOutput $ClaudeOutput
}

function Get-LimitMessage {
  param([string]$ClaudeOutput)
  $pattern = '(?i)(Claude AI usage limit reached\||([0-9]+-hour|usage) limit reached.*resets|hit your ((session|5-hour) )?limit.*resets)'
  foreach ($line in ($ClaudeOutput -split '\r?\n')) {
    if ($line -match 'weekly|monthly|daily|7.day|context limit') { continue }
    if ($line -match $pattern) { return $line }
  }
  return ''
}

function Extract-OldFormatTimestamp {
  param([string]$ClaudeOutput)
  $m = [regex]::Match($ClaudeOutput, 'Claude AI usage limit reached\|([1-9][0-9]{0,11})(?:\s|$)', 'IgnoreCase')
  if (-not $m.Success) { throw "Invalid legacy usage-limit timestamp: $ClaudeOutput" }
  return [int64]$m.Groups[1].Value
}

function Resolve-ResetTimeZone {
  param([string]$Id)
  if ([string]::IsNullOrWhiteSpace($Id)) { return [TimeZoneInfo]::Local }

  # Resolve aliases before native IANA lookup. .NET 6+ can also resolve
  # IANA IDs on Windows when ICU is available.
  if ($Id -eq 'Asia/Calcutta') { $Id = 'Asia/Kolkata' }
  try { return [TimeZoneInfo]::FindSystemTimeZoneById($Id) }
  catch [System.TimeZoneNotFoundException] {}
  catch [System.InvalidTimeZoneException] {}

  # Windows PowerShell 5.1 (.NET Framework) understands Windows IDs only.
  # Explicit fallback for the zones reported in #26/#27 and common zones.
  # Never silently substitute the machine's timezone for unsupported IDs.
  $windowsZones = @{
    'America/New_York' = 'Eastern Standard Time'
    'America/Chicago' = 'Central Standard Time'
    'America/Denver' = 'Mountain Standard Time'
    'America/Los_Angeles' = 'Pacific Standard Time'
    'Asia/Kolkata' = 'India Standard Time'
    'Asia/Shanghai' = 'China Standard Time'
    'Asia/Tokyo' = 'Tokyo Standard Time'
    'Europe/Warsaw' = 'Central European Standard Time'
    'Europe/Paris' = 'Romance Standard Time'
    'Europe/Rome' = 'W. Europe Standard Time'
    'Pacific/Auckland' = 'New Zealand Standard Time'
    'Europe/London' = 'GMT Standard Time'
    'UTC' = 'UTC'
    'Etc/UTC' = 'UTC'
  }
  if ($windowsZones.ContainsKey($Id)) {
    try { return [TimeZoneInfo]::FindSystemTimeZoneById($windowsZones[$Id]) }
    catch [System.TimeZoneNotFoundException] {}
    catch [System.InvalidTimeZoneException] {}
  }
  throw "Unsupported reset timezone: $Id. Use PowerShell 7 with ICU/tzdata or update the timezone mapping."
}

function Extract-NewFormatTimestamp {
  param(
    [string]$ClaudeOutput,
    [DateTimeOffset]$Now = [DateTimeOffset]::UtcNow
  )

  $m = [regex]::Match($ClaudeOutput, 'resets\s+(\d{1,2})(?::(\d{2}))?\s*(am|pm)(?:\s*\(([^()]*)\))?(?:\s|[.,]|$)', 'IgnoreCase')
  if (-not $m.Success) { throw "Invalid reset time: $ClaudeOutput" }

  $hour = [int]$m.Groups[1].Value
  $minute = 0
  if ($m.Groups[2].Success) { $minute = [int]$m.Groups[2].Value }
  if ($hour -lt 1 -or $hour -gt 12 -or $minute -gt 59) {
    throw "Reset time outside 12-hour clock range: $ClaudeOutput"
  }
  $hour = $hour % 12
  if ($m.Groups[3].Value -ieq 'pm') { $hour += 12 }

  $zoneId = $m.Groups[4].Value
  if ($ClaudeOutput.Contains('(') -and [string]::IsNullOrWhiteSpace($zoneId)) {
    throw "Invalid reset timezone: $ClaudeOutput"
  }
  $zone = Resolve-ResetTimeZone -Id $zoneId
  $localNow = [TimeZoneInfo]::ConvertTime($Now, $zone)
  $wall = [DateTime]::SpecifyKind($localNow.Date.AddHours($hour).AddMinutes($minute), [DateTimeKind]::Unspecified)
  # Convert wall clock to a UTC instant, respecting the zone's DST rules.
  if ($zone.IsInvalidTime($wall)) { throw "Nonexistent reset time in $($zone.Id): $wall" }
  $utc = [TimeZoneInfo]::ConvertTimeToUtc($wall, $zone)
  if ($utc -lt $Now.UtcDateTime) {
    $wall = $wall.AddDays(1)
    if ($zone.IsInvalidTime($wall)) { throw "Nonexistent reset time in $($zone.Id): $wall" }
    $utc = [TimeZoneInfo]::ConvertTimeToUtc($wall, $zone)
  }
  if ($ClaudeOutput.StartsWith('example 5-hour ') -and $utc -gt $Now.UtcDateTime.AddHours(5)) {
    throw 'Example match exceeds the five-hour window.'
  }
  return ([DateTimeOffset]$utc).ToUnixTimeSeconds()
}

function Get-CurrentEpoch {
  return [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
}

# Whitelisted report only. Never include raw CLI lines or exception messages.
function Write-UsageDiagnostic {
  $platform = 'windows'
  if ($IsMacOS) { $platform = 'darwin' }
  if ($IsLinux) { $platform = 'linux' }
  $report = [ordered]@{
    scriptVersion = $VERSION
    claudeVersion = 'unknown'
    platform = $platform
    exitCode = 127
    detectedFormat = 'none'
    limitType = 'unknown'
    status = 'cli_unavailable'
    resetsAt = $null
    timezone = [DateTimeOffset]::Now.ToString('zzz').Replace(':','')
    parseSuccess = $false
  }
  try {
    $versionProbe = Invoke-ProcessWithTimeout -FilePath 'claude' -Arguments @('--version') -TimeoutSeconds 10
    if ($versionProbe.Output -match '^v?([0-9]{1,4}\.[0-9]{1,4}\.[0-9]{1,4})(?:\s|$)') {
      $report.claudeVersion = $Matches[1]
    }
    $report.status = 'probe_failed'
    $res = Invoke-UsageCheck -Diagnostic $report
    $report.exitCode = [int]$res.ExitCode
    $message = Resolve-UsageMessage -ClaudeOutput $res.Output -ExitCode $res.ExitCode
    if ($res.ExitCode -eq 124) {
      $report.status = 'timeout'
    } elseif ($message) {
      $report.status = 'invalid_reset'
      if ($message -match 'Claude AI usage limit reached\|') {
        if ($report.detectedFormat -ne 'structured') { $report.detectedFormat = 'legacy' }
        $report.resetsAt = Extract-OldFormatTimestamp -ClaudeOutput $message
      } else {
        $report.detectedFormat = if ($message.StartsWith('example 5-hour ')) { 'example' } else { 'text' }
        $report.resetsAt = Extract-NewFormatTimestamp -ClaudeOutput $message -Now ([DateTimeOffset]::FromUnixTimeSeconds((Get-CurrentEpoch)))
        if ($message -match 'session|5-hour') { $report.limitType = 'five_hour' }
      }
      $report.parseSuccess = $true
      $report.status = 'rejected'
    } elseif ($report.status -eq 'probe_failed' -and $res.ExitCode -eq 0 -and $res.Output) {
      $report.status = 'no_limit_detected'
    }
  } catch {
    # Preserve the last safe status without emitting the exception.
    $report.resetsAt = $null
  }
  $report | ConvertTo-Json -Compress
}

# Keep the production decision path callable for offline integration tests.
function Invoke-Main {
try {
  $script:ExamplePrefix = Read-LimitExample
  if ($args -contains '--check-example') {
    if ($args.Count -ne 1 -or !$script:ExamplePrefix) {
      Write-Host '[ERROR] Use --check-example alone with one valid LIMIT_EXAMPLE ending in a reset clock and optional (Area/City).'
      exit 2
    }
    Write-Host 'LIMIT_EXAMPLE accepted offline. Only the live clock and timezone will be used.'
    exit 0
  }
  if ($args -contains '--diagnose') {
    if ($args.Count -ne 1) { Write-Host '[ERROR] Use --diagnose alone.'; exit 2 }
    Write-UsageDiagnostic
    exit 0
  }
  # Parse args
  $CUSTOM_PROMPT = $DEFAULT_PROMPT

  for ($i = 0; $i -lt $args.Count; $i++) {
    $arg = $args[$i]
    switch ($arg) {
      '-p' {
        if ($i + 1 -ge $args.Count) { Write-Host "[ERROR] Option $arg requires a prompt argument."; exit 1 }
        $CUSTOM_PROMPT = $args[$i + 1]; $i++
      }
      '--prompt' {
        if ($i + 1 -ge $args.Count) { Write-Host "[ERROR] Option $arg requires a prompt argument."; exit 1 }
        $CUSTOM_PROMPT = $args[$i + 1]; $i++
      }
      '-c' { $USE_CONTINUE_FLAG = $true }
      '--continue' { $USE_CONTINUE_FLAG = $true }
      '-e' {
        if ($i + 1 -ge $args.Count) { Write-Host "[ERROR] Option $arg requires a command argument."; exit 1 }
        $EXECUTE_MODE = $true; $CUSTOM_COMMAND = $args[$i + 1]; $i++
      }
      '--execute' {
        if ($i + 1 -ge $args.Count) { Write-Host "[ERROR] Option $arg requires a command argument."; exit 1 }
        $EXECUTE_MODE = $true; $CUSTOM_COMMAND = $args[$i + 1]; $i++
      }
      '--cmd' {
        if ($i + 1 -ge $args.Count) { Write-Host "[ERROR] Option $arg requires a command argument."; exit 1 }
        $EXECUTE_MODE = $true; $CUSTOM_COMMAND = $args[$i + 1]; $i++
      }
      '-h' { Show-Help; exit 0 }
      '--help' { Show-Help; exit 0 }
      '-v' { Write-Host "claude-auto-resume v$VERSION"; exit 0 }
      '--version' { Write-Host "claude-auto-resume v$VERSION"; exit 0 }
      '--test-mode' {
        if ($i + 1 -ge $args.Count -or -not ($args[$i + 1] -match '^[0-9]+$')) {
          Write-Host "[ERROR] Option $arg requires a valid number of seconds."; exit 1
        }
        $TEST_MODE = $true
        $TEST_WAIT_SECONDS = [int]$args[$i + 1]
        $i++
      }
      '--check' {
        Write-Host "claude-auto-resume v$VERSION - System Check"
        Write-Host "================================================"
        Write-Host ""
        Write-Host "Script Information:"
        Write-Host "  Version: $VERSION"
        Write-Host "  Location: $PSCommandPath"
        Write-Host ""
        Write-Host "Claude CLI Information:"
        $cmd = Get-Command claude -ErrorAction SilentlyContinue
        if ($cmd) {
          Write-Host "  Status: Available"
          Write-Host "  Location: $($cmd.Source)"
          $ver = & claude --version 2>$null
          if (-not $ver) { $ver = 'Unknown' }
          Write-Host "  Version: $ver"
          $help = & claude --help 2>$null
          if ($help -match 'dangerously-skip-permissions') {
            Write-Host "  --dangerously-skip-permissions: Supported"
          } else {
            Write-Host "  --dangerously-skip-permissions: Not supported"
          }
        } else {
          Write-Host "  Status: Not found"
          Write-Host "  [ERROR] Claude CLI not found in PATH"
        }
        Write-Host ""
        Write-Host "System Compatibility:"
        Write-Host "  OS: $([System.Environment]::OSVersion.VersionString)"
        Write-Host "  Architecture: $env:PROCESSOR_ARCHITECTURE"
        Write-Host "  Shell: $($PSVersionTable.PSEdition) PowerShell $($PSVersionTable.PSVersion)"
        Write-Host ""
        Write-Host "Network Utilities:"
        if (Get-Command curl -ErrorAction SilentlyContinue) { $curlStatus = 'Available' } else { $curlStatus = 'Not found' }
        if (Get-Command wget -ErrorAction SilentlyContinue) { $wgetStatus = 'Available' } else { $wgetStatus = 'Not found' }
        Write-Host "  ping: Available"
        Write-Host "  curl: $curlStatus"
        Write-Host "  wget: $wgetStatus"
        Write-Host ""
        Write-Host "Environment Validation:"
        if ($cmd) { $cliStatus = 'Available' } else { $cliStatus = 'Not found' }
        Write-Host "  Claude CLI: $cliStatus"
        Write-Host -NoNewline "  Network connectivity: "
        if (Check-NetworkConnectivity) { Write-Host "Connected" } else { Write-Host "Failed" }
        exit 0
      }
      default {
        if ($arg -like '-*') {
          Write-Host "Unknown option: $arg"
          Show-Help
          exit 1
        }
        $CUSTOM_PROMPT = $arg
      }
    }
  }

  if ($EXECUTE_MODE -and $USE_CONTINUE_FLAG) {
    Write-Host "[ERROR] Cannot use both custom command execution (-e/--execute/--cmd) and continue flag (-c/--continue)."
    Write-Host "[HINT] Choose either Claude conversation continuation or custom command execution."
    Write-Host "[SUGGESTION] Use 'claude-auto-resume --help' to see usage examples."
    exit 1
  }

  if ($EXECUTE_MODE -and [string]::IsNullOrWhiteSpace($CUSTOM_COMMAND)) {
    Write-Host "[ERROR] Custom command cannot be empty when using execute mode."
    Write-Host "[HINT] Provide a command to execute after -e/--execute/--cmd flag."
    Write-Host "[SUGGESTION] Example: claude-auto-resume -e 'npm run dev'"
    exit 1
  }

  if (-not $EXECUTE_MODE) {
    Validate-ClaudeCLI
  }

  Write-Host "Checking network connectivity..."
  if (-not (Check-NetworkConnectivity)) {
    Write-Host "[ERROR] Network connectivity check failed."
    Write-Host "[HINT] Claude CLI requires internet connection to function properly."
    Write-Host "[SUGGESTION] Please check your internet connection and try again."
    Write-Host "[DEBUG] Tested: ping 8.8.8.8, ping 1.1.1.1, and HTTPS connectivity"
    exit 3
  }
  Write-Host "Network connectivity confirmed."

  # Run claude check with timeout
  $CLAUDE_OUTPUT = ''
  $RET_CODE = 0

  if ($EXECUTE_MODE) {
    Write-Host "Execute mode detected. Checking for usage limits..."
    Write-Host "[INFO] This check may take 1-2 minutes depending on network conditions..."
    if (Get-Command claude -ErrorAction SilentlyContinue) {
      $res = Invoke-UsageCheck
      $RET_CODE = $res.ExitCode
      $CLAUDE_OUTPUT = $res.Output
    } else {
      Write-Host "[WARNING] Claude CLI not found. Skipping usage limit check in execute mode."
      $RET_CODE = 0
      $CLAUDE_OUTPUT = ''
    }
  } else {
    Write-Host "Executing Claude CLI command..."
    Write-Host "[INFO] This check may take 1-2 minutes depending on network conditions..."
    $res = Invoke-UsageCheck
    $RET_CODE = $res.ExitCode
    $CLAUDE_OUTPUT = $res.Output
  }

  if ($RET_CODE -eq 124) {
    if ($EXECUTE_MODE) {
      Write-Host "[WARNING] Claude CLI operation timed out after 300 seconds in execute mode."
      exit 3
    } else {
      Write-Host "[ERROR] Claude CLI operation timed out after 300 seconds."
      Write-Host "[HINT] This may indicate network issues or Claude service problems."
      Write-Host "[SUGGESTION] Try again in a few minutes, or check Claude service status."
      Write-Host "[DEBUG] Command executed: claude -p 'check'"
      exit 3
    }
  }

  if (-not $CLAUDE_OUTPUT -and $RET_CODE -eq 0 -and -not $EXECUTE_MODE) {
    Write-Host "[ERROR] Claude CLI returned empty output unexpectedly."
    Write-Host "[HINT] This may indicate Claude CLI installation or configuration issues."
    Write-Host "[SUGGESTION] Try running 'claude --help' to verify CLI is working properly."
    Write-Host "[DEBUG] Command succeeded but returned no output"
    exit 5
  }

  $LIMIT_MSG = Resolve-UsageMessage -ClaudeOutput $CLAUDE_OUTPUT -ExitCode $RET_CODE

  if ($TEST_MODE) {
    Write-Host "[TEST MODE] Simulating usage limit with ${TEST_WAIT_SECONDS} seconds wait time..."
    $LIMIT_MSG = 'Claude AI usage limit reached|simulated'
  }

  if ($LIMIT_MSG) {
    if ($TEST_MODE) {
      $nowTs = (Get-CurrentEpoch)
      $resumeTs = $nowTs + $TEST_WAIT_SECONDS
      $waitSeconds = $TEST_WAIT_SECONDS
    } else {
      try {
        if ($LIMIT_MSG -match 'Claude AI usage limit reached\|') {
          $resumeTs = Extract-OldFormatTimestamp -ClaudeOutput $LIMIT_MSG
        } else {
          $resumeTs = Extract-NewFormatTimestamp -ClaudeOutput $LIMIT_MSG -Now ([DateTimeOffset]::FromUnixTimeSeconds((Get-CurrentEpoch)))
        }
      } catch {
        Write-Host "[ERROR] Unable to determine a valid reset time. Not resuming."
        Write-Host "[DEBUG] $($_.Exception.Message)"
        exit 2
      }
      $nowTs = (Get-CurrentEpoch)
      $waitSeconds = [int]($resumeTs - $nowTs)
    }

    if ($waitSeconds -le 0) {
      Write-Host "Resume time has arrived. Retrying now."
    } else {
      $resumeTime = [DateTimeOffset]::FromUnixTimeSeconds($resumeTs).LocalDateTime
      Write-Host ("Claude usage limit detected. Waiting until {0:yyyy-MM-dd HH:mm:ss}..." -f $resumeTime)
      while ($waitSeconds -gt 0) {
        $h = [Math]::Floor($waitSeconds / 3600)
        $m = [Math]::Floor(($waitSeconds % 3600) / 60)
        $s = [int]($waitSeconds % 60)
        Write-Host -NoNewline ("`rResuming in {0:00}:{1:00}:{2:00}..." -f $h, $m, $s)
        Start-Sleep -Seconds 1
        $nowTs = (Get-CurrentEpoch)
        $waitSeconds = [int]($resumeTs - $nowTs)
      }
      Write-Host "`rResume time has arrived. Retrying now.           "
    }

    Start-Sleep -Seconds 10

    if (-not $EXECUTE_MODE) {
      Write-Host "Re-checking network connectivity before resuming..."
      if (-not (Check-NetworkConnectivity)) {
        Write-Host "[ERROR] Network connectivity lost during wait period."
        Write-Host "[SUGGESTION] Please check your internet connection and run the script again."
        exit 3
      }
    }

    if ($EXECUTE_MODE) {
      Write-Host "Executing custom command after wait period..."
      $exitCode2 = Execute-CustomCommand -Command $CUSTOM_COMMAND
      if ($exitCode2 -ne 0) {
        Write-Host "[ERROR] Custom command failed with exit code: $exitCode2"
        Write-Host "[HINT] Check the command syntax and permissions."
        Write-Host "[DEBUG] Command: $CUSTOM_COMMAND"
        exit 4
      }
      Write-Host "Custom command has been executed successfully."
    } else {
      if ($USE_CONTINUE_FLAG) {
        Write-Host "Automatically continuing previous Claude conversation with prompt: '$CUSTOM_PROMPT'"
        $res2 = Invoke-ProcessWithTimeout -FilePath 'claude' -Arguments @('-c','--dangerously-skip-permissions','-p',"$CUSTOM_PROMPT") -TimeoutSeconds 0
      } else {
        Write-Host "Automatically starting new Claude session with prompt: '$CUSTOM_PROMPT'"
        $res2 = Invoke-ProcessWithTimeout -FilePath 'claude' -Arguments @('--dangerously-skip-permissions','-p',"$CUSTOM_PROMPT") -TimeoutSeconds 0
      }
      $RET_CODE2 = $res2.ExitCode
      $CLAUDE_OUTPUT2 = $res2.Output

      if ($RET_CODE2 -ne 0) {
        Write-Host "[ERROR] Claude CLI failed after resume."
        Write-Host "[HINT] This may indicate authentication issues or service problems."
        Write-Host "[SUGGESTION] Try running 'claude --help' to verify CLI is working properly."
        Write-Host "[DEBUG] Exit code: $RET_CODE2"
        Write-Host "[DEBUG] Output: $CLAUDE_OUTPUT2"
        exit 4
      }
      Write-Host "Task has been automatically resumed and completed."
      Write-Host "CLAUDE_OUTPUT:"
      Write-Host $CLAUDE_OUTPUT2
    }

    exit 0
  }

  if ($RET_CODE -ne 0) {
    Write-Host "[ERROR] Claude CLI execution failed."
    Write-Host "[HINT] This may indicate authentication, network, or service issues."
    Write-Host "[SUGGESTION] Check your Claude CLI authentication and try again."
    Write-Host "[DEBUG] Exit code: $RET_CODE"
    Write-Host "[DEBUG] Command executed: claude -p 'check'"
    Write-Host "[DEBUG] No supported reset time found in the CLI response."
    exit 1
  }

  if ($EXECUTE_MODE) {
    Write-Host "No usage limit detected. Custom command will only execute after a usage limit wait period."
    Write-Host "Since there is no usage limit, the custom command will not be executed."
    Write-Host "Use claude-auto-resume in execute mode only when you expect usage limits."
    exit 0
  }

  Write-Host "No waiting required. Task completed."
  exit 0
}
finally {
  Cleanup-Resources
}
}

# Dot-sourcing exposes only functions to tests, without CLI or event side effects.
if ($MyInvocation.InvocationName -eq '.') { return }

# Trap Ctrl+C
$null = Register-EngineEvent -SourceIdentifier Console_CancelKeyPress -Action {
  On-CtrlC
}

Invoke-Main @args
