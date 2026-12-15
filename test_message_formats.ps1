param([switch]$DiagnosticRun, [switch]$PipeTest, [switch]$MockRun, [string]$Prompt = 'test', [switch]$ContinueSession)

$ErrorActionPreference = 'Stop'
. "$PSScriptRoot/claude-auto-resume.ps1"

if ($PipeTest) {
    [Console]::Out.WriteLine(('x' * 131072))
    [Console]::Error.WriteLine(('y' * 131072))
    [Console]::Out.WriteLine("prompt=[$Prompt]")
    exit 1
}

if ($MockRun) {
    $script:Clock = [long]$env:MOCK_NOW
    function Get-CurrentEpoch { return $script:Clock }
    function Check-NetworkConnectivity { return $true }
    function Validate-ClaudeCLI {}
    function Start-Sleep {
        param([int]$Seconds)
        if ($DiagnosticRun) { throw 'Diagnostic attempted to sleep' }
        $script:Clock += $Seconds
        if ($script:Clock -gt ([long]$env:MOCK_NOW + 12)) { throw 'Excessive wait' }
    }
    function Invoke-ProcessWithTimeout {
        param([string]$FilePath, [string[]]$Arguments, [int]$TimeoutSeconds)
        if ($Arguments[0] -eq '--version') { return @{ExitCode=0; Output='2.1.347 (SENSITIVE)'} }
        if ($Arguments.Count -ge 2 -and $Arguments[0] -eq '-p' -and $Arguments[1] -eq 'check') {
            $wanted = '-p check --output-format stream-json --verbose'
            if ($DiagnosticRun) { $wanted += ' --no-session-persistence --tools  --disallowedTools mcp__*' }
            if (($Arguments -join ' ') -ne $wanted) { throw 'Missing stream arguments' }
            Add-Content -LiteralPath $env:MOCK_CALLS -Value 'check'
            return @{ ExitCode = [int]$env:MOCK_RC; Output = $env:MOCK_OUTPUT }
        }
        Add-Content -LiteralPath $env:MOCK_CALLS -Value ('resume|' + ($Arguments -join '|'))
        Add-Content -LiteralPath $env:MOCK_CALLS -Value "clock|$script:Clock"
        return @{ ExitCode = 0; Output = 'mock resumed' }
    }
    if ($DiagnosticRun) { Invoke-Main --diagnose }
    if ($ContinueSession) { Invoke-Main -c $Prompt }
    else { Invoke-Main $Prompt }
    throw 'Production main returned without exiting'
}


function Assert-Epoch {
    param([string]$Message, [long]$Now, [long]$Expected)
    $detected = Get-LimitMessage -ClaudeOutput $Message
    if (-not $detected) { throw "Not detected: $Message" }
    $actual = Extract-NewFormatTimestamp -ClaudeOutput $detected -Now ([DateTimeOffset]::FromUnixTimeSeconds($Now))
    if ($actual -ne $Expected) { throw "Expected $Expected, got $actual for $Message" }
    Write-Host "PASS: $Message -> $actual"
}

Assert-Epoch "You've hit your session limit · resets 8pm (America/New_York)" 1796947200 1796950800
Assert-Epoch "You've hit your session limit · resets 5:30am (Asia/Calcutta)" 1796947198 1796947200
Assert-Epoch "You've hit your session limit · resets 5:30am (Asia/Kolkata)" 1796947201 1797033600
Assert-Epoch "You've hit your session limit · resets 4:20am (Europe/Warsaw)" 1796947200 1796959200
Assert-Epoch "You've hit your limit · resets 04:20AM (Europe/Warsaw)" 1796947200 1796959200
Assert-Epoch "5-hour limit reached · resets 12am (UTC)" 1796947200 1796947200
Assert-Epoch "5-hour limit reached · resets 12pm (UTC)" 1796947200 1796990400
Assert-Epoch "You've hit your session limit · resets 8am (America/New_York)" 1772892000 1772971200
Assert-Epoch "You've hit your 5-hour limit · resets 12:10pm (America/Denver)" 1796947200 1797016200
Assert-Epoch "You've hit your 5-hour limit · resets 10:30pm (Europe/Rome)." 1796947200 1797024600
# Preserve no-zone semantics: use the machine's actual zone intentionally.
$now = [DateTimeOffset]::FromUnixTimeSeconds(1796947200)
$local = [TimeZoneInfo]::ConvertTime($now, [TimeZoneInfo]::Local)
$wall = [DateTime]::SpecifyKind($local.Date.AddHours(12), [DateTimeKind]::Unspecified)
$utc = [TimeZoneInfo]::ConvertTimeToUtc($wall, [TimeZoneInfo]::Local)
if ($utc -lt $now.UtcDateTime) {
    $utc = [TimeZoneInfo]::ConvertTimeToUtc($wall.AddDays(1), [TimeZoneInfo]::Local)
}
Assert-Epoch '5-hour limit reached · resets 12pm' 1796947200 (([DateTimeOffset]$utc).ToUnixTimeSeconds())

