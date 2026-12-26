#Requires -Version 7.0
param(
    [string]$AeCompiler = 'D:\DevTools\ae-target\release\ae.exe',
    [switch]$SkipBuild
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8

$RepoRoot = Split-Path -Parent $PSScriptRoot
$MemlogExe = Join-Path $RepoRoot 'memlog.exe'

if (-not $SkipBuild) {
    Write-Host "==> Building memlog.exe with $AeCompiler"
    Push-Location $RepoRoot
    try {
        if (Test-Path -LiteralPath $MemlogExe) {
            [System.IO.File]::Delete($MemlogExe)
        }
        & $AeCompiler build src/main.ae -o memlog.exe
        if ($LASTEXITCODE -ne 0) {
            throw "ae build failed with exit code $LASTEXITCODE"
        }
    } finally {
        Pop-Location
    }
}
if (-not (Test-Path -LiteralPath $MemlogExe)) {
    throw "memlog.exe not found at $MemlogExe"
}

$script:PassCount = 0
$script:StepCount = 0

function Assert-True([bool]$Condition, [string]$Message) {
    if (-not $Condition) {
        throw "ASSERT FAILED: $Message"
    }
    $script:PassCount++
}

function Assert-Contains([string]$Haystack, [string]$Needle, [string]$Message) {
    Assert-True ($Haystack.Contains($Needle)) "$Message (missing '$Needle')"
}

function Invoke-NativeCapture {
    param(
        [string]$FilePath,
        [string[]]$Arguments,
        [string]$WorkingDirectory = $RepoRoot
    )
    $psi = [System.Diagnostics.ProcessStartInfo]::new()
    $psi.FileName = $FilePath
    foreach ($a in $Arguments) { $null = $psi.ArgumentList.Add($a) }
    $psi.WorkingDirectory = $WorkingDirectory
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8
    $psi.StandardErrorEncoding = [System.Text.Encoding]::UTF8
    $proc = [System.Diagnostics.Process]::new()
    $proc.StartInfo = $psi
    try {
        $null = $proc.Start()
        $stdoutTask = $proc.StandardOutput.ReadToEndAsync()
        $stderrTask = $proc.StandardError.ReadToEndAsync()
        $proc.WaitForExit()
        $stdout = $stdoutTask.GetAwaiter().GetResult()
        $stderr = $stderrTask.GetAwaiter().GetResult()
        return [pscustomobject]@{
            ExitCode = $proc.ExitCode
            StdOut   = $stdout
            StdErr   = $stderr
        }
    } finally {
        $proc.Dispose()
    }
}

function Invoke-Memlog {
    param(
        [string[]]$Arguments,
        [string]$DataDir = '',
        [switch]$AllowFailure
    )
    $allArgs = [System.Collections.Generic.List[string]]::new()
    foreach ($a in $Arguments) { $allArgs.Add($a) }
    if ($DataDir -ne '') {
        $allArgs.Add('--data-dir')
        $allArgs.Add($DataDir)
    }
    $result = Invoke-NativeCapture -FilePath $MemlogExe -Arguments $allArgs.ToArray()
    if (-not $AllowFailure -and $result.ExitCode -ne 0) {
        throw "memlog $($Arguments -join ' ') failed (exit=$($result.ExitCode)):`nSTDOUT: $($result.StdOut)`nSTDERR: $($result.StdErr)"
    }
    return $result
}

function Get-L2Snapshot([string]$DataDir) {
    $p = Join-Path $DataDir 'l2/events.jsonl'
    if (-not (Test-Path -LiteralPath $p)) { return '' }
    return [System.IO.File]::ReadAllText($p, [System.Text.Encoding]::UTF8)
}

function Assert-L2AppendOnly([string]$Before, [string]$After, [string]$Context) {
    Assert-True ($After.StartsWith($Before, [System.StringComparison]::Ordinal)) "L2 events.jsonl must remain append-only ($Context)"
}

function Get-Sha256OfFile([string]$Path) {
    return (Get-FileHash -Algorithm SHA256 -LiteralPath $Path).Hash
}

function Write-Utf8NoBom([string]$Path, [string]$Content) {
    $dir = Split-Path -Parent $Path
    if ($dir -and -not (Test-Path -LiteralPath $dir)) {
        $null = New-Item -ItemType Directory -Path $dir -Force
    }
    [System.IO.File]::WriteAllText($Path, $Content, [System.Text.UTF8Encoding]::new($false))
}

function Add-Utf8NoBom([string]$Path, [string]$Content) {
    [System.IO.File]::AppendAllText($Path, $Content, [System.Text.UTF8Encoding]::new($false))
}

function ConvertFrom-MemlogJson([string]$Text, [string]$Context) {
    $trimmed = $Text.Trim()
    try {
        return $trimmed | ConvertFrom-Json -Depth 50 -ErrorAction Stop
    } catch {
        throw "Invalid JSON from $Context`: $trimmed`nError: $($_.Exception.Message)"
    }
}

$script:TempRoot = Join-Path ([System.IO.Path]::GetTempPath()) ('memlog-e2e-' + [guid]::NewGuid().ToString('N').Substring(0, 10))
$null = New-Item -ItemType Directory -Path $script:TempRoot -Force
$McpProc = $null

function Read-McpLine([System.Diagnostics.Process]$Proc, [int]$TimeoutMs = 10000) {
    $task = $Proc.StandardOutput.ReadLineAsync()
    if (-not $task.Wait($TimeoutMs)) {
        throw "Timed out waiting for MCP stdout line after ${TimeoutMs}ms"
    }
    return $task.GetAwaiter().GetResult()
}

function Send-McpLine([System.Diagnostics.Process]$Proc, [string]$Line) {
    $Proc.StandardInput.WriteLine($Line)
    $Proc.StandardInput.Flush()
}

try {
    $DataDir = Join-Path $script:TempRoot 'main_data'
    $RepoA = Join-Path $script:TempRoot 'repo_alpha'
    $RepoB = Join-Path $script:TempRoot 'repo_beta'
    $null = New-Item -ItemType Directory -Path $RepoA, $RepoB -Force
    Write-Utf8NoBom (Join-Path $RepoA 'src/engine.rs') "pub fn engine_entry() -> u32 { 42 }`n"
    Write-Utf8NoBom (Join-Path $RepoB 'src/other.rs') "pub fn other_entry() {}`n"

    # 1. init
    $script:StepCount++
    $r = Invoke-Memlog -Arguments @('init') -DataDir $DataDir
    Assert-Contains $r.StdOut 'memlog initialized' 'init prints confirmation'
    foreach ($rel in @('l0/global.md', 'l0/projects', 'l1', 'l2/events.jsonl', 'l2/offsets.json')) {
        Assert-True (Test-Path -LiteralPath (Join-Path $DataDir $rel)) "init creates $rel"
    }

    # 2. profile
    $script:StepCount++
    $globalProfile = "# Global Profile`n- local-first append-only L2 memory rule`n- Prefer memory_search before guessing past decisions.`n"
    $null = Invoke-Memlog -Arguments @('profile', 'update', '--project-root', '', '--content', $globalProfile) -DataDir $DataDir
    $r = Invoke-Memlog -Arguments @('profile', 'get', '--project-root', '') -DataDir $DataDir
    Assert-Contains $r.StdOut 'local-first append-only L2 memory rule' 'profile get global'
    $projProfile = "# Project Alpha Constraints`n- Use quasarProfileConstraintAlpha in all migrations`n"
    $null = Invoke-Memlog -Arguments @('profile', 'update', '--project-root', $RepoA, '--content', $projProfile) -DataDir $DataDir
    $r = Invoke-Memlog -Arguments @('profile', 'get', '--project-root', $RepoA) -DataDir $DataDir
    Assert-Contains $r.StdOut 'quasarProfileConstraintAlpha' 'project profile content'
    Assert-Contains $r.StdOut 'local-first append-only' 'profile get combines global and project'

    # 3. record & L2 append-only invariant
    $script:StepCount++
    $l2Before = Get-L2Snapshot $DataDir
    $r = Invoke-Memlog -Arguments @('record', '--content', 'quasarDecisionAlpha adopt append-only event sourcing for durable memory', '--project-root', $RepoA, '--session', 'sess_rec_1', '--touched-files', 'src/engine.rs', '--role', 'decision') -DataDir $DataDir
    $evt1 = $r.StdOut.Trim()
    Assert-True ($evt1.StartsWith('evt_')) 'record returns event id'
    Assert-L2AppendOnly $l2Before (Get-L2Snapshot $DataDir) 'after first record'
    $l2Before2 = Get-L2Snapshot $DataDir
    $r = Invoke-Memlog -Arguments @('record', 'quasarDecisionBeta choose BM25 ranking without lossy summaries', '--project-root', $RepoA, '--session', 'sess_rec_1', '--touched-files', 'src/engine.rs', '--role', 'decision') -DataDir $DataDir
    $evt2 = $r.StdOut.Trim()
    $r = Invoke-Memlog -Arguments @('record', '--content', 'quasarContextTurn surrounding context sentence for read window', '--project-root', $RepoA, '--session', 'sess_rec_1', '--role', 'user', '--weight', '1.0') -DataDir $DataDir
    $evt3 = $r.StdOut.Trim()
    Assert-L2AppendOnly $l2Before2 (Get-L2Snapshot $DataDir) 'after multiple records'
    $null = Invoke-Memlog -Arguments @('record', '--content', 'zzqvthmarker isolated project decision', '--project-root', $RepoB, '--session', 'sess_other_1') -DataDir $DataDir

    # 4. search & read
    $script:StepCount++
    $r = Invoke-Memlog -Arguments @('search', 'quasarDecisionAlpha', '--json') -DataDir $DataDir
    $hits = @(ConvertFrom-MemlogJson $r.StdOut 'search --json')
    Assert-True ($hits.Count -ge 1) 'search finds recorded decision'
    Assert-True ($hits[0].PSObject.Properties.Name -contains 'age_days') 'search hit includes age_days'
    Assert-True ($hits[0].PSObject.Properties.Name -contains 'stale') 'search hit includes stale'
    Assert-True ($hits[0].PSObject.Properties.Name -contains 'stale_hint') 'search hit includes stale_hint'
    $r = Invoke-Memlog -Arguments @('search', 'zzqvthmarker', '--project-root', $RepoA, '--json') -DataDir $DataDir
    $hitsFiltered = @(ConvertFrom-MemlogJson $r.StdOut 'search --project-root')
    Assert-True ($hitsFiltered.Count -eq 0) 'project_root filter isolates projects'
    $r = Invoke-Memlog -Arguments @('read', '--event', $evt2, '--session', 'sess_rec_1', '--before', '1', '--after', '1', '--max-bytes', '8192') -DataDir $DataDir
    Assert-Contains $r.StdOut 'quasarDecisionAlpha' 'read context includes preceding event'
    Assert-Contains $r.StdOut 'quasarDecisionBeta' 'read context includes anchor event'
    Assert-Contains $r.StdOut 'quasarContextTurn' 'read context includes following event'
    $r = Invoke-Memlog -Arguments @('read', '--event', $evt2, '--session', 'sess_rec_1', '--before', '2', '--after', '2', '--max-bytes', '40') -DataDir $DataDir
    Assert-True ($r.StdOut.Length -le 80) 'read context respects small byte budget'

    # 5. ingest: pi / claude / codex explicit formats + auto + directory + incremental resume
    $script:StepCount++
    $fixtures = Join-Path $script:TempRoot 'fixtures'
    $piFile = Join-Path $fixtures 'pi/pi_session.jsonl'
    $claudeFile = Join-Path $fixtures 'claude/claude_session.jsonl'
    $codexFile = Join-Path $fixtures 'codex/codex_session.jsonl'

    $piLines = @(
        (@{ type = 'session'; id = 'pi_sess_e2e'; cwd = $RepoA; timestamp = 1766000000 } | ConvertTo-Json -Compress),
        (@{ type = 'message'; id = 'pim_1'; timestamp = 1766000010; message = @{ role = 'user'; content = @(@{ type = 'text'; text = 'piMemorySignal delta-nine session design' }) } } | ConvertTo-Json -Compress -Depth 10),
        (@{ type = 'message'; id = 'pim_2'; timestamp = 1766000020; message = @{ role = 'assistant'; content = @(@{ type = 'toolCall'; id = 'pi_tc_1'; name = 'read'; arguments = @{ path = 'src/engine.rs' } }) } } | ConvertTo-Json -Compress -Depth 10),
        (@{ type = 'message'; id = 'pim_3'; timestamp = 1766000030; message = @{ role = 'toolResult'; toolCallId = 'pi_tc_1'; content = @(@{ type = 'text'; text = 'piToolOutputSignal engine source content' }) } } | ConvertTo-Json -Compress -Depth 10)
    ) -join "`n"
    Write-Utf8NoBom $piFile ($piLines + "`n")

    $claudeLines = @(
        (@{ type = 'user'; sessionId = 'claude_sess_e2e'; cwd = $RepoA; uuid = 'cl_u_1'; timestamp = '2026-12-20T10:00:00.000Z'; message = @{ role = 'user'; content = 'claudeMemorySignal beta-seven migration plan' } } | ConvertTo-Json -Compress -Depth 10),
        (@{ type = 'assistant'; sessionId = 'claude_sess_e2e'; cwd = $RepoA; uuid = 'cl_a_1'; timestamp = '2026-12-20T10:00:05.000Z'; message = @{ role = 'assistant'; content = @(@{ type = 'text'; text = 'claudeMemoryReply 采用增量索引方案' }, @{ type = 'tool_use'; id = 'toolu_e2e_1'; name = 'Read'; input = @{ file_path = 'src/engine.rs' } }) } } | ConvertTo-Json -Compress -Depth 10),
        (@{ type = 'user'; sessionId = 'claude_sess_e2e'; cwd = $RepoA; uuid = 'cl_u_2'; timestamp = '2026-12-20T10:00:08.000Z'; message = @{ role = 'user'; content = @(@{ type = 'tool_result'; tool_use_id = 'toolu_e2e_1'; content = 'claudeToolResultSignal src/engine.rs content' }) } } | ConvertTo-Json -Compress -Depth 10)
    ) -join "`n"
    Write-Utf8NoBom $claudeFile ($claudeLines + "`n")

    $codexLines = @(
        (@{ timestamp = '2026-12-21T09:00:00.000Z'; type = 'session_meta'; payload = @{ id = 'codex_sess_e2e'; session_id = 'codex_sess_e2e'; cwd = $RepoA } } | ConvertTo-Json -Compress -Depth 10),
        (@{ timestamp = '2026-12-21T09:00:01.000Z'; type = 'response_item'; payload = @{ type = 'message'; id = 'cx_m1'; role = 'user'; content = @(@{ type = 'input_text'; text = 'codexMemorySignal gamma-four persistence decision' }) } } | ConvertTo-Json -Compress -Depth 10),
        (@{ timestamp = '2026-12-21T09:00:03.000Z'; type = 'response_item'; payload = @{ type = 'function_call'; name = 'Read'; call_id = 'cx_call_1'; arguments = (@{ file_path = 'src/engine.rs' } | ConvertTo-Json -Compress) } } | ConvertTo-Json -Compress -Depth 10),
        (@{ timestamp = '2026-12-21T09:00:04.000Z'; type = 'response_item'; payload = @{ type = 'function_call_output'; call_id = 'cx_call_1'; output = 'codexToolOutputSignal function output body' } } | ConvertTo-Json -Compress -Depth 10),
        (@{ timestamp = '2026-12-21T09:00:06.000Z'; type = 'response_item'; payload = @{ type = 'message'; id = 'cx_m2'; role = 'assistant'; content = @(@{ type = 'output_text'; text = 'codexAssistantSignal gamma-four completed' }) } } | ConvertTo-Json -Compress -Depth 10),
        (@{ timestamp = '2026-12-21T09:00:07.000Z'; type = 'event_msg'; payload = @{ type = 'token_count'; info = @{} } } | ConvertTo-Json -Compress -Depth 10)
    ) -join "`n"
    Write-Utf8NoBom $codexFile ($codexLines + "`n")

    foreach ($case in @(
        @{ fmt = 'pi'; file = $piFile; signal = 'piMemorySignal' },
        @{ fmt = 'claude'; file = $claudeFile; signal = 'claudeMemorySignal' },
        @{ fmt = 'codex'; file = $codexFile; signal = 'codexMemorySignal' }
    )) {
        $d = Join-Path $script:TempRoot ("ingest_" + $case.fmt)
        $null = Invoke-Memlog -Arguments @('init') -DataDir $d
        $r = Invoke-Memlog -Arguments @('ingest', '--source', $case.file, '--format', $case.fmt, '--project-root', $RepoA) -DataDir $d
        Assert-True ($r.StdOut -match 'ingested ([1-9]\d*) event') "explicit ingest --format $($case.fmt) imports events: $($r.StdOut.Trim())"
        $snap1 = Get-L2Snapshot $d
        Assert-True ($snap1.Length -gt 0) "L2 non-empty after $($case.fmt) ingest"
        $r = Invoke-Memlog -Arguments @('search', $case.signal, '--json') -DataDir $d
        $sHits = @(ConvertFrom-MemlogJson $r.StdOut "search after $($case.fmt) ingest")
        Assert-True ($sHits.Count -ge 1) "search finds $($case.signal)"
        $toolSignal = if ($case.fmt -eq 'pi') { 'piToolOutputSignal' } elseif ($case.fmt -eq 'claude') { 'claudeToolResultSignal' } else { 'codexToolOutputSignal' }
        $r = Invoke-Memlog -Arguments @('search', $toolSignal, '--json') -DataDir $d
        $toolHits = @(ConvertFrom-MemlogJson $r.StdOut "tool output search after $($case.fmt) ingest")
        Assert-True ($toolHits.Count -ge 1) "search finds $toolSignal"
        Assert-Contains $toolHits[0].touched_files 'src/engine.rs' "$($case.fmt) tool event retains touched file path"
        $r = Invoke-Memlog -Arguments @('ingest', '--source', $case.file, '--format', $case.fmt) -DataDir $d
        Assert-Contains $r.StdOut 'ingested 0 event(s)' "second ingest of $($case.fmt) is incremental no-op"
        Assert-True ((Get-L2Snapshot $d).Length -eq $snap1.Length) "L2 unchanged on repeat $($case.fmt) ingest"
        $offsets = ConvertFrom-MemlogJson ([System.IO.File]::ReadAllText((Join-Path $d 'l2/offsets.json'))) 'offsets.json'
        Assert-True (@($offsets.PSObject.Properties).Count -ge 1) 'offsets.json records consumed source bytes'
    }

    $autoDir = Join-Path $script:TempRoot 'ingest_auto'
    $null = Invoke-Memlog -Arguments @('init') -DataDir $autoDir
    foreach ($item in @(
        @{ file = $piFile; fmt = 'pi'; text = 'piMemorySignalIncremental auto appended line' },
        @{ file = $claudeFile; fmt = 'claude'; text = 'claudeMemorySignalIncremental auto appended line' },
        @{ file = $codexFile; fmt = 'codex'; text = 'codexMemorySignalIncremental auto appended line' }
    )) {
        $r = Invoke-Memlog -Arguments @('ingest', '--source', $item.file, '--format', 'auto') -DataDir $autoDir
        Assert-True ($r.StdOut -match 'ingested ([1-9]\d*) event') "auto ingest detects $($item.fmt)"
        $before = Get-L2Snapshot $autoDir
        if ($item.fmt -eq 'pi') {
            $line = @{ type = 'message'; id = 'pim_auto_2'; timestamp = 1766000099; message = @{ role = 'user'; content = @(@{ type = 'text'; text = $item.text }) } } | ConvertTo-Json -Compress -Depth 10
            $half = $line.Substring(0, [Math]::Floor($line.Length / 2))
            Add-Utf8NoBom $item.file $half
            $null = Invoke-Memlog -Arguments @('ingest', '--source', $item.file, '--format', 'auto') -DataDir $autoDir
            Add-Utf8NoBom $item.file ($line.Substring($half.Length) + "`n")
            $null = Invoke-Memlog -Arguments @('ingest', '--source', $item.file, '--format', 'auto') -DataDir $autoDir
        } elseif ($item.fmt -eq 'claude') {
            $line = @{ type = 'user'; sessionId = 'claude_sess_e2e'; cwd = $RepoA; uuid = 'cl_auto_2'; timestamp = '2026-12-20T11:00:00.000Z'; message = @{ role = 'user'; content = $item.text } } | ConvertTo-Json -Compress -Depth 10
            Add-Utf8NoBom $item.file ($line + "`n")
            $null = Invoke-Memlog -Arguments @('ingest', '--source', $item.file, '--format', 'auto') -DataDir $autoDir
        } else {
            $line = @{ timestamp = '2026-12-21T10:00:00.000Z'; type = 'response_item'; payload = @{ type = 'message'; id = 'cx_auto_2'; role = 'user'; content = @(@{ type = 'input_text'; text = $item.text }) } } | ConvertTo-Json -Compress -Depth 10
            Add-Utf8NoBom $item.file ($line + "`n")
            $null = Invoke-Memlog -Arguments @('ingest', '--source', $item.file, '--format', 'auto') -DataDir $autoDir
        }
        Assert-L2AppendOnly $before (Get-L2Snapshot $autoDir) "incremental ingest $($item.fmt)"
        $r = Invoke-Memlog -Arguments @('search', $item.text.Split(' ')[0], '--json') -DataDir $autoDir
        $incHits = @(ConvertFrom-MemlogJson $r.StdOut "incremental search $($item.fmt)")
        Assert-True ($incHits.Count -ge 1) "incremental ingest imports appended message for $($item.fmt)"
    }

    $dirRoot = Join-Path $script:TempRoot 'dir_ingest_root'
    $null = New-Item -ItemType Directory -Path (Join-Path $dirRoot 'sub/deep') -Force
    Copy-Item -LiteralPath $piFile -Destination (Join-Path $dirRoot 'a_pi.jsonl')
    Copy-Item -LiteralPath $claudeFile -Destination (Join-Path $dirRoot 'sub/b_claude.jsonl')
    Copy-Item -LiteralPath $codexFile -Destination (Join-Path $dirRoot 'sub/deep/c_codex.jsonl')
    $dirData = Join-Path $script:TempRoot 'dir_ingest_data'
    $null = Invoke-Memlog -Arguments @('init') -DataDir $dirData
    $r = Invoke-Memlog -Arguments @('ingest', '--source', $dirRoot) -DataDir $dirData
    Assert-True ($r.StdOut -match 'ingested ([3-9]|\d{2,}) event') "directory auto ingest scans recursively: $($r.StdOut.Trim())"
    foreach ($sig in @('piMemorySignal', 'claudeMemorySignal', 'codexMemorySignal')) {
        $sr = Invoke-Memlog -Arguments @('search', $sig, '--json') -DataDir $dirData
        Assert-True (@(ConvertFrom-MemlogJson $sr.StdOut 'dir search').Count -ge 1) "directory ingest indexed $sig"
    }
    $badFmt = Invoke-Memlog -Arguments @('ingest', '--source', $piFile, '--format', 'unknownfmt') -DataDir $dirData -AllowFailure
    Assert-True ($badFmt.ExitCode -ne 0) 'invalid ingest --format rejected with non-zero exit'

    $null = Invoke-Memlog -Arguments @('ingest', '--source', $fixtures, '--format', 'auto') -DataDir $DataDir
    $null = Invoke-Memlog -Arguments @('ingest', '--source', $fixtures, '--format', 'auto') -DataDir $DataDir

    # 6. sleep shallow / deep / auto + git stale + lock
    $script:StepCount++
    $gitRepo = Join-Path $script:TempRoot 'git_project'
    $null = New-Item -ItemType Directory -Path $gitRepo -Force
    $null = Invoke-NativeCapture 'git' @('init') $gitRepo
    $null = Invoke-NativeCapture 'git' @('config', 'user.email', 'e2e@example.local') $gitRepo
    $null = Invoke-NativeCapture 'git' @('config', 'user.name', 'E2E Tester') $gitRepo
    Write-Utf8NoBom (Join-Path $gitRepo 'tracked.rs') "pub fn tracked_value() -> i32 { 1 }`n"
    $null = Invoke-NativeCapture 'git' @('add', 'tracked.rs') $gitRepo
    $gitCommit = Invoke-NativeCapture 'git' @('commit', '-m', 'initial') $gitRepo
    Assert-True ($gitCommit.ExitCode -eq 0) 'git repo initialized with commit'

    $r = Invoke-Memlog -Arguments @('record', '--content', 'gitStaleCanary rust function tracked_value initial implementation', '--project-root', $gitRepo, '--session', 'git_sess_1', '--touched-files', 'tracked.rs', '--role', 'decision') -DataDir $DataDir
    $gitEvtId = $r.StdOut.Trim()
    Write-Utf8NoBom (Join-Path $gitRepo 'tracked.rs') "pub fn tracked_value() -> i32 { 2 } // modified after record`n"

    $l2HashBeforeSleep = Get-Sha256OfFile (Join-Path $DataDir 'l2/events.jsonl')
    $r = Invoke-Memlog -Arguments @('sleep', '--mode', 'shallow') -DataDir $DataDir
    Assert-Contains $r.StdOut 'shallow sleep' 'sleep shallow runs'
    Assert-True (Test-Path -LiteralPath (Join-Path $DataDir 'l1/index.dat')) 'shallow sleep writes L1 index.dat'
    Assert-True ((Get-Sha256OfFile (Join-Path $DataDir 'l2/events.jsonl')) -eq $l2HashBeforeSleep) 'shallow sleep never modifies L2'

    $r = Invoke-Memlog -Arguments @('search', 'gitStaleCanary', '--json') -DataDir $DataDir
    $gitHits = @(ConvertFrom-MemlogJson $r.StdOut 'stale search')
    $gitHit = $gitHits | Where-Object { $_.event_id -eq $gitEvtId } | Select-Object -First 1
    Assert-True ($null -ne $gitHit) 'git stale event found in search'
    Assert-True ($gitHit.stale -eq $true) 'modified git touched file marks event stale=true'
    Assert-Contains $gitHit.stale_hint 'stale' 'stale_hint gives warning text for stale hit'

    $globalL0Path = Join-Path $DataDir 'l0/global.md'
    $savedGlobalL0 = [System.IO.File]::ReadAllText($globalL0Path)
    $fatLines = @('# Overgrown Global Profile', '- Use consistent naming across modules.', '- Use consistent naming across modules.')
    for ($k = 4; $k -le 210; $k++) { $fatLines += "- custom rule number $k describing project convention $k" }
    Write-Utf8NoBom $globalL0Path (($fatLines -join "`n") + "`n")
    $r = Invoke-Memlog -Arguments @('sleep', '--deep') -DataDir $DataDir
    Assert-Contains $r.StdOut 'deep sleep' 'sleep --deep runs'
    Assert-True ($r.StdOut -match 'over_budget_files=[1-9]' -or $r.StdOut -match 'l0-warning') 'deep sleep reports L0 budget warning'
    Assert-True ((Get-Sha256OfFile (Join-Path $DataDir 'l2/events.jsonl')) -eq $l2HashBeforeSleep) 'deep sleep never modifies L2'

    $r = Invoke-Memlog -Arguments @('doctor', '--json') -DataDir $DataDir
    $docJson = ConvertFrom-MemlogJson $r.StdOut 'doctor --json with fat L0'
    Assert-True ($docJson.l0.over_budget_files -ge 1) 'doctor detects L0 over 200 lines'
    Assert-True ($docJson.warnings.Count -ge 1) 'doctor emits warnings for overgrown L0'
    Write-Utf8NoBom $globalL0Path $savedGlobalL0

    $autoSleepDir = Join-Path $script:TempRoot 'auto_sleep_data'
    $null = Invoke-Memlog -Arguments @('init') -DataDir $autoSleepDir
    $r = Invoke-Memlog -Arguments @('sleep', '--auto', '--json') -DataDir $autoSleepDir
    $autoJson = ConvertFrom-MemlogJson $r.StdOut 'empty auto sleep'
    Assert-True ($autoJson.executed -eq $false -and $autoJson.skipped -eq $true) 'auto sleep skips when L2 has no events'

    $null = Invoke-Memlog -Arguments @('record', '--content', 'auto sleep trigger session one', '--project-root', $RepoA, '--session', 'auto_s1') -DataDir $autoSleepDir
    $r = Invoke-Memlog -Arguments @('sleep', '--auto', '--json') -DataDir $autoSleepDir
    $autoJson = ConvertFrom-MemlogJson $r.StdOut 'first auto sleep'
    Assert-True ($autoJson.executed -eq $true) 'auto sleep executes shallow when new events exist'
    Assert-True ($autoJson.event_count -ge 1 -and $autoJson.session_count -ge 1) 'executed sleep reports real event/session counts instead of zeros'
    Assert-True (Test-Path -LiteralPath (Join-Path $autoSleepDir 'l1/sleep_state.json')) 'sleep_state.json created'
    $state = ConvertFrom-MemlogJson ([System.IO.File]::ReadAllText((Join-Path $autoSleepDir 'l1/sleep_state.json'))) 'sleep_state.json'
    Assert-True ($state.last_shallow_ts -gt 0) 'sleep_state.json records last_shallow_ts'
    Assert-True ($state.last_event_count -ge 1) 'sleep_state.json records last_event_count'

    $r = Invoke-Memlog -Arguments @('sleep', '--auto', '--json') -DataDir $autoSleepDir
    $autoJson2 = ConvertFrom-MemlogJson $r.StdOut 'second auto sleep'
    Assert-True ($autoJson2.executed -eq $false -and $autoJson2.skipped -eq $true) 'auto sleep skips when gates not met'

    $nowSec = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
    Write-Utf8NoBom (Join-Path $autoSleepDir 'l1/sleep.lock') (@{ timestamp = $nowSec; token = 'external-test-lock' } | ConvertTo-Json -Compress)
    $null = Invoke-Memlog -Arguments @('record', '--content', 'event while lock test running', '--project-root', $RepoA, '--session', 'auto_s2') -DataDir $autoSleepDir
    $r = Invoke-Memlog -Arguments @('sleep', '--auto', '--json') -DataDir $autoSleepDir
    $lockJson = ConvertFrom-MemlogJson $r.StdOut 'locked auto sleep'
    Assert-True ($lockJson.executed -eq $false -and $lockJson.skipped -eq $true) 'fresh sleep.lock causes auto sleep to skip safely'

    Write-Utf8NoBom (Join-Path $autoSleepDir 'l1/sleep.lock') (@{ timestamp = ($nowSec - 3600); token = 'deadlock-old' } | ConvertTo-Json -Compress)
    $r = Invoke-Memlog -Arguments @('sleep', '--auto', '--json') -DataDir $autoSleepDir
    $recoveredJson = ConvertFrom-MemlogJson $r.StdOut 'stale lock recovery auto sleep'
    Assert-True ($recoveredJson.executed -eq $true) 'stale sleep.lock older than 600s is auto-recovered'

    foreach ($s in @('auto_s3', 'auto_s4', 'auto_s5')) {
        $null = Invoke-Memlog -Arguments @('record', '--content', "extra session $s content for deep gate", '--project-root', $RepoA, '--session', $s) -DataDir $autoSleepDir
    }
    $statePath = Join-Path $autoSleepDir 'l1/sleep_state.json'
    $stateObj = ConvertFrom-MemlogJson ([System.IO.File]::ReadAllText($statePath)) 'state before deep gate'
    $stateObj.last_deep_ts = $nowSec - 100000
    Write-Utf8NoBom $statePath ($stateObj | ConvertTo-Json -Depth 10)
    $autoL2Hash = Get-Sha256OfFile (Join-Path $autoSleepDir 'l2/events.jsonl')
    $r = Invoke-Memlog -Arguments @('sleep', '--auto', '--json') -DataDir $autoSleepDir
    $deepGateJson = ConvertFrom-MemlogJson $r.StdOut 'deep gate auto sleep'
    Assert-True ($deepGateJson.executed -eq $true) 'auto sleep deep gate triggers after >24h and >=3 new sessions'
    Assert-True ($deepGateJson.mode -eq 'deep' -or $deepGateJson.PSObject.Properties.Name -contains 'action' -and $deepGateJson.action -eq 'deep') 'auto sleep reports deep mode'
    Assert-True ((Get-Sha256OfFile (Join-Path $autoSleepDir 'l2/events.jsonl')) -eq $autoL2Hash) 'auto deep sleep never rewrites L2'

    $r = Invoke-Memlog -Arguments @('sleep', '--auto', '--force', '--json') -DataDir $autoSleepDir
    $forceJson = ConvertFrom-MemlogJson $r.StdOut 'forced auto sleep'
    Assert-True ($forceJson.executed -eq $true) 'sleep --auto --force executes even when gates closed'

    # sessions.txt is a cache: losing it must not under-count sessions in the fast path
    Remove-Item -LiteralPath (Join-Path $autoSleepDir 'l1/sessions.txt') -Force -ErrorAction SilentlyContinue
    $null = Invoke-Memlog -Arguments @('record', '--content', 'session recorded after cache loss', '--project-root', $RepoA, '--session', 'auto_s6') -DataDir $autoSleepDir
    $r = Invoke-Memlog -Arguments @('sleep', '--shallow', '--json') -DataDir $autoSleepDir
    $cacheLossJson = ConvertFrom-MemlogJson $r.StdOut 'shallow after sessions.txt loss'
    Assert-True ($cacheLossJson.session_count -ge 6) 'sleep derives session count from meta even when sessions.txt is lost'

    # 7. status & doctor
    $script:StepCount++
    $r = Invoke-Memlog -Arguments @('status', '--json') -DataDir $DataDir
    $st = ConvertFrom-MemlogJson $r.StdOut 'status --json'
    Assert-True ($null -ne $st.l0 -and $null -ne $st.l1 -and $null -ne $st.l2 -and $null -ne $st.sleep) 'status json contains l0/l1/l2/sleep sections'
    Assert-True ($st.l2.event_count -gt 0 -and $st.l2.session_count -gt 0 -and $st.l2.project_count -ge 1) 'status json reports event/session/project counts'
    Assert-True ($st.PSObject.Properties.Name -contains 'stale_count') 'status json reports stale_count'
    $r = Invoke-Memlog -Arguments @('status') -DataDir $DataDir
    Assert-Contains $r.StdOut 'L2:' 'status text output includes L2 summary'
    $r = Invoke-Memlog -Arguments @('doctor') -DataDir $DataDir
    Assert-True ($r.StdOut.Length -gt 0) 'doctor text output non-empty'

    # 8. setup
    $script:StepCount++
    foreach ($agent in @('claude-code', 'codex', 'cursor', 'antigravity', 'gemini-cli', 'pi', 'all')) {
        $r = Invoke-Memlog -Arguments @('setup', $agent) -DataDir $DataDir
        Assert-Contains $r.StdOut 'memlog.exe' "setup $agent includes memlog.exe path"
        Assert-Contains $r.StdOut 'mcp-serve' "setup $agent includes mcp-serve"
        $dataSlash = ($DataDir -replace '\\', '/')
        $outSlash = ($r.StdOut -replace '\\', '/')
        Assert-Contains $outSlash $dataSlash "setup $agent includes data-dir path"
        if ($agent -eq 'codex') {
            Assert-Contains $r.StdOut 'mcp_servers' 'setup codex emits TOML mcp_servers config'
        } else {
            Assert-Contains $r.StdOut 'mcpServers' "setup $agent emits JSON mcpServers config"
        }
    }
    $r = Invoke-Memlog -Arguments @('setup', 'cursor', '--json') -DataDir $DataDir
    $setupJson = ConvertFrom-MemlogJson $r.StdOut 'setup --json'
    Assert-Contains $setupJson.snippet 'mcpServers' 'setup --json snippet is valid JSON fragment'

    # 9. export --format okf
    $script:StepCount++
    $exportDir = Join-Path $script:TempRoot 'okf_export'
    $l2HashBeforeExport = Get-Sha256OfFile (Join-Path $DataDir 'l2/events.jsonl')
    $r = Invoke-Memlog -Arguments @('export', '--format', 'okf', '--out', $exportDir) -DataDir $DataDir
    Assert-True (Test-Path -LiteralPath (Join-Path $exportDir 'INDEX.md')) 'OKF export writes INDEX.md'
    $indexContent = [System.IO.File]::ReadAllText((Join-Path $exportDir 'INDEX.md'))
    Assert-True ($indexContent.StartsWith('---')) 'INDEX.md has YAML frontmatter'
    Assert-Contains $indexContent '](' 'INDEX.md contains markdown cross-references'
    $mdFiles = @(Get-ChildItem -LiteralPath $exportDir -Recurse -Filter '*.md' | Where-Object { $_.Name -ne 'INDEX.md' })
    Assert-True ($mdFiles.Count -ge 1) 'OKF export writes profile/decision/session Markdown files'
    $sampleMd = [System.IO.File]::ReadAllText($mdFiles[0].FullName)
    Assert-True ($sampleMd.StartsWith('---') -and $sampleMd.Contains('title:')) 'exported Markdown has YAML frontmatter'
    Assert-True ((Get-Sha256OfFile (Join-Path $DataDir 'l2/events.jsonl')) -eq $l2HashBeforeExport) 'export never modifies L2'

    $exportFiltered = Join-Path $script:TempRoot 'okf_export_project'
    $null = Invoke-Memlog -Arguments @('export', '--format', 'okf', '--out', $exportFiltered, '--project-root', $RepoA) -DataDir $DataDir
    Assert-True (Test-Path -LiteralPath (Join-Path $exportFiltered 'INDEX.md')) 'project-filtered OKF export succeeds'
    $badExport = Invoke-Memlog -Arguments @('export', '--format', 'badfmt', '--out', (Join-Path $script:TempRoot 'bad')) -DataDir $DataDir -AllowFailure
    Assert-True ($badExport.ExitCode -ne 0) 'export rejects non-okf format'

    # 10. mcp-serve real interactive JSON-RPC 2.0
    $script:StepCount++
    $McpDataDir = Join-Path $script:TempRoot 'mcp_data'
    $null = Invoke-Memlog -Arguments @('init') -DataDir $McpDataDir
    $null = Invoke-Memlog -Arguments @('profile', 'update', '--project-root', '', '--content', "# MCP Global`n- mcp profile baseline`n") -DataDir $McpDataDir

    $psi = [System.Diagnostics.ProcessStartInfo]::new()
    $psi.FileName = $MemlogExe
    $null = $psi.ArgumentList.Add('mcp-serve')
    $null = $psi.ArgumentList.Add('--data-dir')
    $null = $psi.ArgumentList.Add($McpDataDir)
    $psi.WorkingDirectory = $RepoRoot
    $psi.UseShellExecute = $false
    $psi.RedirectStandardInput = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8
    $psi.StandardErrorEncoding = [System.Text.Encoding]::UTF8
    $McpProc = [System.Diagnostics.Process]::new()
    $McpProc.StartInfo = $psi
    $null = $McpProc.Start()

    try {
        Send-McpLine $McpProc '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"e2e","version":"1.0"}}}'
        $initResp = ConvertFrom-MemlogJson (Read-McpLine $McpProc) 'MCP initialize'
        Assert-True ($initResp.jsonrpc -eq '2.0' -and $initResp.id -eq 1) 'MCP initialize response has matching jsonrpc and id'
        Assert-True ($initResp.result.serverInfo.name -eq 'memlog') 'MCP initialize returns serverInfo'

        Send-McpLine $McpProc '{"jsonrpc":"2.0","method":"notifications/initialized"}'
        Send-McpLine $McpProc '{"jsonrpc":"2.0","id":"tools-list-1","method":"tools/list","params":{}}'
        $listResp = ConvertFrom-MemlogJson (Read-McpLine $McpProc) 'MCP tools/list'
        Assert-True ($listResp.id -eq 'tools-list-1') 'MCP preserves string request id'
        $toolNames = @($listResp.result.tools | ForEach-Object { $_.name })
        foreach ($expectedTool in @('memory_profile_get', 'memory_profile_update', 'memory_search', 'memory_read_context', 'memory_record', 'memory_context', 'memory_retract', 'memory_status')) {
            Assert-True ($toolNames -contains $expectedTool) "MCP tools/list includes $expectedTool"
        }

        $recordParams = @{ project_root = $RepoA; content = 'mcpLiveSignalEcho interactive stdio recorded decision'; touched_files = 'src/engine.rs' } | ConvertTo-Json -Compress
        Send-McpLine $McpProc ('{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"memory_record","arguments":' + $recordParams + '}}')
        $recResp = ConvertFrom-MemlogJson (Read-McpLine $McpProc) 'MCP memory_record'
        Assert-True ($recResp.result.isError -eq $false) 'MCP memory_record succeeds'
        $recPayload = ConvertFrom-MemlogJson $recResp.result.content[0].text 'memory_record text'
        $mcpEvtId = $recPayload.event_id
        Assert-True ($mcpEvtId -like 'evt_*') 'MCP memory_record returns event_id'

        $searchParams = @{ query = 'mcpLiveSignalEcho'; limit = 5 } | ConvertTo-Json -Compress
        Send-McpLine $McpProc ('{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"memory_search","arguments":' + $searchParams + '}}')
        $searchResp = ConvertFrom-MemlogJson (Read-McpLine $McpProc) 'MCP memory_search'
        $mcpHits = @(ConvertFrom-MemlogJson $searchResp.result.content[0].text 'memory_search hits')
        Assert-True ($mcpHits.Count -ge 1) 'MCP memory_search returns recorded hit'
        $mcpFirstHit = $mcpHits[0]
        Assert-True ($mcpFirstHit.PSObject.Properties.Name -contains 'age_days') 'MCP memory_search hit has age_days'
        Assert-True ($mcpFirstHit.PSObject.Properties.Name -contains 'stale' -and $mcpFirstHit.PSObject.Properties.Name -contains 'stale_hint') 'MCP memory_search hit has stale and stale_hint'

        $ctxParams = @{ session_id = 'mcp'; event_id = $mcpEvtId; window_before = 1; window_after = 1; max_bytes = 4096 } | ConvertTo-Json -Compress
        Send-McpLine $McpProc ('{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"memory_read_context","arguments":' + $ctxParams + '}}')
        $ctxResp = ConvertFrom-MemlogJson (Read-McpLine $McpProc) 'MCP memory_read_context'
        Assert-Contains $ctxResp.result.content[0].text 'mcpLiveSignalEcho' 'MCP memory_read_context returns recorded content'

        $profParams = @{ project_root = '' } | ConvertTo-Json -Compress
        Send-McpLine $McpProc ('{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"memory_profile_get","arguments":' + $profParams + '}}')
        $profResp = ConvertFrom-MemlogJson (Read-McpLine $McpProc) 'MCP memory_profile_get'
        Assert-Contains $profResp.result.content[0].text 'mcp profile baseline' 'MCP memory_profile_get returns profile'

        $updParams = @{ project_root = $RepoA; content = "# MCP Project`n- mcp updated profile line`n" } | ConvertTo-Json -Compress
        Send-McpLine $McpProc ('{"jsonrpc":"2.0","id":6,"method":"tools/call","params":{"name":"memory_profile_update","arguments":' + $updParams + '}}')
        $updResp = ConvertFrom-MemlogJson (Read-McpLine $McpProc) 'MCP memory_profile_update'
        Assert-True ($updResp.result.isError -eq $false) 'MCP memory_profile_update succeeds'

        $statusParams = @{ project_root = $RepoA } | ConvertTo-Json -Compress
        Send-McpLine $McpProc ('{"jsonrpc":"2.0","id":7,"method":"tools/call","params":{"name":"memory_status","arguments":' + $statusParams + '}}')
        $stResp = ConvertFrom-MemlogJson (Read-McpLine $McpProc) 'MCP memory_status'
        Assert-True ($stResp.result.isError -eq $false) 'MCP memory_status returns non-error result'
        $mcpStatus = ConvertFrom-MemlogJson $stResp.result.content[0].text 'memory_status payload'
        Assert-True ($mcpStatus.PSObject.Properties.Name -contains 'healthy' -and $mcpStatus.PSObject.Properties.Name -contains 'l2') 'MCP memory_status returns structured health status'

        $memCtxParams = @{ query = 'mcpLiveSignalEcho'; project_root = $RepoA; max_bytes = 4096; limit = 5 } | ConvertTo-Json -Compress
        Send-McpLine $McpProc ('{"jsonrpc":"2.0","id":8,"method":"tools/call","params":{"name":"memory_context","arguments":' + $memCtxParams + '}}')
        $memCtxResp = ConvertFrom-MemlogJson (Read-McpLine $McpProc) 'MCP memory_context'
        Assert-True ($memCtxResp.result.isError -eq $false) 'MCP memory_context returns non-error result'
        Assert-Contains $memCtxResp.result.content[0].text 'mcp updated profile line' 'MCP memory_context includes project profile'
        Assert-Contains $memCtxResp.result.content[0].text 'mcpLiveSignalEcho' 'MCP memory_context includes matching memory hit'

        $retractParams = @{ event_id = $mcpEvtId; project_root = $RepoA; reason = 'e2e retract test' } | ConvertTo-Json -Compress
        Send-McpLine $McpProc ('{"jsonrpc":"2.0","id":9,"method":"tools/call","params":{"name":"memory_retract","arguments":' + $retractParams + '}}')
        $retResp = ConvertFrom-MemlogJson (Read-McpLine $McpProc) 'MCP memory_retract'
        Assert-True ($retResp.result.isError -eq $false) 'MCP memory_retract succeeds'

        Send-McpLine $McpProc ('{"jsonrpc":"2.0","id":10,"method":"tools/call","params":{"name":"memory_search","arguments":' + $searchParams + '}}')
        $afterRetResp = ConvertFrom-MemlogJson (Read-McpLine $McpProc) 'MCP memory_search after retract'
        $afterRetHits = @(ConvertFrom-MemlogJson $afterRetResp.result.content[0].text 'memory_search hits after retract')
        Assert-True ($afterRetHits.Count -eq 0) 'MCP memory_search excludes retracted event'

        $McpProc.StandardInput.Close()
        $exited = $McpProc.WaitForExit(8000)
        Assert-True $exited 'MCP server exits cleanly on stdin EOF'
        Assert-True ($McpProc.ExitCode -eq 0) "MCP server exit code is 0 (got $($McpProc.ExitCode))"
        $McpProc.Dispose()
        $McpProc = $null
    } finally {
        if ($null -ne $McpProc) {
            if (-not $McpProc.HasExited) {
                try { $McpProc.Kill($true) } catch {}
            }
            $McpProc.Dispose()
            $McpProc = $null
        }
    }

    # 11. eval baseline
    $script:StepCount++
    Push-Location $RepoRoot
    try {
        $r = Invoke-Memlog -Arguments @('eval') -DataDir (Join-Path $script:TempRoot 'eval_data')
    } finally {
        Pop-Location
    }
    Assert-Contains $r.StdOut 'recall@5=' 'eval prints metric summary'
    if ($r.StdOut -match 'recall@5=([0-9.]+)\s+recall@10=([0-9.]+)\s+mrr=([0-9.]+)\s+ndcg@10=([0-9.]+)\s+stale_acc=([0-9.]+)') {
        $r5 = [double]$Matches[1]
        $r10 = [double]$Matches[2]
        $mrr = [double]$Matches[3]
        $ndcg = [double]$Matches[4]
        $sacc = [double]$Matches[5]
        Assert-True ($r5 -ge 0.96) "eval recall@5 >= 0.96 (got $r5)"
        Assert-True ([Math]::Abs($r10 - 1.0) -lt 1e-9) "eval recall@10 == 1.0 (got $r10)"
        Assert-True ($mrr -ge 0.97) "eval mrr >= 0.97 (got $mrr)"
        Assert-True ($ndcg -ge 0.95) "eval ndcg@10 >= 0.95 (got $ndcg)"
        Assert-True ([Math]::Abs($sacc - 1.0) -lt 1e-9) "eval stale_acc == 1.0 (got $sacc)"
    } else {
        throw "Could not parse eval summary metrics from: $($r.StdOut)"
    }

    # 12. explain: normal hits, scoring breakdown, and --event filter attribution
    $script:StepCount++
    $r = Invoke-Memlog -Arguments @('explain', 'quasarDecisionAlpha nonexistenttoken', '--project-root', $RepoA, '--limit', '5', '--json') -DataDir $DataDir
    $ex = ConvertFrom-MemlogJson $r.StdOut 'explain --json'
    Assert-True (@($ex.query_tokens).Count -ge 1) 'explain returns query_tokens'
    Assert-True ($ex.total_docs -gt 0 -and $ex.candidate_docs -gt 0 -and $ex.matched_docs -ge 1 -and $ex.avgdl -gt 0) 'explain returns corpus stats'
    Assert-True (@($ex.docs).Count -ge 1 -and @($ex.docs).Count -le 5) 'explain respects limit and returns top hits'
    $topDoc = $ex.docs[0]
    foreach ($field in @('bm25_raw', 'raw_weight', 'role_factor', 'tool_len_factor', 'effective_weight', 'stale', 'stale_factor', 'age_days', 'decay_factor', 'final_score')) {
        Assert-True ($topDoc.PSObject.Properties.Name -contains $field) "explain doc includes $field"
    }
    Assert-True (@($topDoc.matched_terms).Count -ge 1) 'explain doc includes matched_terms'
    $mTerm = $topDoc.matched_terms[0]
    foreach ($field in @('tf', 'df', 'idf', 'bm25_contrib')) {
        Assert-True ($mTerm.PSObject.Properties.Name -contains $field) "matched term includes $field"
    }
    Assert-True (@($topDoc.unmatched_terms) -contains 'nonexistenttoken') 'explain unmatched_terms lists unmatched query token'
    $fixedNow = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds() + 86400
    $r = Invoke-Memlog -Arguments @('search', 'quasarDecisionAlpha', '--project-root', $RepoA, '--limit', '5', '--now', ([string]$fixedNow), '--json') -DataDir $DataDir
    $sHits = @(ConvertFrom-MemlogJson $r.StdOut 'search consistency check')
    Assert-True ([Math]::Abs($sHits[0].age_days - ($fixedNow - $sHits[0].timestamp) / 86400.0) -lt 1e-10) 'search JSON age_days uses the same explicit clock as scoring'
    $rExFixed = Invoke-Memlog -Arguments @('explain', 'quasarDecisionAlpha', '--project-root', $RepoA, '--limit', '5', '--now', ([string]$fixedNow), '--json') -DataDir $DataDir
    $exFixed = ConvertFrom-MemlogJson $rExFixed.StdOut 'explain fixed now'
    foreach ($sd in $exFixed.docs) {
        $sh = $sHits | Where-Object { $_.event_id -eq $sd.event_id } | Select-Object -First 1
        Assert-True ($null -ne $sh -and [Math]::Abs([double]$sh.score - [double]$sd.final_score) -lt 1e-12) "index_search and explain share identical final_score for $($sd.event_id)"
    }

    $r = Invoke-Memlog -Arguments @('explain', 'quasarDecisionAlpha', '--event', $evt1, '--project-root', $RepoB, '--json') -DataDir $DataDir
    $exPrj = ConvertFrom-MemlogJson $r.StdOut 'explain project_root_mismatch'
    Assert-True ($exPrj.target.found -eq $true -and $exPrj.target.filter_reason -eq 'project_root_mismatch') 'explain --event detects project_root_mismatch'
    Assert-True ($exPrj.target.score.PSObject.Properties.Name -contains 'final_score') 'filtered target still reports full score breakdown'

    $r = Invoke-Memlog -Arguments @('explain', 'quasarDecisionAlpha', '--event', $evt1, '--file-filter', 'src/nonexistent_file_filter.rs', '--json') -DataDir $DataDir
    $exFile = ConvertFrom-MemlogJson $r.StdOut 'explain file_filter_mismatch'
    Assert-True ($exFile.target.filter_reason -eq 'file_filter_mismatch') 'explain --event detects file_filter_mismatch'

    $r = Invoke-Memlog -Arguments @('explain', 'zzzqqqunmatchable', '--event', $evt1, '--json') -DataDir $DataDir
    $exZero = ConvertFrom-MemlogJson $r.StdOut 'explain zero_term_match'
    Assert-True ($exZero.target.filter_reason -eq 'zero_term_match') 'explain --event detects zero_term_match'
    Assert-True (@($exZero.target.score.unmatched_terms).Count -ge 1) 'zero_term_match target lists unmatched terms'

    $r = Invoke-Memlog -Arguments @('explain', '--query', 'quasarDecisionAlpha', '--event', $evt1, '--now', '1700000000', '--json') -DataDir $DataDir
    $exHit = ConvertFrom-MemlogJson $r.StdOut 'explain --query --event --now'
    Assert-True ($exHit.target.filter_reason -eq '' -and $exHit.target.found -eq $true) 'explain target with matching terms has empty filter_reason'
    Assert-True ($exHit.target.score.age_days -eq 0.0 -and $exHit.target.score.decay_factor -eq 1.0) 'explicit --now controls decay calculation'

    # Same terms and DF, different order. Only a complete leading identifier earns credit.
    $coverage = foreach ($q in 'quasarDecisionAlpha missingword', 'missingword quasarDecisionAlpha', 'quasar missingword', 'missingword quasar') {
        $probe = Invoke-Memlog -Arguments @('explain', $q, '--event', $evt1, '--json') -DataDir $DataDir
        (ConvertFrom-MemlogJson $probe.StdOut 'identifier coverage').target.score.coverage_factor
    }
    Assert-True ($coverage[0] -gt $coverage[1] -and $coverage[0] -lt 2) 'leading complete identifier increases partial coverage'
    Assert-True ($coverage[2] -eq $coverage[3]) 'camel case prefix alone earns no leading credit'

    # 13. eval: JSON, --out, --only-failed, attribution, baseline regression gate
    $script:StepCount++
    Push-Location $RepoRoot
    try {
        $baselineFile = Join-Path $script:TempRoot 'eval_baseline.json'
        $evalOutFile = Join-Path $script:TempRoot 'eval_report.json'
        $r = Invoke-Memlog -Arguments @('eval', '--json', '--save-baseline', $baselineFile, '--out', $evalOutFile) -DataDir (Join-Path $script:TempRoot 'eval_data')
        $evJson = ConvertFrom-MemlogJson $r.StdOut 'eval --json --save-baseline --out'
        Assert-True ($evJson.recall_at_5 -ge 0.96) 'recall@5 >= 0.96'
        Assert-True ($evJson.recall_at_10 -eq 1.0) 'recall@10 == 1'
        Assert-True ($evJson.mrr -ge 0.97) 'MRR >= 0.97'
        Assert-True ($evJson.ndcg_at_10 -ge 0.95) 'nDCG@10 >= 0.95'
        Assert-True ($evJson.stale_accuracy -eq 1.0) 'stale accuracy == 1'
        Assert-True ($evJson.forbidden_cases -eq 0) 'zero forbidden cases'
        Assert-True ($evJson.total_cases -ge 40 -and @($evJson.cases).Count -eq $evJson.total_cases) 'eval --json reports all golden cases (>=40) as clean JSON'
        Assert-True ($evJson.PSObject.Properties.Name -contains 'forbidden_cases') 'eval JSON includes forbidden_cases'
        Assert-True (Test-Path -LiteralPath $evalOutFile) 'eval --out writes report file'
        $outJson = ConvertFrom-MemlogJson ([System.IO.File]::ReadAllText($evalOutFile)) 'eval --out content'
        Assert-True ($outJson.total_cases -eq $evJson.total_cases) 'eval --out content matches report'
        $baseJson = ConvertFrom-MemlogJson ([System.IO.File]::ReadAllText($baselineFile)) 'saved baseline'
        foreach ($k in @('recall_at_5', 'recall_at_10', 'mrr', 'ndcg_at_10', 'stale_accuracy', 'forbidden_cases')) {
            Assert-True ($baseJson.PSObject.Properties.Name -contains $k) "saved baseline includes $k"
        }
        foreach ($c in $evJson.cases) {
            Assert-True ($c.PSObject.Properties.Name -contains 'attribution') "eval case $($c.case_id) has attribution"
            Assert-True ($c.PSObject.Properties.Name -contains 'missing_ids') "eval case $($c.case_id) has missing_ids"
        }

        $r = Invoke-Memlog -Arguments @('eval', '--json', '--baseline', $baselineFile, '--threshold', '0.01') -DataDir (Join-Path $script:TempRoot 'eval_data')
        $gateOk = ConvertFrom-MemlogJson $r.StdOut 'eval --baseline pass'
        Assert-True ($gateOk.has_regression -eq $false -and @($gateOk.regressions).Count -eq 0) 'eval matching baseline has no regressions and exits 0'

        $regBaseFile = Join-Path $script:TempRoot 'eval_regressed_baseline.json'
        $regBaseText = '{{"recall_at_5":1.200000,"recall_at_10":{0},"mrr":{1},"ndcg_at_10":{2},"stale_accuracy":{3},"forbidden_cases":2}}' -f $baseJson.recall_at_10, $baseJson.mrr, $baseJson.ndcg_at_10, $baseJson.stale_accuracy
        Write-Utf8NoBom $regBaseFile $regBaseText
        $rReg = Invoke-Memlog -Arguments @('eval', '--json', '--baseline', $regBaseFile, '--threshold', '0.01') -DataDir (Join-Path $script:TempRoot 'eval_data') -AllowFailure
        Assert-True ($rReg.ExitCode -eq 2) "eval baseline regression exits with code 2 (got $($rReg.ExitCode))"
        $regJson = ConvertFrom-MemlogJson $rReg.StdOut 'eval regression JSON'
        $regNames = @($regJson.regressions | ForEach-Object { $_.metric })
        Assert-True ($regJson.has_regression -eq $true -and $regNames -contains 'recall_at_5') 'regression report identifies regressed recall_at_5'

        $forbiddenGolden = Join-Path $script:TempRoot 'golden_forbidden_regression.jsonl'
        $fg = (Get-Content -LiteralPath (Join-Path $RepoRoot 'eval/golden.jsonl') -Encoding UTF8)[0] | ConvertFrom-Json
        $fg.forbidden_ids = @('evt_cn_002')
        Write-Utf8NoBom $forbiddenGolden (($fg | ConvertTo-Json -Compress -Depth 10) + "`n")
        $rForb = Invoke-Memlog -Arguments @('eval', '--golden', $forbiddenGolden, '--events', (Join-Path $RepoRoot 'eval/sessions/sample_cn_code.jsonl'), '--json', '--baseline', $baselineFile, '--threshold', '0.01') -DataDir (Join-Path $script:TempRoot 'eval_data') -AllowFailure
        Assert-True ($rForb.ExitCode -eq 2) 'forbidden_cases increase from baseline 0 triggers exit code 2'
        $forbJson = ConvertFrom-MemlogJson $rForb.StdOut 'forbidden_cases regression JSON'
        $forbNames = @($forbJson.regressions | ForEach-Object { $_.metric })
        Assert-True ($forbNames -contains 'forbidden_cases') 'forbidden_cases regression is reported'

        $threshFile = Join-Path $script:TempRoot 'eval_thresh_baseline.json'
        $threshText = '{{"recall_at_5":1.200000,"recall_at_10":{0},"mrr":{1},"ndcg_at_10":{2},"stale_accuracy":{3},"forbidden_cases":0}}' -f $baseJson.recall_at_10, $baseJson.mrr, $baseJson.ndcg_at_10, $baseJson.stale_accuracy
        Write-Utf8NoBom $threshFile $threshText
        $rThresh = Invoke-Memlog -Arguments @('eval', '--json', '--baseline', $threshFile, '--threshold', '0.25') -DataDir (Join-Path $script:TempRoot 'eval_data')
        $thJson = ConvertFrom-MemlogJson $rThresh.StdOut 'eval threshold tolerance'
        Assert-True ($thJson.has_regression -eq $false) 'threshold larger than regression delta tolerates baseline diff'

        # Attribution golden: miss_recall, low_rank, forbidden_hit
        $rawGolden = Get-Content -LiteralPath (Join-Path $RepoRoot 'eval/golden.jsonl') -Encoding UTF8 | Where-Object { $_.Trim().Length -gt 0 }
        $customLines = [System.Collections.Generic.List[string]]::new()
        $c0 = $rawGolden[0] | ConvertFrom-Json
        $c0.expected_ids = @('evt_nonexistent_missing_999')
        $customLines.Add(($c0 | ConvertTo-Json -Compress -Depth 10))
        $c1 = $rawGolden[1] | ConvertFrom-Json
        $c1.forbidden_ids = @('evt_cn_003')
        $customLines.Add(($c1 | ConvertTo-Json -Compress -Depth 10))
        $c2 = $rawGolden[2] | ConvertFrom-Json
        $c2.expected_ids = @('evt_cn_005', 'evt_fake_low_rank_target')
        $customLines.Add(($c2 | ConvertTo-Json -Compress -Depth 10))
        $rankSource = $evJson.cases | Where-Object { @($_.hit_ids).Count -ge 6 } | Select-Object -First 1
        Assert-True ($null -ne $rankSource) 'at least one golden case has >=6 hits to build low_rank fixture'
        $lowRankId = [string]$rankSource.hit_ids[5]
        $c3 = $rawGolden[2] | ConvertFrom-Json
        $c3.id = 'g_custom_low_rank'
        $c3.query = $rankSource.query
        $c3.project_root = $rankSource.project_root
        $c3.expected_ids = @($lowRankId)
        $c3.forbidden_ids = @()
        $customLines.Add(($c3 | ConvertTo-Json -Compress -Depth 10))
        $customGolden = Join-Path $script:TempRoot 'golden_attribution.jsonl'
        Write-Utf8NoBom $customGolden (($customLines -join "`n") + "`n")
        $rAttr = Invoke-Memlog -Arguments @('eval', '--golden', $customGolden, '--events', (Join-Path $RepoRoot 'eval/sessions/sample_cn_code.jsonl'), '--json', '--only-failed', '--no-fail') -DataDir (Join-Path $script:TempRoot 'eval_data')
        $attrJson = ConvertFrom-MemlogJson $rAttr.StdOut 'eval attribution json'
        Assert-True ($attrJson.total_cases -eq 4 -and $attrJson.failed_cases -ge 3 -and @($attrJson.cases).Count -eq $attrJson.failed_cases) '--only-failed filters cases array without changing total_cases'
        $labels = @($attrJson.cases | ForEach-Object { $_.attributions } | ForEach-Object { $_ })
        Assert-True ($labels -contains 'miss_recall') 'attribution includes miss_recall'
        Assert-True ($labels -contains 'forbidden_hit') 'attribution includes forbidden_hit'
        Assert-True ($labels -contains 'low_rank') 'attribution includes low_rank'
        $missCase = $attrJson.cases | Where-Object { $_.attributions -contains 'miss_recall' } | Select-Object -First 1
        Assert-True (@($missCase.missing_ids) -contains 'evt_nonexistent_missing_999') 'missing_ids lists exact missing expected id'
        $forbCase = $attrJson.cases | Where-Object { $_.attributions -contains 'forbidden_hit' } | Select-Object -First 1
        Assert-True (@($forbCase.forbidden_hit_ids).Count -ge 1) 'forbidden_hit_ids lists matched forbidden id'
    } finally {
        Pop-Location
    }

    # 14. doctor --deep: read-only deep integrity, offset drift, L1/L2 consistency
    $script:StepCount++
    $DeepData = Join-Path $script:TempRoot 'deep_doctor_data'
    $null = Invoke-Memlog -Arguments @('init') -DataDir $DeepData
    $evA = (Invoke-Memlog -Arguments @('record', '--content', 'deepDoctorAlpha baseline decision content', '--project-root', $RepoA, '--session', 'deep_s1', '--touched-files', 'src/engine.rs', '--role', 'decision') -DataDir $DeepData).StdOut.Trim()
    $evB = (Invoke-Memlog -Arguments @('record', '--content', 'deepDoctorBeta second baseline event', '--project-root', $RepoA, '--session', 'deep_s1') -DataDir $DeepData).StdOut.Trim()
    $null = Invoke-Memlog -Arguments @('sleep', '--shallow') -DataDir $DeepData
    $r = Invoke-Memlog -Arguments @('doctor', '--deep', '--json') -DataDir $DeepData
    $healthyDeep = ConvertFrom-MemlogJson $r.StdOut 'healthy doctor --deep'
    Assert-True ($healthyDeep.deep.ok -eq $true -and $healthyDeep.deep.error_count -eq 0) 'healthy database passes doctor --deep with exit 0'
    $r = Invoke-Memlog -Arguments @('doctor', '--deep') -DataDir $DeepData
    Assert-Contains $r.StdOut 'doctor --deep:' 'doctor --deep text mode prints report'

    # Inject real source-offset drift
    $driftSource = Join-Path $script:TempRoot 'drift_source.jsonl'
    $driftContent = '{"type":"message","content":"pending incremental bytes"}' + "`n"
    Write-Utf8NoBom $driftSource $driftContent
    $driftFileSize = (Get-Item -LiteralPath $driftSource).Length
    $offsetsPath = Join-Path $DeepData 'l2/offsets.json'
    $offsetsMap = [ordered]@{}
    $offsetsMap[$driftSource] = $driftFileSize + 5000
    $offsetsMap['D:/nonexistent_missing_source_for_deep.jsonl'] = 123
    Write-Utf8NoBom $offsetsPath (($offsetsMap | ConvertTo-Json -Compress))

    # Inject pending_bytes entry in a second valid small file, then offset 0
    $pendingSource = Join-Path $script:TempRoot 'pending_source.jsonl'
    Write-Utf8NoBom $pendingSource ('{"message":"' + ('x' * 120) + '"}' + "`n")
    $offsetsMap2 = [ordered]@{}
    $offsetsMap2[$driftSource] = $driftFileSize + 5000
    $offsetsMap2['D:/nonexistent_missing_source_for_deep.jsonl'] = 123
    $offsetsMap2[$pendingSource] = 0
    Write-Utf8NoBom $offsetsPath (($offsetsMap2 | ConvertTo-Json -Compress))

    # Inject corrupt L2 JSONL lines with non-ASCII prefix so byte offsets differ from char offsets
    $l2Path = Join-Path $DeepData 'l2/events.jsonl'
    $prefixText = [System.IO.File]::ReadAllText($l2Path, [System.Text.Encoding]::UTF8)
    $bad1 = '{"id":"evt_bad_json","broken":'
    $bad2 = '{"id":"evt_missing_field","role":"user","content":"缺字段","timestamp":1700000001}'
    $bad3 = '{"id":"evt_bad_role","session_id":"s","role":"superuser","content":"bad role","timestamp":1700000002,"weight":1.0}'
    $bad4 = '{"id":"evt_bad_weight","session_id":"s","role":"user","content":"bad weight","timestamp":1700000003,"weight":-2.5}'
    $dupEvt = '{"id":"' + $evB + '","session_id":"deep_s1","role":"user","content":"重复 event id","timestamp":1700000004,"weight":1.0}'
    $newValid = '{"id":"evt_unindexed_new","session_id":"deep_s1","project_root":"' + ($RepoA -replace '\\', '/') + '","role":"user","content":"unindexed new event","timestamp":1700000005,"weight":1.0}'
    $injectedLines = @($bad1, $bad2, $bad3, $bad4, $dupEvt, $newValid)
    $utf8 = [System.Text.UTF8Encoding]::new($false)
    $appendText = ($injectedLines -join "`r`n") + "`r`n"
    [System.IO.File]::AppendAllText($l2Path, $appendText, $utf8)

    # Compute exact expected line number and byte offset of bad1 (line 3 -> 0-based index 2)
    $baseLineCount = @($prefixText -split "`n").Count - 1
    $expectedBadLine = $baseLineCount + 1
    $expectedBadByteOffset = $utf8.GetByteCount($prefixText)

    # Inject L1 orphan event
    $indexPath = Join-Path $DeepData 'l1/index.dat'
    $orphanLine = '{"id":"evt_orphan_l1_only","session_id":"deep_s1","project_root":"' + ($RepoA -replace '\\', '/') + '","timestamp":1700000000,"stale":false,"touched_files":"","snippet":"orphan"}'
    Add-Utf8NoBom $indexPath ($orphanLine + "`n")

    $l2HashBefore = Get-Sha256OfFile $l2Path
    $l2BytesBefore = (Get-Item -LiteralPath $l2Path).Length
    $rBad = Invoke-Memlog -Arguments @('doctor', '--deep', '--json') -DataDir $DeepData -AllowFailure
    Assert-True ($rBad.ExitCode -eq 1) "doctor --deep exits 1 on error-level issues (got $($rBad.ExitCode))"
    $badJson = ConvertFrom-MemlogJson $rBad.StdOut 'doctor --deep broken json'
    Assert-True ($badJson.deep.ok -eq $false -and $badJson.deep.error_count -gt 0) 'deep report marks ok=false and positive error_count'
    $codes = @($badJson.deep.issues | ForEach-Object { $_.code })
    foreach ($expectedCode in @('invalid_json', 'missing_required_field', 'invalid_role', 'invalid_weight', 'duplicate_event_id', 'source_missing', 'offset_ahead_of_eof', 'pending_bytes', 'l1_orphan_event', 'l1_behind_l2')) {
        Assert-True ($codes -contains $expectedCode) "doctor --deep detects $expectedCode (got: $($codes -join ','))"
    }
    $badJsonIssue = $badJson.deep.issues | Where-Object { $_.code -eq 'invalid_json' } | Select-Object -First 1
    Assert-True ($badJsonIssue.line -eq $expectedBadLine) "invalid_json line number exact ($($badJsonIssue.line) == $expectedBadLine)"
    Assert-True ($badJsonIssue.byte_offset -eq $expectedBadByteOffset) "invalid_json byte_offset exact ($($badJsonIssue.byte_offset) == $expectedBadByteOffset)"
    Assert-True (@($badJson.deep.repair_commands).Count -ge 1) 'doctor --deep provides actionable repair commands'
    Assert-True ((Get-Sha256OfFile $l2Path) -eq $l2HashBefore) 'doctor --deep never modifies L2 events.jsonl'
    Assert-True ((Get-Item -LiteralPath $l2Path).Length -eq $l2BytesBefore) 'L2 byte length unchanged after deep doctor'

    $rBadText = Invoke-Memlog -Arguments @('doctor', '--deep') -DataDir $DeepData -AllowFailure
    Assert-True ($rBadText.ExitCode -eq 1 -and $rBadText.StdOut.Contains('invalid_json') -and $rBadText.StdOut.Contains('memlog sleep')) 'doctor --deep text mode reports issues and repair commands with exit 1'
    $null = $evA

    # 15. record --supersedes, retract --event, explain --event superseded/retracted, read-only diagnostics
    $script:StepCount++
    $SupData = Join-Path $script:TempRoot 'sup_ret_cli_data'
    $null = Invoke-Memlog -Arguments @('init') -DataDir $SupData
    $l2SupPath = Join-Path $SupData 'l2/events.jsonl'

    $l2B0 = Get-L2Snapshot $SupData
    $r = Invoke-Memlog -Arguments @('record', '--content', 'chainSupTarget quasarPoolSize initial pool size 10 decision', '--project-root', $RepoA, '--session', 'sup_s1', '--touched-files', 'src/pool.rs', '--role', 'decision') -DataDir $SupData
    $evtSupA = $r.StdOut.Trim()
    Assert-L2AppendOnly $l2B0 (Get-L2Snapshot $SupData) 'after supersede base record A'

    $l2B1 = Get-L2Snapshot $SupData
    $r = Invoke-Memlog -Arguments @('record', '--content', 'chainSupTarget quasarPoolSize upgraded pool size 32 decision', '--project-root', $RepoA, '--session', 'sup_s1', '--touched-files', 'src/pool.rs', '--role', 'decision', '--supersedes', $evtSupA) -DataDir $SupData
    $evtSupB = $r.StdOut.Trim()
    $l2AfterB = Get-L2Snapshot $SupData
    Assert-L2AppendOnly $l2B1 $l2AfterB 'after record --supersedes B'
    $supLines = @($l2AfterB.Trim() -split "`n")
    $lastSupEv = ($supLines[$supLines.Count - 1]) | ConvertFrom-Json
    Assert-True ($lastSupEv.tool_name -eq "supersedes:$evtSupA" -and $lastSupEv.id -eq $evtSupB) 'record --supersedes persists supersedes:<id> marker in L2'

    $r = Invoke-Memlog -Arguments @('search', 'chainSupTarget', '--project-root', $RepoA, '--json') -DataDir $SupData
    $hitsSup = @(ConvertFrom-MemlogJson $r.StdOut 'search superseded pair')
    $posA = -1; $posB = -1
    for ($k = 0; $k -lt $hitsSup.Count; $k++) {
        if ($hitsSup[$k].event_id -eq $evtSupA -and $posA -lt 0) { $posA = $k }
        if ($hitsSup[$k].event_id -eq $evtSupB -and $posB -lt 0) { $posB = $k }
    }
    Assert-True ($posA -ge 0 -and $posB -ge 0 -and $posB -lt $posA) 'superseding decision ranks ahead of superseded event without hiding it'

    $r = Invoke-Memlog -Arguments @('explain', 'chainSupTarget', '--event', $evtSupA, '--json') -DataDir $SupData
    $exSupA = ConvertFrom-MemlogJson $r.StdOut 'explain superseded target A'
    Assert-True ($exSupA.target.found -eq $true -and $exSupA.target.score.superseded -eq $true) 'explain --event reports superseded=true for superseded event'
    Assert-True ([Math]::Abs([double]$exSupA.target.score.superseded_factor - 0.2) -lt 1e-9) 'superseded target has superseded_factor=0.2'
    Assert-True ($exSupA.target.filter_reason -eq '' -and $exSupA.target.rank -ge 2) 'superseded target remains matched with filter_reason empty and demoted rank'

    $r = Invoke-Memlog -Arguments @('record', '--content', 'chainSupTarget quasarPoolSize final pool size 64 with PgBouncer decision', '--project-root', $RepoA, '--session', 'sup_s2', '--touched-files', 'src/pool.rs', '--role', 'decision', '--supersedes', $evtSupB) -DataDir $SupData
    $evtSupC = $r.StdOut.Trim()
    $null = Invoke-Memlog -Arguments @('sleep', '--shallow') -DataDir $SupData

    $r = Invoke-Memlog -Arguments @('search', 'chainSupTarget', '--project-root', $RepoA, '--json') -DataDir $SupData
    $hitsChain = @(ConvertFrom-MemlogJson $r.StdOut 'search chain after shallow sleep')
    Assert-True ($hitsChain.Count -ge 3 -and $hitsChain[0].event_id -eq $evtSupC) 'after shallow sleep latest decision C ranks #1 in A->B->C chain'
    foreach ($oldPair in @(@($evtSupA, 'A'), @($evtSupB, 'B'))) {
        $r = Invoke-Memlog -Arguments @('explain', 'chainSupTarget', '--event', $oldPair[0], '--json') -DataDir $SupData
        $exOld = ConvertFrom-MemlogJson $r.StdOut "explain superseded $($oldPair[1]) after shallow sleep"
        Assert-True ($exOld.target.score.superseded -eq $true) "explain after shallow sleep marks chain ancestor $($oldPair[1]) superseded=true"
    }
    $r = Invoke-Memlog -Arguments @('explain', 'chainSupTarget', '--event', $evtSupC, '--json') -DataDir $SupData
    $exCur = ConvertFrom-MemlogJson $r.StdOut 'explain chain head C'
    Assert-True ($exCur.target.score.superseded -eq $false -and $exCur.target.rank -eq 1) 'explain chain head C has superseded=false and rank=1'

    $l2BeforeRet = Get-L2Snapshot $SupData
    $r = Invoke-Memlog -Arguments @('retract', '--event', $evtSupC, '--reason', 'retractWrongPoolSize erroneous pool config', '--project-root', $RepoA, '--session', 'sup_s3') -DataDir $SupData
    $retMarkerId = $r.StdOut.Trim()
    Assert-True ($retMarkerId.StartsWith('evt_') -and $retMarkerId -ne $evtSupC) 'retract --event returns new marker event id'
    $l2AfterRet = Get-L2Snapshot $SupData
    Assert-L2AppendOnly $l2BeforeRet $l2AfterRet 'after retract --event'
    $retLines = @($l2AfterRet.Trim() -split "`n")
    $retLineObj = ($retLines[$retLines.Count - 1]) | ConvertFrom-Json
    Assert-True ($retLineObj.id -eq $retMarkerId -and $retLineObj.tool_name -eq "retract:$evtSupC" -and $retLineObj.content -eq 'retractWrongPoolSize erroneous pool config') 'retract marker JSON fields persisted accurately'

    $r = Invoke-Memlog -Arguments @('search', 'chainSupTarget', '--project-root', $RepoA, '--json') -DataDir $SupData
    $hitsAfterRet = @(ConvertFrom-MemlogJson $r.StdOut 'search after retract')
    Assert-True (@($hitsAfterRet | Where-Object { $_.event_id -eq $evtSupC }).Count -eq 0) 'search excludes retracted event C'
    $r = Invoke-Memlog -Arguments @('search', 'retractWrongPoolSize', '--project-root', $RepoA, '--json') -DataDir $SupData
    $hitsMarkerSearch = @(ConvertFrom-MemlogJson $r.StdOut 'search retract marker text')
    Assert-True (@($hitsMarkerSearch | Where-Object { $_.event_id -eq $retMarkerId }).Count -eq 0) 'retract marker itself is not indexed as a retrievable document'

    $r = Invoke-Memlog -Arguments @('explain', 'chainSupTarget', '--event', $evtSupC, '--json') -DataDir $SupData
    $exRet = ConvertFrom-MemlogJson $r.StdOut 'explain --event retracted target'
    Assert-True ($exRet.target.found -eq $true -and $exRet.target.filter_reason -eq 'retracted') 'explain --event reports target filter_reason=retracted'
    Assert-True ($exRet.filter_reason -eq 'retracted') 'explain top-level filter_reason is retracted'
    Assert-True (@($exRet.docs | Where-Object { $_.event_id -eq $evtSupC }).Count -eq 0) 'explain docs excludes retracted event C'

    function Get-DiagnosticTreeDigest([string]$Root) {
        $rows = foreach ($file in (Get-ChildItem -LiteralPath $Root -Force -File -Recurse | Sort-Object FullName)) {
            "$($file.FullName) $(Get-Sha256OfFile $file.FullName)"
        }
        return ($rows -join "|")
    }
    $treeBefore = Get-DiagnosticTreeDigest $SupData
    $watchFiles = @('l2/events.jsonl', 'l1/index.dat', 'l2/offsets.json', 'l0/global.md')
    $hashBeforeDiag = @{}
    foreach ($wf in $watchFiles) { $hashBeforeDiag[$wf] = Get-Sha256OfFile (Join-Path $SupData $wf) }
    $null = Invoke-Memlog -Arguments @('explain', 'chainSupTarget', '--event', $evtSupC, '--json') -DataDir $SupData
    $null = Invoke-Memlog -Arguments @('status', '--json') -DataDir $SupData
    $null = Invoke-Memlog -Arguments @('doctor', '--json') -DataDir $SupData
    $null = Invoke-Memlog -Arguments @('doctor', '--deep', '--json') -DataDir $SupData -AllowFailure
    $diagExportDir = Join-Path $script:TempRoot 'sup_diag_export'
    $null = Invoke-Memlog -Arguments @('export', '--format', 'okf', '--out', $diagExportDir) -DataDir $SupData
    foreach ($wf in $watchFiles) {
        Assert-True ((Get-Sha256OfFile (Join-Path $SupData $wf)) -eq $hashBeforeDiag[$wf]) "read-only diagnostics do not modify $wf"
    }

    Assert-True ((Get-DiagnosticTreeDigest $SupData) -ceq $treeBefore) 'all diagnostic paths preserve every file and create no state'

    # 16. Real git worktree path normalization across record / search / explain / MCP-compatible boundaries
    $script:StepCount++
    $WtMain = Join-Path $script:TempRoot 'wt_main_repo'
    $null = New-Item -ItemType Directory -Path $WtMain -Force
    $null = Invoke-NativeCapture 'git' @('init') $WtMain
    $null = Invoke-NativeCapture 'git' @('config', 'user.email', 'e2e@example.local') $WtMain
    $null = Invoke-NativeCapture 'git' @('config', 'user.name', 'E2E Tester') $WtMain
    Write-Utf8NoBom (Join-Path $WtMain 'README.md') "worktree main repo`n"
    $null = Invoke-NativeCapture 'git' @('add', 'README.md') $WtMain
    $null = Invoke-NativeCapture 'git' @('commit', '-m', 'init') $WtMain
    $WtPath = Join-Path $script:TempRoot 'wt_linked_dir'
    $wtAdd = Invoke-NativeCapture 'git' @('-C', $WtMain, 'worktree', 'add', '-b', 'feature/wt-mem', $WtPath) $script:TempRoot
    Assert-True ($wtAdd.ExitCode -eq 0) "git worktree add succeeds: $($wtAdd.StdErr)"

    $r = Invoke-Memlog -Arguments @('record', '--content', 'wtBridgeUniqueSignal cross worktree shared decision', '--project-root', $WtPath, '--session', 'wt_sess_1', '--role', 'decision') -DataDir $SupData
    $wtEvtId = $r.StdOut.Trim()
    $wtL2Lines = @((Get-L2Snapshot $SupData) -split "`n" | Where-Object { $_.Trim().Length -gt 0 })
    $wtStored = $wtL2Lines[$wtL2Lines.Count - 1] | ConvertFrom-Json
    Assert-True ($wtStored.id -eq $wtEvtId -and $wtStored.project_root -notmatch 'wt_linked_dir') 'record from linked git worktree resolves project_root to main repo root'

    foreach ($prArg in @($WtMain, $WtPath)) {
        $r = Invoke-Memlog -Arguments @('search', 'wtBridgeUniqueSignal', '--project-root', $prArg, '--json') -DataDir $SupData
        $wHits = @(ConvertFrom-MemlogJson $r.StdOut "search worktree project-root $prArg")
        Assert-True (@($wHits | Where-Object { $_.event_id -eq $wtEvtId }).Count -ge 1) "search --project-root finds cross-worktree event when given $prArg"
        $r = Invoke-Memlog -Arguments @('explain', 'wtBridgeUniqueSignal', '--project-root', $prArg, '--json') -DataDir $SupData
        $wEx = ConvertFrom-MemlogJson $r.StdOut "explain worktree project-root $prArg"
        Assert-True (@($wEx.docs | Where-Object { $_.event_id -eq $wtEvtId }).Count -ge 1) "explain --project-root finds cross-worktree event when given $prArg"
    }


    # 17. Optional hybrid search (local-hash + external OpenAI-compatible HTTP + vectors.dat incremental/compaction)
    $script:StepCount++
    $HybData = Join-Path $script:TempRoot 'hyb_data'
    $null = Invoke-Memlog -Arguments @('init') -DataDir $HybData
    $h1 = (Invoke-Memlog -Arguments @('record', '--content', 'hybTopicAlpha 事件驱动同步队列 消除轮询延迟', '--project-root', $RepoA, '--role', 'decision') -DataDir $HybData).StdOut.Trim()
    $h2 = (Invoke-Memlog -Arguments @('record', '--content', 'hybTopicBeta 本地优先只追加日志 存储层架构', '--project-root', $RepoA, '--role', 'decision') -DataDir $HybData).StdOut.Trim()
    $h3 = (Invoke-Memlog -Arguments @('record', '--content', 'hybTopicGamma 无关界面配色 按钮圆角讨论', '--project-root', $RepoA, '--role', 'assistant') -DataDir $HybData).StdOut.Trim()
    $h4 = (Invoke-Memlog -Arguments @('record', '--content', 'retractInHybToken 事件驱动同步向量通道测试', '--project-root', $RepoA, '--role', 'decision') -DataDir $HybData).StdOut.Trim()

    $defaultExplain = ConvertFrom-MemlogJson (Invoke-Memlog -Arguments @('explain', '事件驱动 同步', '--project-root', $RepoA, '--now', '1800000000', '--json') -DataDir $HybData).StdOut 'default explain before hybrid'
    Assert-True ($defaultExplain.hybrid_enabled -eq $false -and $defaultExplain.vector_active -eq $false) 'default explain keeps hybrid disabled by default'

    $l2BeforeVec = Get-Sha256OfFile (Join-Path $HybData 'l2/events.jsonl')
    $slV = ConvertFrom-MemlogJson (Invoke-Memlog -Arguments @('sleep', '--shallow', '--embed-backend', 'local-hash', '--json') -DataDir $HybData).StdOut 'sleep with local-hash vectors'
    Assert-True ($slV.executed -eq $true -and $slV.vec_written -eq 4 -and $slV.vec_error -eq '') 'shallow sleep generates 4 local-hash vectors into vectors.dat'
    $vecPath = Join-Path $HybData 'l1/vectors.dat'
    Assert-True (Test-Path -LiteralPath $vecPath) 'l1/vectors.dat exists after embedding sleep'
    Assert-True ((Get-Sha256OfFile (Join-Path $HybData 'l2/events.jsonl')) -eq $l2BeforeVec) 'embedding sleep never modifies L2'

    $retH4Marker = (Invoke-Memlog -Arguments @('retract', '--event', $h4, '--reason', 'hyb retract check', '--project-root', $RepoA) -DataDir $HybData).StdOut.Trim()

    $sHyb = @(ConvertFrom-MemlogJson (Invoke-Memlog -Arguments @('search', '事件驱动 同步', '--project-root', $RepoA, '--embed-backend', 'local-hash', '--json') -DataDir $HybData).StdOut 'hybrid search')
    Assert-True ($sHyb.Count -ge 1 -and @($sHyb | Where-Object { $_.event_id -eq $h1 }).Count -ge 1) 'hybrid search returns matching memory'
    Assert-True (@($sHyb | Where-Object { $_.event_id -eq $h4 }).Count -eq 0) 'hybrid search excludes retracted event even when its vector exists in vectors.dat'

    $exHyb = ConvertFrom-MemlogJson (Invoke-Memlog -Arguments @('explain', '事件驱动 同步', '--project-root', $RepoA, '--embed-backend', 'local-hash', '--limit', '5', '--now', '1800000000', '--json') -DataDir $HybData).StdOut 'hybrid explain'
    Assert-True ($exHyb.hybrid_enabled -eq $true -and $exHyb.vector_active -eq $true) 'hybrid explain reports hybrid_enabled and vector_active true'
    Assert-True ($exHyb.embed_backend -eq 'local-hash:local-hash-384') 'explain reports embed_backend model tag'
    Assert-True (@($exHyb.docs).Count -ge 1 -and @($exHyb.docs).Count -le 5) 'hybrid explain respects --limit'
    foreach ($hd in $exHyb.docs) {
        foreach ($f in @('bm25_rank', 'vector_rank', 'vector_score', 'rrf_score')) {
            Assert-True ($hd.PSObject.Properties.Name -contains $f) "hybrid explain doc includes $f"
        }
        Assert-True ($hd.vector_rank -ge 1 -and $hd.rrf_score -gt 0) 'hybrid active doc has positive vector_rank and rrf_score'
    }
    $prevRrf = [double]::MaxValue
    foreach ($hd in $exHyb.docs) {
        Assert-True ([double]$hd.rrf_score -le $prevRrf + 1e-12) 'hybrid explain docs ordered by descending rrf_score'
        $prevRrf = [double]$hd.rrf_score
        $bmDoc = @($defaultExplain.docs | Where-Object { $_.event_id -eq $hd.event_id } | Select-Object -First 1)
        if ($bmDoc.Count -eq 1) {
            Assert-True ([Math]::Abs([double]$hd.final_score - [double]$bmDoc[0].final_score) -lt 1e-9) 'hybrid explain still reports identical BM25 final_score kernel value'
        }
    }
    $exHybTarget = ConvertFrom-MemlogJson (Invoke-Memlog -Arguments @('explain', '事件驱动 同步', '--event', $h4, '--project-root', $RepoA, '--embed-backend', 'local-hash', '--json') -DataDir $HybData).StdOut 'hybrid explain retracted target'
    Assert-True ($exHybTarget.target.filter_reason -eq 'retracted' -and $exHybTarget.target.vector_rank -eq 0 -and [double]$exHybTarget.target.vector_score -eq 0.0) 'hybrid explain retracted target has filter_reason=retracted and zero vector rank'

    $h5 = (Invoke-Memlog -Arguments @('record', '--content', 'hybDeltaOnlyToken incremental vector append check', '--project-root', $RepoA, '--role', 'decision') -DataDir $HybData).StdOut.Trim()
    $slV2 = ConvertFrom-MemlogJson (Invoke-Memlog -Arguments @('sleep', '--shallow', '--embed-backend', 'local-hash', '--json') -DataDir $HybData).StdOut 'second vector sleep'
    Assert-True ($slV2.vec_written -eq 1 -and $slV2.vec_error -eq '') 'shallow sleep only embeds newly added events incrementally (1 new vector)'

    $slDeepV = ConvertFrom-MemlogJson (Invoke-Memlog -Arguments @('sleep', '--deep', '--embed-backend', 'local-hash', '--json') -DataDir $HybData).StdOut 'deep sleep vector compaction'
    Assert-True ($slDeepV.vec_written -ge 5 -and $slDeepV.vec_error -eq '') 'deep sleep rebuilds/compacts vector store'
    $vecLines = @(Get-Content -LiteralPath $vecPath -Encoding UTF8 | Where-Object { $_.Trim().Length -gt 0 })
    $vecJoined = ($vecLines -join "`n")
    Assert-True ($vecLines.Count -eq 5 -and -not $vecJoined.Contains($retH4Marker)) 'compacted vectors.dat has exactly 5 non-marker events and excludes retract marker rows'

    $listener = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0)
    $listener.Start()
    $freePort = ([System.Net.IPEndPoint]$listener.LocalEndpoint).Port
    $srvState = [hashtable]::Synchronized(@{ stop = $false; lastError = ''; count = 0 })

    $srvCode = @'
param($l, $st)
$served = 0
while (-not $st.stop) {
    if ($l.Pending()) {
        $client = $l.AcceptTcpClient()
        try {
            $stream = $client.GetStream()
            $stream.ReadTimeout = 5000
            $ms = [System.IO.MemoryStream]::new()
            $tmp = New-Object byte[] 8192
            $headEnd = -1
            while ($headEnd -lt 0) {
                $rn = $stream.Read($tmp, 0, $tmp.Length)
                if ($rn -le 0) { throw 'client closed before headers' }
                $ms.Write($tmp, 0, $rn)
                $allB = $ms.ToArray()
                for ($k = 0; $k -le $allB.Length - 4; $k++) {
                    if ($allB[$k] -eq 13 -and $allB[$k+1] -eq 10 -and $allB[$k+2] -eq 13 -and $allB[$k+3] -eq 10) { $headEnd = $k; break }
                }
            }
            $hdrText = [System.Text.Encoding]::ASCII.GetString($ms.ToArray(), 0, $headEnd)
            $cl = 0
            if ($hdrText -match 'Content-Length: (\d+)') { $cl = [int]$Matches[1] }
            while (($ms.Length - ($headEnd + 4)) -lt $cl) {
                $rn2 = $stream.Read($tmp, 0, $tmp.Length)
                if ($rn2 -le 0) { break }
                $ms.Write($tmp, 0, $rn2)
            }
            $reqBody = [System.Text.Encoding]::UTF8.GetString($ms.ToArray(), $headEnd + 4, $cl)
            $reqJson = $reqBody | ConvertFrom-Json
            $n = @($reqJson.input).Count
            $items = @()
            # Character bigram frequency embedding, computed independently per input.
            if ($reqJson.model -ne 'char-bigram-256') { throw 'unsupported model' }
            for ($i = 0; $i -lt $n; $i++) {
                $chars = (' ' + $reqJson.input[$i].ToLowerInvariant() + ' ').ToCharArray()
                $v = [double[]]::new(256)
                for ($j = 1; $j -lt $chars.Length; $j++) {
                    $slot = (31 * [int]$chars[$j - 1] + [int]$chars[$j]) % $v.Length
                    $v[$slot]++
                }
                $norm = [math]::Sqrt(($v | ForEach-Object { $_ * $_ } | Measure-Object -Sum).Sum)
                for ($j = 0; $j -lt $v.Length; $j++) { $v[$j] /= $norm }
                $items += @{ index = $i; embedding = $v }
            }
            $respBody = (@{ data = $items } | ConvertTo-Json -Compress -Depth 5)
            $respBytes = [System.Text.Encoding]::UTF8.GetBytes($respBody)
            $hdr = "HTTP/1.1 200 OK`r`nContent-Type: application/json`r`nContent-Length: $($respBytes.Length)`r`nConnection: close`r`n`r`n"
            $hb = [System.Text.Encoding]::ASCII.GetBytes($hdr)
            $stream.Write($hb, 0, $hb.Length)
            $stream.Write($respBytes, 0, $respBytes.Length)
            $served++
        } catch { $st.lastError = $_.Exception.Message } finally { try { $client.Close() } catch {}; $st.count = $st.count + 1 }
    } else {
        Start-Sleep -Milliseconds 10
    }
}
return $served
'@

    $httpPs = [System.Management.Automation.PowerShell]::Create()
    $null = $httpPs.AddScript($srvCode).AddArgument($listener).AddArgument($srvState)
    $httpAsync = $httpPs.BeginInvoke()
    try {
        $epUrl = "http://127.0.0.1:$freePort/v1/embeddings"
        $slO = ConvertFrom-MemlogJson (Invoke-Memlog -Arguments @('sleep', '--shallow', '--embed-backend', 'openai', '--embed-endpoint', $epUrl, '--embed-model', 'char-bigram-256', '--json') -DataDir $HybData).StdOut 'sleep openai backend'
        Assert-True ($slO.vec_error -eq '') "external openai-compatible HTTP embedding sleep succeeds without error (got $($slO.vec_error); srvCount=$($srvState.count) srvErr=$($srvState.lastError))"
        $exO = ConvertFrom-MemlogJson (Invoke-Memlog -Arguments @('explain', '事件驱动 同步', '--project-root', $RepoA, '--embed-backend', 'openai', '--embed-endpoint', $epUrl, '--embed-model', 'char-bigram-256', '--json') -DataDir $HybData).StdOut 'explain openai backend'
        Assert-True ($exO.vector_active -eq $true -and $exO.embed_backend -eq 'openai:char-bigram-256') 'external openai HTTP backend activates vector channel in explain'
        Assert-True (@($exO.docs | Where-Object { $_.vector_rank -ge 1 -and $_.rrf_score -gt 0 }).Count -ge 1) 'external openai vector hits carry vector_rank and rrf_score'

        Assert-True (@($exO.docs | Where-Object { $_.event_id -eq $h1 -and $_.vector_rank -eq 1 }).Count -eq 1) 'event-driven query ranks matching vector first'
        $exStorage = ConvertFrom-MemlogJson (Invoke-Memlog -Arguments @('explain', '本地优先只追加日志', '--project-root', $RepoA, '--embed-backend', 'openai', '--embed-endpoint', $epUrl, '--embed-model', 'char-bigram-256', '--json') -DataDir $HybData).StdOut 'storage vector ranking'
        Assert-True (@($exStorage.docs | Where-Object { $_.event_id -eq $h2 -and $_.vector_rank -eq 1 }).Count -eq 1) 'different query changes external vector winner'

        $exFallback = ConvertFrom-MemlogJson (Invoke-Memlog -Arguments @('explain', '事件驱动', '--project-root', $RepoA, '--embed-backend', 'openai', '--embed-endpoint', 'http://127.0.0.1:1/v1/embeddings', '--embed-model', 'char-bigram-256', '--json') -DataDir $HybData).StdOut 'openai fallback explain'
        Assert-True ($exFallback.hybrid_enabled -eq $true -and $exFallback.vector_active -eq $false -and $exFallback.hybrid_note.Length -gt 0) 'unreachable external embed backend falls back to BM25 with hybrid_note'
        Assert-True (@($exFallback.docs).Count -ge 1) 'fallback explain still returns BM25 docs'
    } finally {
        $srvState.stop = $true
        $listener.Stop()
        try { $null = $httpPs.EndInvoke($httpAsync) } catch {}
        $httpPs.Dispose()
    }


    # 18. L1 segment sharding: incremental delta append, compaction, read-only search/explain, fallback
    $script:StepCount++
    $SegData = Join-Path $script:TempRoot 'seg_shard_data'
    $null = Invoke-Memlog -Arguments @('init') -DataDir $SegData
    $segA = (Invoke-Memlog -Arguments @('record', '--content', 'segShardAlpha 中文分词 索引方案 初始事件', '--project-root', $RepoA, '--session', 'seg_s1', '--touched-files', 'src/engine.rs', '--role', 'decision') -DataDir $SegData).StdOut.Trim()
    $segB = (Invoke-Memlog -Arguments @('record', '--content', 'segShardBeta append only 日志 增量事件', '--project-root', $RepoA, '--session', 'seg_s1', '--role', 'decision') -DataDir $SegData).StdOut.Trim()
    $null = Invoke-Memlog -Arguments @('sleep', '--shallow') -DataDir $SegData

    $segDir = Join-Path $SegData 'l1/segments'
    $manifestPath = Join-Path $segDir 'manifest.json'
    Assert-True (Test-Path -LiteralPath $manifestPath) 'shallow sleep writes l1/segments/manifest.json'
    Assert-True (Test-Path -LiteralPath (Join-Path $SegData 'l1/events_meta.tsv')) 'shallow sleep writes l1/events_meta.tsv'
    Assert-True (Test-Path -LiteralPath (Join-Path $SegData 'l1/sessions.txt')) 'shallow sleep writes l1/sessions.txt'
    Assert-True (Test-Path -LiteralPath (Join-Path $SegData 'l1/stale_ids.txt')) 'shallow sleep writes l1/stale_ids.txt'
    $segManifest1 = ConvertFrom-MemlogJson ([System.IO.File]::ReadAllText($manifestPath, [System.Text.Encoding]::UTF8)) 'segment manifest v1'
    $segNames1 = @($segManifest1.segs -split ',')
    Assert-True ($segNames1.Count -eq 1 -and $segManifest1.indexed_l2_count -eq 2) 'initial segment manifest covers 2 events in 1 segment'
    $segFile1 = Join-Path $segDir $segNames1[0]
    $segFile1Hash = Get-Sha256OfFile $segFile1

    $segC = (Invoke-Memlog -Arguments @('record', '--content', 'segShardGamma 事件驱动 同步 增量追加', '--project-root', $RepoA, '--session', 'seg_s2', '--role', 'decision') -DataDir $SegData).StdOut.Trim()
    $tailSearch = Invoke-Memlog -Arguments @('search', '增量追加', '--json') -DataDir $SegData
    Assert-Contains $tailSearch.StdOut $segC 'search finds unslept UTF-8 tail'
    $tailExplain = Invoke-Memlog -Arguments @('explain', '增量追加', '--event', $segC, '--json') -DataDir $SegData
    Assert-True ((ConvertFrom-MemlogJson $tailExplain.StdOut 'tail explain').target.found) 'explain finds unslept UTF-8 tail'
    $indexBeforeInc = Get-Sha256OfFile (Join-Path $SegData 'l1/index.dat')
    $indexBeforeIncText = [System.IO.File]::ReadAllText((Join-Path $SegData 'l1/index.dat'), [System.Text.Encoding]::UTF8)
    $null = Invoke-Memlog -Arguments @('sleep', '--shallow') -DataDir $SegData
    $segManifest2 = ConvertFrom-MemlogJson ([System.IO.File]::ReadAllText($manifestPath, [System.Text.Encoding]::UTF8)) 'segment manifest v2'
    $segNames2 = @($segManifest2.segs -split ',')
    Assert-True ($segNames2.Count -eq 2 -and $segManifest2.indexed_l2_count -eq 3) 'incremental shallow sleep appends one new segment without rewriting existing segments'
    Assert-True ((Get-Sha256OfFile $segFile1) -eq $segFile1Hash) 'previous segment file bytes remain unchanged on incremental append'
    $indexAfterIncText = [System.IO.File]::ReadAllText((Join-Path $SegData 'l1/index.dat'), [System.Text.Encoding]::UTF8)
    Assert-True ($indexAfterIncText.StartsWith($indexBeforeIncText, [System.StringComparison]::Ordinal)) 'incremental shallow sleep appends to l1/index.dat without rewriting old rows'
    $sessionsText = [System.IO.File]::ReadAllText((Join-Path $SegData 'l1/sessions.txt'), [System.Text.Encoding]::UTF8)
    Assert-True ($sessionsText.Contains('seg_s1') -and $sessionsText.Contains('seg_s2')) 'sessions cache incrementally records new sessions'

    $segNow = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
    $r = Invoke-Memlog -Arguments @('search', 'segShardAlpha segShardGamma', '--project-root', $RepoA, '--limit', '10', '--now', ([string]$segNow), '--json') -DataDir $SegData
    $segSearchHits = @(ConvertFrom-MemlogJson $r.StdOut 'segment search')
    $r = Invoke-Memlog -Arguments @('explain', 'segShardAlpha segShardGamma', '--project-root', $RepoA, '--limit', '10', '--now', ([string]$segNow), '--json') -DataDir $SegData
    $segExplain = ConvertFrom-MemlogJson $r.StdOut 'segment explain'
    Assert-True ($segSearchHits.Count -ge 2 -and @($segExplain.docs).Count -ge 2) 'segment-backed search and explain find incremental events'
    foreach ($sd in $segExplain.docs) {
        $sh = $segSearchHits | Where-Object { $_.event_id -eq $sd.event_id } | Select-Object -First 1
        Assert-True ($null -ne $sh -and [Math]::Abs([double]$sh.score - [double]$sd.final_score) -lt 1e-12) "segment-backed search and explain share identical final_score for $($sd.event_id)"
    }

    # Read-only guarantee for search & explain on segment-backed DB (hash every l1 file)
    $l1AllFiles = @(Get-ChildItem -LiteralPath (Join-Path $SegData 'l1') -Recurse -File | ForEach-Object { $_.FullName })
    $l1Hashes = @{}
    foreach ($f in $l1AllFiles) { $l1Hashes[$f] = Get-Sha256OfFile $f }
    $null = Invoke-Memlog -Arguments @('search', 'segShardAlpha', '--project-root', $RepoA, '--now', ([string]$segNow), '--json') -DataDir $SegData
    $null = Invoke-Memlog -Arguments @('explain', 'segShardAlpha', '--project-root', $RepoA, '--now', ([string]$segNow), '--json') -DataDir $SegData
    foreach ($f in $l1AllFiles) {
        Assert-True ((Get-Sha256OfFile $f) -eq $l1Hashes[$f]) "segment-backed search/explain leaves L1 file untouched: $(Split-Path -Leaf $f)"
    }

    $badData = Join-Path $script:TempRoot 'broken_segment'
    Copy-Item -LiteralPath $SegData -Destination $badData -Recurse
    Write-Utf8NoBom (Join-Path $badData "l1/segments/$($segNames2[1])") 'broken'
    $fallback = Invoke-Memlog -Arguments @('explain', 'segShardAlpha segShardGamma', '--project-root', $RepoA, '--limit', '10', '--now', ([string]$segNow), '--json') -DataDir $badData
    $recovered = ConvertFrom-MemlogJson $fallback.StdOut 'corrupt segment fallback'
    Assert-True (@($recovered.docs).Count -eq $segSearchHits.Count) 'failed second segment discards partial index before full rebuild'
    Assert-True (@($recovered.docs | Where-Object event_id -eq $segA).Count -eq 1) 'fallback returns first segment event exactly once'

    # Deep sleep compaction rewrites segments into one consolidated file and removes old segment files
    $null = Invoke-Memlog -Arguments @('sleep', '--deep') -DataDir $SegData
    $segManifest3 = ConvertFrom-MemlogJson ([System.IO.File]::ReadAllText($manifestPath, [System.Text.Encoding]::UTF8)) 'segment manifest compacted'
    $segNames3 = @($segManifest3.segs -split ',')
    Assert-True ($segNames3.Count -eq 1 -and $segManifest3.indexed_l2_count -eq 3) 'deep sleep compacts small segment set into one consolidated segment'
    $segFilesAfter = @(Get-ChildItem -LiteralPath $segDir -Filter 'seg_*.jsonl' | ForEach-Object { $_.Name })
    Assert-True ($segFilesAfter.Count -eq 1 -and $segFilesAfter[0] -eq $segNames3[0]) 'deep sleep removes obsolete segment files after manifest commit'
    $r = Invoke-Memlog -Arguments @('search', 'segShardAlpha segShardBeta segShardGamma', '--project-root', $RepoA, '--limit', '10', '--now', ([string]$segNow), '--json') -DataDir $SegData
    $compactedHits = @(ConvertFrom-MemlogJson $r.StdOut 'compacted search')
    foreach ($expectId in @($segA, $segB, $segC)) {
        Assert-True (@($compactedHits | Where-Object { $_.event_id -eq $expectId }).Count -ge 1) "compacted segment search still finds $expectId"
    }

    # Compare query-scoped loading to a clean L2 rebuild, including excluded DF and late retractions.
    $projData = Join-Path $script:TempRoot 'projected'
    $null = Invoke-Memlog -Arguments @('init') -DataDir $projData
    $probeIds = @()
    foreach ($item in @(
        @('needle needle visible', $RepoA, 'src/engine.rs'),
        @('needle needle otherproject', $RepoB, 'src/engine.rs'),
        @('needle needle otherfile', $RepoA, 'other.txt'),
        @('unrelated text', $RepoA, 'src/engine.rs'),
        @('another unrelated', $RepoA, 'src/engine.rs')
    )) {
        $probeIds += (Invoke-Memlog -Arguments @('record','--content',$item[0],'--project-root',$item[1],'--touched-files',$item[2]) -DataDir $projData).StdOut.Trim()
    }
    $null = Invoke-Memlog -Arguments @('sleep','--shallow') -DataDir $projData
    $null = Invoke-Memlog -Arguments @('retract','--event',$probeIds[4],'--reason','obsolete','--project-root',$RepoA) -DataDir $projData
    $rebuild = Join-Path $script:TempRoot 'rebuild'
    $null = New-Item -ItemType Directory $rebuild
    Copy-Item (Join-Path $projData 'l2') -Destination $rebuild -Recurse
    Copy-Item (Join-Path $projData 'l1') -Destination $rebuild -Recurse
    Remove-Item -LiteralPath (Join-Path $rebuild 'l1/segments') -Recurse -Force
    foreach ($id in $probeIds) {
        $opts = @('explain','needle absent','--project-root',$RepoA,'--file-filter','engine.rs','--event',$id,'--now','1800000000','--json')
        $pr = (Invoke-Memlog -Arguments $opts -DataDir $projData).StdOut
        $full = (Invoke-Memlog -Arguments $opts -DataDir $rebuild).StdOut
        Assert-True ($pr -ceq $full) "projected explain matches full rebuild for $id"
    }
    $stats = ConvertFrom-MemlogJson $pr 'projection counts'
    Assert-True ($stats.total_docs -eq 5 -and $stats.candidate_docs -eq 2 -and $stats.matched_docs -eq 1) 'query projection preserves corpus, filtered and matched counts'

    # Removing L1 segments falls back to legacy L2 rebuild with identical search/explain scores
    Remove-Item -LiteralPath $segDir -Recurse -Force
    $r = Invoke-Memlog -Arguments @('search', 'segShardAlpha segShardGamma', '--project-root', $RepoA, '--limit', '10', '--now', ([string]$segNow), '--json') -DataDir $SegData
    $fallbackHits = @(ConvertFrom-MemlogJson $r.StdOut 'fallback search')
    $r = Invoke-Memlog -Arguments @('explain', 'segShardAlpha segShardGamma', '--project-root', $RepoA, '--limit', '10', '--now', ([string]$segNow), '--json') -DataDir $SegData
    $fallbackExplain = ConvertFrom-MemlogJson $r.StdOut 'fallback explain'
    Assert-True ($fallbackHits.Count -eq $segSearchHits.Count) 'deleting L1 segments falls back to L2 rebuild with same hit count'
    foreach ($sd in $fallbackExplain.docs) {
        $sh = $fallbackHits | Where-Object { $_.event_id -eq $sd.event_id } | Select-Object -First 1
        Assert-True ($null -ne $sh -and [Math]::Abs([double]$sh.score - [double]$sd.final_score) -lt 1e-12) 'fallback search and explain share identical scores'
    }

    # 19. sleep --deep --apply: reviewable L0 cleanup diff (never silently edits L0)
    $script:StepCount++
    $L0ApplyData = Join-Path $script:TempRoot 'l0_apply_data'
    $null = Invoke-Memlog -Arguments @('init') -DataDir $L0ApplyData
    $globalL0Apply = Join-Path $L0ApplyData 'l0/global.md'
    $dirtyL0 = @(
        '# Global Memory',
        '',
        '- Use consistent naming across modules.',
        '- Use consistent naming across modules.',
        '- docs/legacy_missing_plan.md',
        '- Keep local-first append-only L2.',
        '- Use consistent naming across modules.',
        'See docs/missing_design.md for the old design.'
    ) -join "`n"
    Write-Utf8NoBom $globalL0Apply ($dirtyL0 + "`n")
    $l0HashBeforeApply = Get-Sha256OfFile $globalL0Apply
    $l2HashBeforeApply = Get-Sha256OfFile (Join-Path $L0ApplyData 'l2/events.jsonl')

    $r = Invoke-Memlog -Arguments @('sleep', '--deep', '--apply', '--json') -DataDir $L0ApplyData
    $applyJson = ConvertFrom-MemlogJson $r.StdOut 'sleep --deep --apply --json'
    Assert-True ($applyJson.l0_apply -eq $true) 'sleep --deep --apply reports l0_apply=true'
    Assert-True ($applyJson.l0_apply_duplicates_removed -eq 2) 'l0 apply detects 2 duplicate rule lines'
    Assert-True ($applyJson.l0_apply_broken_removed -eq 1) 'l0 apply detects 1 broken-reference-only rule line'
    Assert-True ($applyJson.l0_apply_manual_review -eq 1) 'l0 apply flags prose broken reference for manual review'
    Assert-True ($applyJson.l0_apply_suggestions -eq 4 -and $applyJson.l0_apply_files -eq 1) 'l0 apply reports suggestion and file counts'
    $applyDiff = [string]$applyJson.l0_apply_diff
    Assert-Contains $applyDiff '--- a/l0/global.md' 'l0 apply diff has a/ header'
    Assert-Contains $applyDiff '+++ b/l0/global.md' 'l0 apply diff has b/ header'
    Assert-Contains $applyDiff '@@ -1,8 +1,5 @@' 'l0 apply diff has unified hunk header'
    Assert-Contains $applyDiff '-- Use consistent naming across modules.' 'l0 apply diff removes duplicate rule line'
    Assert-Contains $applyDiff '-- docs/legacy_missing_plan.md' 'l0 apply diff removes broken-reference-only bullet'
    Assert-Contains $applyDiff ' See docs/missing_design.md for the old design.' 'l0 apply keeps prose broken-reference line as context'
    Assert-Contains ([string]$applyJson.l0_apply_notes) 'missing_design.md' 'l0 apply notes list manual review reference'
    Assert-True ((Get-Sha256OfFile $globalL0Apply) -eq $l0HashBeforeApply) 'sleep --deep --apply never modifies L0 files'
    Assert-True ((Get-Sha256OfFile (Join-Path $L0ApplyData 'l2/events.jsonl')) -eq $l2HashBeforeApply) 'sleep --deep --apply never modifies L2'

    $r = Invoke-Memlog -Arguments @('sleep', '--deep', '--apply') -DataDir $L0ApplyData
    Assert-Contains $r.StdOut '[l0-apply]' 'sleep --deep --apply text mode prints summary'
    Assert-Contains $r.StdOut '--- a/l0/global.md' 'sleep --deep --apply text mode prints reviewable diff'
    Assert-Contains $r.StdOut '[l0-review]' 'sleep --deep --apply text mode prints manual review notes'

    $r = Invoke-Memlog -Arguments @('sleep', '--deep', '--json') -DataDir $L0ApplyData
    $noApplyJson = ConvertFrom-MemlogJson $r.StdOut 'sleep --deep without --apply'
    Assert-True ($noApplyJson.l0_apply -eq $false -and $noApplyJson.l0_apply_diff -eq '') 'sleep --deep without --apply emits no cleanup diff'

    $r = Invoke-Memlog -Arguments @('sleep', '--shallow', '--apply', '--json') -DataDir $L0ApplyData
    $shallowApplyJson = ConvertFrom-MemlogJson $r.StdOut 'sleep --shallow --apply'
    Assert-True ($shallowApplyJson.l0_apply -eq $false) 'sleep --shallow --apply does not run deep L0 maintenance'

    $cleanL0 = @(
        '# Global Memory',
        '',
        '- Use consistent naming across modules.',
        '- Keep local-first append-only L2.',
        'See docs/missing_design.md for the old design.'
    ) -join "`n"
    Write-Utf8NoBom $globalL0Apply ($cleanL0 + "`n")
    $r = Invoke-Memlog -Arguments @('sleep', '--deep', '--apply', '--json') -DataDir $L0ApplyData
    $cleanApplyJson = ConvertFrom-MemlogJson $r.StdOut 'clean l0 apply'
    Assert-True ($cleanApplyJson.l0_apply -eq $true -and $cleanApplyJson.l0_apply_diff -eq '' -and $cleanApplyJson.l0_apply_duplicates_removed -eq 0 -and $cleanApplyJson.l0_apply_broken_removed -eq 0) 'clean L0 profile produces empty cleanup diff'

    # 20. memlog watch: incremental multi-agent ingestion daemon + thresholded sleep --auto
    $script:StepCount++
    $WatchRoot = Join-Path $script:TempRoot 'watch_root'
    $WatchSrc = Join-Path $WatchRoot 'sessions'
    $WatchData = Join-Path $WatchRoot 'data'
    $null = New-Item -ItemType Directory -Path (Join-Path $WatchSrc 'sub') -Force
    $null = Invoke-Memlog -Arguments @('init') -DataDir $WatchData

    $wClaude = Join-Path $WatchSrc 'sub/claude_watch.jsonl'
    $wPi = Join-Path $WatchSrc 'pi_watch.jsonl'
    $wCodex = Join-Path $WatchSrc 'codex_watch.jsonl'
    $wClaudeLine1 = @{ type = 'user'; sessionId = 'watch_claude_1'; cwd = $RepoA; uuid = 'wcl_u1'; timestamp = '2026-12-20T10:00:00.000Z'; message = @{ role = 'user'; content = 'watchClaudeSignalAlpha session event' } } | ConvertTo-Json -Compress -Depth 10
    $wPiLine1 = @{ type = 'message'; id = 'wpi_1'; timestamp = 1766000100; message = @{ role = 'user'; content = @(@{ type = 'text'; text = 'watchPiSignalAlpha tool session event' }) } } | ConvertTo-Json -Compress -Depth 10
    $wCodexLine1 = @{ timestamp = '2026-12-21T09:00:00.000Z'; type = 'response_item'; payload = @{ type = 'message'; id = 'wcx_1'; role = 'user'; content = @(@{ type = 'input_text'; text = 'watchCodexSignalAlpha persistence event' }) } } | ConvertTo-Json -Compress -Depth 10
    Write-Utf8NoBom $wClaude ($wClaudeLine1 + "`n")
    Write-Utf8NoBom $wPi ($wPiLine1 + "`n")
    Write-Utf8NoBom $wCodex ($wCodexLine1 + "`n")
    $watchL0HashBefore = Get-Sha256OfFile (Join-Path $WatchData 'l0/global.md')

    $r = Invoke-Memlog -Arguments @('watch', '--source', $WatchSrc, '--format', 'auto', '--cycles', '2', '--interval-seconds', '0', '--json') -DataDir $WatchData
    $watchJson = ConvertFrom-MemlogJson $r.StdOut 'watch first two cycles'
    Assert-True ($watchJson.cycles_executed -eq 2 -and @($watchJson.cycles).Count -eq 2) 'watch --cycles 2 executes exactly two cycles'
    Assert-True ($watchJson.sources_count -eq 1 -and $watchJson.files_scanned -ge 3) 'watch scans recursive session directory files'
    Assert-True ($watchJson.events_ingested -ge 3 -and $watchJson.files_updated -ge 3) 'watch ingests pi/claude/codex events on first cycle'
    Assert-True ($watchJson.cycles[0].events_ingested -ge 3 -and $watchJson.cycles[0].sleep_triggered -eq $true -and $watchJson.cycles[0].sleep_executed -eq $true -and ($watchJson.cycles[0].sleep_mode -eq 'deep' -or $watchJson.cycles[0].sleep_mode -eq 'shallow')) 'watch triggers gated sleep --auto after ingesting new events'
    Assert-True ($watchJson.cycles[1].events_ingested -eq 0 -and $watchJson.cycles[1].files_scanned -ge 3) 'watch second cycle skips unchanged sources without re-ingesting'
    Assert-True ($watchJson.sleep_runs -eq 1 -and $watchJson.sleep_executed_runs -eq 1 -and ($watchJson.last_sleep_mode -eq 'shallow' -or $watchJson.last_sleep_mode -eq 'deep')) 'watch summary reports one executed auto sleep run'
    Assert-True ((Get-Sha256OfFile (Join-Path $WatchData 'l0/global.md')) -eq $watchL0HashBefore) 'watch auto sleep leaves L0 untouched'
    foreach ($wsig in @('watchClaudeSignalAlpha', 'watchPiSignalAlpha', 'watchCodexSignalAlpha')) {
        $wr = Invoke-Memlog -Arguments @('search', $wsig, '--json') -DataDir $WatchData
        Assert-True (@(ConvertFrom-MemlogJson $wr.StdOut "watch search $wsig").Count -ge 1) "watch ingested and indexed $wsig"
    }

    $watchL2Before = Get-L2Snapshot $WatchData
    $wClaudeLine2 = @{ type = 'user'; sessionId = 'watch_claude_1'; cwd = $RepoA; uuid = 'wcl_u2'; timestamp = '2026-12-20T10:00:05.000Z'; message = @{ role = 'user'; content = 'watchClaudeSignalBeta appended line' } } | ConvertTo-Json -Compress -Depth 10
    Add-Utf8NoBom $wClaude ($wClaudeLine2 + "`n")
    $r = Invoke-Memlog -Arguments @('watch', '--source', $WatchSrc, '--format', 'auto', '--cycles', '1', '--interval-seconds', '0', '--json') -DataDir $WatchData
    $watchInc = ConvertFrom-MemlogJson $r.StdOut 'watch incremental append'
    Assert-True ($watchInc.events_ingested -eq 1 -and $watchInc.files_updated -eq 1) 'watch incrementally ingests only appended bytes after change'
    Assert-True ($watchInc.sleep_runs -eq 1 -and $watchInc.sleep_executed_runs -eq 1) 'watch triggers shallow auto sleep for new appended event'
    Assert-L2AppendOnly $watchL2Before (Get-L2Snapshot $WatchData) 'watch append ingest'
    $wr = Invoke-Memlog -Arguments @('search', 'watchClaudeSignalBeta', '--json') -DataDir $WatchData
    Assert-True (@(ConvertFrom-MemlogJson $wr.StdOut 'watch search beta').Count -ge 1) 'watch searchable appended event'

    $r = Invoke-Memlog -Arguments @('watch', '--source', $WatchSrc, '--format', 'auto', '--cycles', '1', '--interval-seconds', '0', '--json') -DataDir $WatchData
    $watchNoop = ConvertFrom-MemlogJson $r.StdOut 'watch no-op cycle'
    Assert-True ($watchNoop.events_ingested -eq 0 -and $watchNoop.sleep_runs -eq 0) 'watch with no file changes does not trigger sleep'

    # Threshold: one new event below --min-events 2 does not trigger sleep; two events do
    $wPiLine2 = @{ type = 'message'; id = 'wpi_2'; timestamp = 1766000200; message = @{ role = 'user'; content = @(@{ type = 'text'; text = 'watchPiSignalBeta threshold one' }) } } | ConvertTo-Json -Compress -Depth 10
    Add-Utf8NoBom $wPi ($wPiLine2 + "`n")
    $r = Invoke-Memlog -Arguments @('watch', '--source', $WatchSrc, '--format', 'auto', '--cycles', '1', '--interval-seconds', '0', '--min-events', '2', '--json') -DataDir $WatchData
    $watchThresh1 = ConvertFrom-MemlogJson $r.StdOut 'watch below min-events'
    Assert-True ($watchThresh1.events_ingested -eq 1 -and $watchThresh1.sleep_runs -eq 0) 'watch below --min-events threshold ingests but does not trigger sleep'
    $wCodexLine2 = @{ timestamp = '2026-12-21T09:00:05.000Z'; type = 'response_item'; payload = @{ type = 'message'; id = 'wcx_2'; role = 'user'; content = @(@{ type = 'input_text'; text = 'watchCodexSignalBeta threshold two' }) } } | ConvertTo-Json -Compress -Depth 10
    Add-Utf8NoBom $wCodex ($wCodexLine2 + "`n")
    $r = Invoke-Memlog -Arguments @('watch', '--source', $WatchSrc, '--format', 'auto', '--cycles', '1', '--interval-seconds', '0', '--min-events', '1', '--json') -DataDir $WatchData
    $watchThresh2 = ConvertFrom-MemlogJson $r.StdOut 'watch meets min-events'
    Assert-True ($watchThresh2.events_ingested -eq 1 -and $watchThresh2.sleep_runs -eq 1 -and $watchThresh2.sleep_executed_runs -eq 1) 'watch triggers sleep once threshold met'

    $r = Invoke-Memlog -Arguments @('watch', '--source', $WatchSrc, '--format', 'auto', '--cycles', '1', '--interval-seconds', '0') -DataDir $WatchData
    Assert-Contains $r.StdOut 'watch cycle 1:' 'watch text mode prints per-cycle line'
    Assert-Contains $r.StdOut 'watch: cycles=1' 'watch text mode prints summary line'
    $badWatch = Invoke-Memlog -Arguments @('watch', '--source', $WatchSrc, '--format', 'badfmt', '--cycles', '1') -DataDir $WatchData -AllowFailure
    Assert-True ($badWatch.ExitCode -ne 0) 'watch rejects invalid --format with non-zero exit'

    # Live loop: append while watch is running with 1s interval; daemon picks it up in a later cycle
    $liveOut = Join-Path $WatchRoot 'watch_live.json'
    $liveErr = Join-Path $WatchRoot 'watch_live.err'
    $psiW = [System.Diagnostics.ProcessStartInfo]::new()
    $psiW.FileName = $MemlogExe
    foreach ($wa in @('watch', '--source', $WatchSrc, '--format', 'auto', '--cycles', '3', '--interval-seconds', '1', '--json', '--data-dir', $WatchData)) { $null = $psiW.ArgumentList.Add($wa) }
    $psiW.UseShellExecute = $false
    $psiW.RedirectStandardOutput = $true
    $psiW.RedirectStandardError = $true
    $psiW.StandardOutputEncoding = [System.Text.Encoding]::UTF8
    $liveProc = [System.Diagnostics.Process]::new()
    $liveProc.StartInfo = $psiW
    $null = $liveProc.Start()
    try {
        $liveOutTask = $liveProc.StandardOutput.ReadToEndAsync()
        $liveErrTask = $liveProc.StandardError.ReadToEndAsync()
        Start-Sleep -Milliseconds 700
        $wClaudeLine3 = @{ type = 'user'; sessionId = 'watch_claude_1'; cwd = $RepoA; uuid = 'wcl_u3'; timestamp = '2026-12-20T10:00:09.000Z'; message = @{ role = 'user'; content = 'watchClaudeSignalGamma live daemon append' } } | ConvertTo-Json -Compress -Depth 10
        Add-Utf8NoBom $wClaude ($wClaudeLine3 + "`n")
        $exitedLive = $liveProc.WaitForExit(15000)
        if (-not $exitedLive) { try { $liveProc.Kill($true) } catch {} }
        Assert-True $exitedLive 'watch live loop exits after --cycles completed'
        Assert-True ($liveProc.ExitCode -eq 0) "watch live loop exit code 0 (got $($liveProc.ExitCode))"
        $liveText = $liveOutTask.GetAwaiter().GetResult()
        $liveJson = ConvertFrom-MemlogJson $liveText 'watch live json'
        Assert-True ($liveJson.cycles_executed -eq 3 -and $liveJson.events_ingested -ge 1) 'watch live loop detects mid-run appended session log'
        Assert-True ($liveJson.sleep_runs -ge 1) 'watch live loop triggers sleep after mid-run ingest'
    } finally {
        if ($null -ne $liveProc) {
            if (-not $liveProc.HasExited) { try { $liveProc.Kill($true) } catch {} }
            $liveProc.Dispose()
        }
    }
    $wr = Invoke-Memlog -Arguments @('search', 'watchClaudeSignalGamma', '--json') -DataDir $WatchData
    Assert-True (@(ConvertFrom-MemlogJson $wr.StdOut 'watch search live gamma').Count -ge 1) 'live daemon appended event is searchable after watch exits'

    # 21. OKF Sync: deterministic incremental export + read-only team import + privacy isolation
    $script:StepCount++
    $SyncRoot = Join-Path $script:TempRoot 'okf_sync_root'
    $SyncMine = Join-Path $SyncRoot 'mine'
    $SyncMate = Join-Path $SyncRoot 'mate'
    $SyncTeamOkf = Join-Path $SyncRoot 'team_okf'
    $null = Invoke-Memlog -Arguments @('init') -DataDir $SyncMine
    $null = Invoke-Memlog -Arguments @('init') -DataDir $SyncMate
    $null = Invoke-Memlog -Arguments @('record', '--content', 'syncPersonalSecretAlpha 私人本地决策 不得外泄', '--project-root', $RepoA, '--session', 'sync_mine_s1', '--role', 'decision') -DataDir $SyncMine
    $null = Invoke-Memlog -Arguments @('record', '--content', 'syncTeamKnowledgeBeta 团队共享规范 统一接口', '--project-root', $RepoB, '--session', 'sync_mate_s1', '--role', 'decision') -DataDir $SyncMate
    $null = Invoke-Memlog -Arguments @('profile', 'update', '--project-root', '', '--content', "# Mate Global`n- syncTeamProfileRuleGamma 团队约定") -DataDir $SyncMate
    $mateExport = ConvertFrom-MemlogJson (Invoke-Memlog -Arguments @('export', '--format', 'okf', '--out', $SyncTeamOkf, '--json') -DataDir $SyncMate).StdOut 'mate team okf export'
    Assert-True ($mateExport.files_written -ge 3 -and $mateExport.files_unchanged -eq 0 -and $mateExport.files_total -eq $mateExport.files_written) 'first OKF export writes all files'

    Assert-True (@(Get-ChildItem -LiteralPath (Join-Path $SyncTeamOkf 'decisions') -File -Filter '*.md').Count -eq 1) 'OKF writes a real decisions subdirectory'
    Assert-True (@(Get-ChildItem -LiteralPath (Join-Path $SyncTeamOkf 'sessions') -File -Filter '*.md').Count -eq 1) 'OKF writes a real sessions subdirectory'
    $syncOut1 = Join-Path $SyncRoot 'mine_okf'
    $syncL2Hash = Get-Sha256OfFile (Join-Path $SyncMine 'l2/events.jsonl')
    $ex1 = ConvertFrom-MemlogJson (Invoke-Memlog -Arguments @('export', '--format', 'okf', '--out', $syncOut1, '--json') -DataDir $SyncMine).StdOut 'mine export first'
    $ex2 = ConvertFrom-MemlogJson (Invoke-Memlog -Arguments @('export', '--format', 'okf', '--out', $syncOut1, '--json') -DataDir $SyncMine).StdOut 'mine export second'
    Assert-True ($ex1.files_written -ge 2 -and $ex1.files_unchanged -eq 0) 'initial OKF export writes new files'
    Assert-True ($ex2.files_written -eq 0 -and $ex2.files_unchanged -eq $ex1.files_total -and $ex2.files_total -eq $ex1.files_total) 'repeated OKF export is incremental: zero files rewritten, all unchanged'
    Assert-True ((Get-Sha256OfFile (Join-Path $SyncMine 'l2/events.jsonl')) -eq $syncL2Hash) 'OKF export never modifies L2'
    $syncIndexPath = Join-Path $syncOut1 'INDEX.md'
    Assert-True (-not ([System.IO.File]::ReadAllText($syncIndexPath, [System.Text.Encoding]::UTF8)).Contains('generated_at:')) 'INDEX.md omits volatile generated_at timestamp for git-friendly diffs'

    # Read-only team import: source OKF hashes unchanged, local L2 append-only, personal L0 untouched
    $syncSrcHashes = @{}
    foreach ($sf in @(Get-ChildItem -LiteralPath $SyncTeamOkf -Recurse -File)) { $syncSrcHashes[$sf.FullName] = Get-Sha256OfFile $sf.FullName }
    $syncL0Before = Get-Sha256OfFile (Join-Path $SyncMine 'l0/global.md')
    $syncL2Before = Get-L2Snapshot $SyncMine
    $imp1 = ConvertFrom-MemlogJson (Invoke-Memlog -Arguments @('import', '--format', 'okf', '--from', $SyncTeamOkf, '--team', 'atlas-team', '--json') -DataDir $SyncMine).StdOut 'first team import'
    Assert-True ($imp1.imported -eq 2 -and $imp1.decisions_imported -eq 1 -and $imp1.profiles_imported -eq 1 -and $imp1.skipped -eq 0 -and $imp1.team -eq 'atlas-team') 'team import imports decision and profile docs'
    Assert-L2AppendOnly $syncL2Before (Get-L2Snapshot $SyncMine) 'team import append'
    Assert-True ((Get-Sha256OfFile (Join-Path $SyncMine 'l0/global.md')) -eq $syncL0Before) 'team import never overwrites personal L0 profile'
    $syncSrcOk = $true
    foreach ($sf in @(Get-ChildItem -LiteralPath $SyncTeamOkf -Recurse -File)) { if ((Get-Sha256OfFile $sf.FullName) -ne $syncSrcHashes[$sf.FullName]) { $syncSrcOk = $false } }
    Assert-True $syncSrcOk 'team import is read-only on source OKF directory'

    $syncL2After1 = Get-L2Snapshot $SyncMine
    $imp2 = ConvertFrom-MemlogJson (Invoke-Memlog -Arguments @('import', '--format', 'okf', '--from', $SyncTeamOkf, '--team', 'atlas-team', '--json') -DataDir $SyncMine).StdOut 'repeat team import'
    Assert-True ($imp2.imported -eq 0 -and $imp2.skipped -eq $imp2.scanned) 'repeated team import is idempotent (all skipped)'
    Assert-True ((Get-L2Snapshot $SyncMine).Length -eq $syncL2After1.Length) 'idempotent re-import does not append duplicate L2 events'
    $sTeam = @(ConvertFrom-MemlogJson (Invoke-Memlog -Arguments @('search', 'syncTeamKnowledgeBeta', '--json') -DataDir $SyncMine).StdOut 'search imported team decision')
    Assert-True ($sTeam.Count -ge 1 -and @($sTeam | Where-Object { $_.session_id -eq 'team:atlas-team' }).Count -ge 1) 'imported team knowledge is searchable in team namespace session'
    $sProf = @(ConvertFrom-MemlogJson (Invoke-Memlog -Arguments @('search', 'syncTeamProfileRuleGamma', '--json') -DataDir $SyncMine).StdOut 'search imported team profile')
    Assert-True ($sProf.Count -ge 1) 'imported team profile knowledge is searchable'

    # Dry-run import does not modify L2
    $SyncMate2 = Join-Path $SyncRoot 'mate2'
    $SyncTeamOkf2 = Join-Path $SyncRoot 'team_okf2'
    $null = Invoke-Memlog -Arguments @('init') -DataDir $SyncMate2
    $null = Invoke-Memlog -Arguments @('record', '--content', 'syncDryRunTokenDelta 预演导入不应落盘', '--project-root', $RepoB, '--session', 'sync_mate_s2', '--role', 'decision') -DataDir $SyncMate2
    $null = Invoke-Memlog -Arguments @('export', '--format', 'okf', '--out', $SyncTeamOkf2) -DataDir $SyncMate2
    $syncL2BeforeDry = Get-L2Snapshot $SyncMine
    $impDry = ConvertFrom-MemlogJson (Invoke-Memlog -Arguments @('import', '--format', 'okf', '--from', $SyncTeamOkf2, '--team', 'dry-team', '--dry-run', '--json') -DataDir $SyncMine).StdOut 'dry-run import'
    Assert-True ($impDry.dry_run -eq $true -and $impDry.imported -ge 1) 'dry-run import reports would-be imported count'
    Assert-True ((Get-L2Snapshot $SyncMine) -eq $syncL2BeforeDry) 'dry-run import does not modify L2'

    # Privacy isolation: team-scope export excludes personal events and personal L0 profiles; personal-scope excludes team events
    $syncTeamOut = Join-Path $SyncRoot 'team_export'
    $syncPersOut = Join-Path $SyncRoot 'personal_export'
    $scopeTeam = ConvertFrom-MemlogJson (Invoke-Memlog -Arguments @('export', '--format', 'okf', '--out', $syncTeamOut, '--scope', 'team', '--json') -DataDir $SyncMine).StdOut 'team scope export'
    $scopePers = ConvertFrom-MemlogJson (Invoke-Memlog -Arguments @('export', '--format', 'okf', '--out', $syncPersOut, '--scope', 'personal', '--json') -DataDir $SyncMine).StdOut 'personal scope export'
    $teamAllText = (@(Get-ChildItem -LiteralPath $syncTeamOut -Recurse -File | ForEach-Object { [System.IO.File]::ReadAllText($_.FullName, [System.Text.Encoding]::UTF8) }) -join "`n")
    $persAllText = (@(Get-ChildItem -LiteralPath $syncPersOut -Recurse -File | ForEach-Object { [System.IO.File]::ReadAllText($_.FullName, [System.Text.Encoding]::UTF8) }) -join "`n")
    Assert-True ($teamAllText.Contains('syncTeamKnowledgeBeta') -and $teamAllText.Contains('syncTeamProfileRuleGamma')) 'team-scope export includes imported team knowledge'
    Assert-True (-not $teamAllText.Contains('syncPersonalSecretAlpha')) 'team-scope export excludes personal L2 events'
    Assert-True (-not (Test-Path -LiteralPath (Join-Path $syncTeamOut 'profiles/global.md'))) 'team-scope export excludes personal L0 profiles'
    Assert-True ($persAllText.Contains('syncPersonalSecretAlpha') -and -not $persAllText.Contains('syncTeamKnowledgeBeta')) 'personal-scope export includes personal events and excludes team events'
    Assert-True ($scopeTeam.scope -eq 'team' -and $scopePers.scope -eq 'personal') 'export JSON reports requested scope'

    $badImportFmt = Invoke-Memlog -Arguments @('import', '--format', 'badfmt', '--from', $SyncTeamOkf) -DataDir $SyncMine -AllowFailure
    Assert-True ($badImportFmt.ExitCode -ne 0) 'import rejects non-okf format'
    $missingImportFrom = Invoke-Memlog -Arguments @('import', '--format', 'okf') -DataDir $SyncMine -AllowFailure
    Assert-True ($missingImportFrom.ExitCode -ne 0) 'import requires --from directory'
    $badScope = Invoke-Memlog -Arguments @('export', '--format', 'okf', '--out', (Join-Path $SyncRoot 'bad_scope'), '--scope', 'bogus') -DataDir $SyncMine -AllowFailure
    Assert-True ($badScope.ExitCode -ne 0) 'export rejects invalid --scope'
    $r = Invoke-Memlog -Arguments @('import', '--format', 'okf', '--from', $SyncTeamOkf, '--team', 'atlas-team') -DataDir $SyncMine
    Assert-Contains $r.StdOut 'imported 0 team item(s)' 'import text mode reports skipped idempotent import'

    # 22. Independent processes, multi-kilobyte UTF-8 records and exact byte offsets.
    $script:StepCount++
    $writersDir = Join-Path $script:TempRoot 'parallel-writers'
    $null = Invoke-Memlog -Arguments @('init') -DataDir $writersDir
    $null = Invoke-Memlog -Arguments @('record','--content','prefix 原始行') -DataDir $writersDir
    $prefix = Get-L2Snapshot $writersDir
    $writers = foreach ($n in 1..12) {
        $psi = [Diagnostics.ProcessStartInfo]::new($MemlogExe)
        $psi.UseShellExecute = $false
        $psi.RedirectStandardOutput = $true
        $payload = "writer$n " + ('并发追加' * 512)
        foreach ($arg in @('record','--data-dir',$writersDir,'--content',$payload,'--project-root',$RepoA)) {
            $psi.ArgumentList.Add($arg)
        }
        [pscustomobject]@{ Proc = [Diagnostics.Process]::Start($psi); Payload = $payload }
    }
    $byId = @{}
    foreach ($writer in $writers) {
        $proc = $writer.Proc
        try {
            if (!$proc.WaitForExit(60000) -or $proc.ExitCode -ne 0) { throw 'concurrent record failed' }
            $byId.Add($proc.StandardOutput.ReadToEnd().Trim(), $writer.Payload)
        } finally { $proc.Dispose() }
    }
    $after = Get-L2Snapshot $writersDir
    Assert-L2AppendOnly $prefix $after 'concurrent record'
    $offset = [Text.Encoding]::UTF8.GetByteCount($prefix)
    foreach ($line in ($after.Substring($prefix.Length) -split "\n")) {
        if (!$line) { continue }
        $row = ConvertFrom-MemlogJson $line 'concurrent record'
        Assert-True ($row.id.EndsWith("_$offset") -and $row.content -ceq $byId[$row.id]) 'returned ID points to the exact UTF-8 record at its append offset'
        $byId.Remove($row.id)
        $offset += [Text.Encoding]::UTF8.GetByteCount($line) + 1
    }
    Assert-True ($byId.Count -eq 0) 'all twelve concurrent records persisted exactly once'

    # Concurrent ingest of the same source must serialize: no duplicated events.
    $raceDir = Join-Path $script:TempRoot 'ingest-race'
    $null = Invoke-Memlog -Arguments @('init') -DataDir $raceDir
    $raceSrc = Join-Path $script:TempRoot 'ingest-race-src.jsonl'
    $raceLines = foreach ($n in 1..30) {
        @{ id = "evt_race_$n"; session_id = 'sess_race'; project_root = $RepoA; timestamp = 1700000000 + $n; role = 'user'; content = "race probe event $n alpha"; tool_name = ''; touched_files = ''; weight = 1.0 } | ConvertTo-Json -Compress
    }
    Write-Utf8NoBom $raceSrc (($raceLines -join "`n") + "`n")
    $raceProcs = foreach ($n in 1..3) {
        $psi = [Diagnostics.ProcessStartInfo]::new($MemlogExe)
        $psi.UseShellExecute = $false
        $psi.RedirectStandardOutput = $true
        foreach ($arg in @('ingest', '--data-dir', $raceDir, '--source', $raceSrc, '--format', 'jsonl')) {
            $psi.ArgumentList.Add($arg)
        }
        [Diagnostics.Process]::Start($psi)
    }
    $raceTotal = 0
    foreach ($proc in $raceProcs) {
        try {
            if (!$proc.WaitForExit(60000) -or $proc.ExitCode -ne 0) { throw 'concurrent ingest failed' }
            $raceOut = $proc.StandardOutput.ReadToEnd().Trim()
            if ($raceOut -match 'ingested (\d+)') { $raceTotal += [int]$Matches[1] }
        } finally { $proc.Dispose() }
    }
    Assert-True ($raceTotal -eq 30) "concurrent ingests of one source total exactly 30 events (got $raceTotal)"
    $raceL2 = @((Get-L2Snapshot $raceDir) -split "`n" | Where-Object { $_ })
    Assert-True ($raceL2.Count -eq 30) 'L2 holds no duplicated events after concurrent ingests'

    # 23. CJK coverage beyond Han (kana/Hangul tokenize and retrieve) and strict numeric CLI validation.
    $script:StepCount++
    $cjkDir = Join-Path $script:TempRoot 'cjk-coverage'
    $null = Invoke-Memlog -Arguments @('init') -DataDir $cjkDir
    $jaEvt = (Invoke-Memlog -Arguments @('record', '--content', 'quasarJaToken 日本語のベクトル検索設計', '--project-root', $RepoA, '--session', 'sess_cjk_1') -DataDir $cjkDir).StdOut.Trim()
    $koEvt = (Invoke-Memlog -Arguments @('record', '--content', 'quasarKoToken 한국어 텍스트 검색 설계', '--project-root', $RepoB, '--session', 'sess_cjk_2') -DataDir $cjkDir).StdOut.Trim()
    $cnEvt = (Invoke-Memlog -Arguments @('record', '--content', 'quasarCnToken 中文向量检索设计', '--project-root', $RepoA, '--session', 'sess_cjk_3') -DataDir $cjkDir).StdOut.Trim()
    Assert-True ($jaEvt.StartsWith('evt_') -and $koEvt.StartsWith('evt_') -and $cnEvt.StartsWith('evt_')) 'cjk records persist'
    $rJa = @(ConvertFrom-MemlogJson (Invoke-Memlog -Arguments @('search', 'quasarJaToken 日本語', '--json') -DataDir $cjkDir).StdOut 'cjk ja search')
    Assert-True ($rJa.Count -ge 1 -and $rJa[0].event_id -eq $jaEvt) 'japanese query retrieves the japanese event first'
    $rJaAll = @(ConvertFrom-MemlogJson (Invoke-Memlog -Arguments @('search', '日本語のベクトル', '--json') -DataDir $cjkDir).StdOut 'cjk ja kana-only search')
    Assert-True (@($rJaAll | Where-Object { $_.event_id -eq $koEvt }).Count -eq 0) 'kana query does not leak hangul events'
    $rKo = @(ConvertFrom-MemlogJson (Invoke-Memlog -Arguments @('search', 'quasarKoToken 한국어', '--json') -DataDir $cjkDir).StdOut 'cjk ko search')
    Assert-True ($rKo.Count -ge 1 -and $rKo[0].event_id -eq $koEvt) 'hangul query retrieves the hangul event first'
    $rCn = @(ConvertFrom-MemlogJson (Invoke-Memlog -Arguments @('search', 'quasarCnToken 中文', '--json') -DataDir $cjkDir).StdOut 'cjk cn regression')
    Assert-True ($rCn.Count -ge 1 -and $rCn[0].event_id -eq $cnEvt) 'han query still retrieves after range extension'
    $badLimit = Invoke-Memlog -Arguments @('search', 'x', '--limit', 'abc') -DataDir $cjkDir -AllowFailure
    Assert-True ($badLimit.ExitCode -eq 2) 'search rejects non-integer --limit'
    $badWeight = Invoke-Memlog -Arguments @('record', '--content', 'x', '--weight', 'nan') -DataDir $cjkDir -AllowFailure
    Assert-True ($badWeight.ExitCode -eq 2) 'record rejects non-numeric --weight'
    $badCycles = Invoke-Memlog -Arguments @('watch', '--once', '--cycles', 'xyz') -DataDir $cjkDir -AllowFailure
    Assert-True ($badCycles.ExitCode -eq 2) 'watch rejects non-integer --cycles'
    $badDims = Invoke-Memlog -Arguments @('search', 'x', '--embed-dims', '-1') -DataDir $cjkDir -AllowFailure
    Assert-True ($badDims.ExitCode -eq 2) 'search rejects negative --embed-dims'
    $badRole = Invoke-Memlog -Arguments @('record', '--content', 'role probe', '--role', 'bogusrole') -DataDir $cjkDir -AllowFailure
    Assert-True ($badRole.ExitCode -eq 2) 'record rejects invalid --role the L2 reader would reject'
    $roleL2 = Get-L2Snapshot $cjkDir
    Assert-True (-not $roleL2.Contains('bogusrole')) 'rejected --role never reaches L2'
    # Streaming read-context edge cases: head anchor, empty session, corrupt line tolerance.
    $rHead = Invoke-Memlog -Arguments @('read', '--event', $jaEvt, '--session', 'sess_cjk_1', '--before', '5', '--after', '5') -DataDir $cjkDir
    Assert-Contains $rHead.StdOut 'quasarJaToken' 'read at log head returns the anchor'
    $rNoSession = Invoke-Memlog -Arguments @('read', '--event', $koEvt, '--before', '1', '--after', '1') -DataDir $cjkDir
    Assert-Contains $rNoSession.StdOut 'quasarKoToken' 'read without session filter finds the anchor'
    $rWrongSession = Invoke-Memlog -Arguments @('read', '--event', $koEvt, '--session', 'sess_cjk_1') -DataDir $cjkDir -AllowFailure
    Assert-True ($rWrongSession.ExitCode -eq 0 -and $rWrongSession.StdOut.Contains('(event not found)')) 'read with non-matching session reports not found'
    Add-Utf8NoBom (Join-Path $cjkDir 'l2/events.jsonl') "{corrupt line no newline at all"
    $rAfterCorrupt = Invoke-Memlog -Arguments @('read', '--event', $cnEvt, '--session', 'sess_cjk_3', '--before', '1', '--after', '1') -DataDir $cjkDir
    Assert-Contains $rAfterCorrupt.StdOut 'quasarCnToken' 'read tolerates a trailing corrupt line'
    # Index content cap: huge tool output stays searchable within the cap, tokens beyond it are dropped.
    $capDir = Join-Path $script:TempRoot 'content-cap'
    $null = Invoke-Memlog -Arguments @('init') -DataDir $capDir
    $capBody = ('capword alpha beta gamma
' * 30000) + 'tailmarkerzulu unique sentinel
'
    $capEvent = [ordered]@{ id = 'evt_capseed_1'; session_id = 'sess_cap_1'; project_root = $RepoA; timestamp = 1700000000; role = 'tool'; content = $capBody; tool_name = 'bash'; touched_files = ''; weight = 1.0 }
    Write-Utf8NoBom (Join-Path $capDir 'l2/events.jsonl') (($capEvent | ConvertTo-Json -Compress -Depth 5) + "`n")
    $capL2 = Get-L2Snapshot $capDir
    Assert-Contains $capL2 'tailmarkerzulu' 'L2 keeps the full raw content uncapped'
    $rCapIn = @(ConvertFrom-MemlogJson (Invoke-Memlog -Arguments @('search', 'capword', '--json') -DataDir $capDir).StdOut 'search within cap')
    Assert-True ($rCapIn.Count -ge 1 -and $rCapIn[0].event_id -eq 'evt_capseed_1') 'tokens within the index cap remain searchable'
    $rCapOut = @(ConvertFrom-MemlogJson (Invoke-Memlog -Arguments @('search', 'tailmarkerzulu', '--json') -DataDir $capDir).StdOut 'search beyond cap')
    Assert-True ($rCapOut.Count -eq 0) 'tokens beyond the index cap are not indexed'

    # 24. L1 segment integrity: a lost segment file is detected by doctor and self-heals on shallow sleep.
    $script:StepCount++
    $segDir = Join-Path $script:TempRoot 'segment-integrity'
    $null = Invoke-Memlog -Arguments @('init') -DataDir $segDir
    $null = Invoke-Memlog -Arguments @('record', '--content', 'segIntegrityAlpha durable memory decision', '--project-root', $RepoA, '--session', 'seg_s1') -DataDir $segDir
    $null = Invoke-Memlog -Arguments @('record', '--content', 'segIntegrityBeta fallback decision', '--project-root', $RepoA, '--session', 'seg_s1') -DataDir $segDir
    $null = Invoke-Memlog -Arguments @('sleep', '--shallow') -DataDir $segDir
    $segFiles = @(Get-ChildItem -LiteralPath (Join-Path $segDir 'l1/segments') -Filter 'seg_*.jsonl')
    Assert-True ($segFiles.Count -ge 1) 'shallow sleep writes at least one segment'
    Remove-Item -LiteralPath $segFiles[0].FullName -Force
    $docBroken = Invoke-Memlog -Arguments @('doctor', '--deep', '--json') -DataDir $segDir -AllowFailure
    $docBrokenJson = ConvertFrom-MemlogJson $docBroken.StdOut 'doctor after segment loss'
    $segMissing = @($docBrokenJson.deep.issues | Where-Object { $_.code -eq 'segment_missing' })
    Assert-True ($segMissing.Count -ge 1) 'doctor --deep reports segment_missing after a segment file is deleted'
    $null = Invoke-Memlog -Arguments @('sleep', '--shallow') -DataDir $segDir
    $docHealed = ConvertFrom-MemlogJson (Invoke-Memlog -Arguments @('doctor', '--deep', '--json') -DataDir $segDir).StdOut 'doctor after self-heal'
    Assert-True (@($docHealed.deep.issues | Where-Object { $_.code -eq 'segment_missing' }).Count -eq 0) 'shallow sleep rebuilds the missing segment (self-heal)'
    $rSeg = @(ConvertFrom-MemlogJson (Invoke-Memlog -Arguments @('search', 'segIntegrityAlpha', '--json') -DataDir $segDir).StdOut 'search after self-heal')
    Assert-True ($rSeg.Count -ge 1) 'search works after segment self-heal'

    Write-Host ""
    Write-Host "============================================================"
    Write-Host " memlog E2E PASSED: $script:StepCount scenario groups, $script:PassCount assertions"
    Write-Host "============================================================"
} finally {
    if (Test-Path -LiteralPath $script:TempRoot) {
        try {
            Remove-Item -LiteralPath $script:TempRoot -Recurse -Force -ErrorAction Stop
        } catch {
            Write-Warning "Could not fully clean temp dir $script:TempRoot : $($_.Exception.Message)"
        }
    }
}