$legacy = Get-LimitMessage -ClaudeOutput "warning`nClaude AI usage limit reached|1735776000`nother output"
if ((Extract-OldFormatTimestamp -ClaudeOutput $legacy) -ne 1735776000) { throw 'Legacy timestamp regression' }
foreach ($msg in @('Error: authentication failed', "You've hit your context limit. Try a shorter prompt.", 'unrelated resets 5am')) {
    if (Get-LimitMessage -ClaudeOutput $msg) { throw "False positive: $msg" }
}
foreach ($msg in @(
    "You've hit your session limit · resets 0am (Europe/Warsaw)",
    "You've hit your session limit · resets 5:90am (Asia/Calcutta)",
    "You've hit your session limit · resets 5am (Fake/Zone)",
    "You've hit your session limit · resets 2:30am (America/New_York)"
)) {
    $failed = $false
    try { $null = Extract-NewFormatTimestamp -ClaudeOutput $msg -Now ([DateTimeOffset]::FromUnixTimeSeconds(1772953140)) }
    catch { $failed = $true }
    if (-not $failed) { throw "Invalid message accepted: $msg" }
    Write-Host "PASS: rejected $msg"
}
Write-Host 'All PowerShell parser regressions passed.'

# Run main in child PowerShell because the production code deliberately uses exit.
$engine = (Get-Process -Id $PID).Path
$testScript = $PSCommandPath
# Exercise the actual process wrapper outside the mocked control-flow tests.
$probe = Invoke-ProcessWithTimeout -FilePath $engine -TimeoutSeconds 20 -Arguments @(
    '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $testScript, '-PipeTest', '-Prompt', 'space test'
)
if ($probe.ExitCode -ne 1 -or !$probe.Output.Contains('prompt=[space test]') -or
    !$probe.Output.Contains(('x' * 131072)) -or !$probe.Output.Contains(('y' * 131072))) {
    throw "Process wrapper lost output or arguments (exit $($probe.ExitCode))"
}
Write-Host 'PASS: native process output and argument boundaries'
$callFile = [IO.Path]::GetTempFileName()
try {
    $env:MOCK_CALLS = $callFile
    $oldConfig = $env:CLAUDE_AUTO_RESUME_CONFIG
    $env:CLAUDE_AUTO_RESUME_CONFIG = "$callFile.env"
    function Assert-Diagnostic {
        param([string]$Message, [string]$Format, [string]$Status, [bool]$Success)
        Clear-Content -LiteralPath $env:MOCK_CALLS
        $env:MOCK_OUTPUT = $Message
        $env:MOCK_RC = '1'
        $env:MOCK_NOW = '1796947198'
        $json = & $engine -NoProfile -ExecutionPolicy Bypass -File $testScript -MockRun -DiagnosticRun
        if ($LASTEXITCODE -ne 0 -or @($json).Count -ne 1 -or $json -match 'SENSITIVE') {
            throw 'Invalid or unredacted diagnostic'
        }
        $report = $json | ConvertFrom-Json
        $calls = @(Get-Content -LiteralPath $env:MOCK_CALLS)
        if ($calls.Count -ne 1 -or $calls[0] -ne 'check' -or $report.exitCode -ne 1 -or
            $report.claudeVersion -ne '2.1.347' -or $report.status -ne $Status -or
            $report.detectedFormat -ne $Format -or $report.parseSuccess -ne $Success) {
            throw "Invalid diagnostic result for $Format / $Status"
        }
        if (($Success -and $report.resetsAt -ne 1796947200) -or (!$Success -and $null -ne $report.resetsAt)) {
            throw 'Incorrect diagnostic timestamp'
        }
        Write-Host "PASS: diagnostic $Format / $Status"
    }
    Assert-Diagnostic '{"type":"rate_limit_event","session_id":"SENSITIVE","rate_limit_info":{"status":"rejected","rateLimitType":"five_hour","resetsAt":1796947200}}' structured rejected $true
    Assert-Diagnostic "SENSITIVE You've hit your 5-hour limit · resets 5:30am (Asia/Calcutta)" text rejected $true
    Assert-Diagnostic 'Claude AI usage limit reached|1796947200 SENSITIVE' legacy rejected $true
    Assert-Diagnostic "You've hit your session limit · resets 5am (SENSITIVE)" text invalid_reset $false
    Assert-Diagnostic '{"type":"rate_limit_event","rate_limit_info":{"status":"rejected","rateLimitType":"seven_day","resetsAt":1796947200}}' none rejected $false
    Assert-Diagnostic '{"type":"rate_limit_event","rate_limit_info":{"status":"SENSITIVE","rateLimitType":"SENSITIVE"}}' none probe_failed $false
    function Assert-Main {
        param([string]$Message, [int]$ExitCode, [int]$ExpectedCode, [long]$Now, [switch]$ContinueSession)
        Clear-Content -LiteralPath $env:MOCK_CALLS
        $env:MOCK_OUTPUT = $Message
        $env:MOCK_RC = [string]$ExitCode
        $env:MOCK_NOW = [string]$Now
        $childArgs = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $testScript, '-MockRun', '-Prompt', 'test prompt')
        if ($ContinueSession) { $childArgs += '-ContinueSession' }
        $log = & $engine @childArgs
        $actual = $LASTEXITCODE
        if ($actual -ne $ExpectedCode) { throw "Expected exit $ExpectedCode, got $actual : $log" }
        $calls = @(Get-Content -LiteralPath $env:MOCK_CALLS)
        if ($ExpectedCode -eq 0 -and $ExitCode -eq 1) {
            $expected = 'resume|--dangerously-skip-permissions|-p|test prompt'
            if ($ContinueSession) { $expected = 'resume|-c|--dangerously-skip-permissions|-p|test prompt' }
            if ($calls.Count -ne 3 -or $calls[0] -ne 'check' -or $calls[1] -ne $expected -or $calls[2] -ne "clock|$($Now + 12)") {
                throw "Incorrect production resume sequence or wait: $calls"
            }
        } elseif ($calls.Count -ne 1 -or $calls[0] -ne 'check') {
            throw "Unexpected resume: $calls"
        }
        Write-Host "PASS main: $Message (exit $actual)"
    }
    Assert-Main "You've hit your session limit · resets 8pm (America/New_York)" 1 0 1796950798
    Assert-Main "You've hit your session limit · resets 5:30am (Asia/Calcutta)" 1 0 1796947198 -ContinueSession
    Assert-Main 'Claude AI usage limit reached|1796947200' 1 0 1796947198
    Assert-Main 'Error: authentication failed' 1 1 1796947198
    Assert-Main "You've hit your session limit · resets 5:90am (Asia/Calcutta)" 1 2 1796947198
    Assert-Main 'ok' 0 0 1796947198
    Assert-Main "You've hit your 5-hour limit · resets 12am (UTC)" 1 0 1796947198
    $cases = Get-Content -LiteralPath "$PSScriptRoot/test_usage_events.json" -Encoding UTF8 -Raw | ConvertFrom-Json
    foreach ($case in $cases) {
        Write-Host $case.name
        Assert-Main ($case.lines -join "`n") $case.exit $case.expected 1796947198
    }
    $live = 'Your usage window is full · available at 5:30am (Asia/Calcutta)'
    $config = $env:CLAUDE_AUTO_RESUME_CONFIG
    Set-Content -LiteralPath $config -Encoding UTF8 -Value @(
        'OTHER=$(throw "Do not evaluate")',
        'LIMIT_EXAMPLE=Your usage window is full · available at 8:11pm (Europe/Warsaw)'
    )
    $null = & $engine -NoProfile -ExecutionPolicy Bypass -File "$PSScriptRoot/claude-auto-resume.ps1" --check-example
    if ($LASTEXITCODE -ne 0) { throw 'Valid offline example rejected' }
    Assert-Main $live 1 0 1796947198
    Assert-Main $live 0 0 1796947198
    Assert-Main "Other $live" 1 1 1796947198
    Assert-Main 'Your usage window is full · available at 00:00 (UTC)' 1 0 1796947198
    Assert-Main 'Your usage window is full · available at 17:30 (UTC)' 1 2 1796947198
    Assert-Main 'Your usage window is full · available at 12am (Fake/Zone)' 1 2 1796947198
    Assert-Main 'Your usage window is full · available at 3pm or 12am' 1 2 1796947198
    Assert-Diagnostic $live example rejected $true
    $weekly = '{"type":"rate_limit_event","rate_limit_info":{"status":"rejected","rateLimitType":"seven_day"}}'
    Assert-Diagnostic ($weekly + "`n" + $live) none rejected $false
    Set-Content -LiteralPath $config -Encoding UTF8 -Value 'LIMIT_EXAMPLE=Window * $(throw "Do not evaluate") free at 17:30 (UTC)'
    if (!(Read-LimitExample)) { throw 'Literal example rejected' }
    Assert-Main 'Window any free at 12am (UTC)' 1 1 1796947198
    foreach ($bad in @('Weekly limit resets 3am', 'Please try later', 'Full until 3pm or 4pm', 'Free again at 24:00', 'Free again at 8pm (Fake/Zone)')) {
        Set-Content -LiteralPath $config -Encoding UTF8 -Value "LIMIT_EXAMPLE=$bad"
        if (Read-LimitExample) { throw "Invalid example accepted: $bad" }
    }
    Assert-Main "You've hit your session limit · resets 12am (UTC)" 1 0 1796947198
} finally {
    Remove-Item -LiteralPath "$callFile.env" -Force -ErrorAction SilentlyContinue
    $env:CLAUDE_AUTO_RESUME_CONFIG = $oldConfig
    Remove-Item -LiteralPath $callFile -Force
    Remove-Item Env:MOCK_CALLS, Env:MOCK_NOW, Env:MOCK_OUTPUT, Env:MOCK_RC -ErrorAction SilentlyContinue
}
Write-Host 'All PowerShell main regressions passed.'
# Negative cases above deliberately leave a nonzero child LASTEXITCODE.
# Unhandled assertion failures terminate before this line.
exit 0
