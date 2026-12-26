#Requires -Version 7.0
param(
    [string]$AeCompiler = 'D:\DevTools\ae-target\release\ae.exe',
    [int[]]$Sizes = @(10000, 50000, 100000),
    [int]$ColdRuns = 3,
    [int]$RecordOps = 20,
    [int]$IncrementalSleepOps = 10,
    [int]$SearchOps = 20,
    [int]$ExplainOps = 10,
    [string]$OutFile = '',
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
        & $AeCompiler build src\main.ae -o memlog.exe
        if ($LASTEXITCODE -ne 0) { throw "ae build failed with exit code $LASTEXITCODE" }
    } finally {
        Pop-Location
    }
}
if (-not (Test-Path -LiteralPath $MemlogExe)) {
    throw "memlog.exe not found at $MemlogExe"
}

function Invoke-Timed([string[]]$Arguments) {
    $psi = [System.Diagnostics.ProcessStartInfo]::new()
    $psi.FileName = $MemlogExe
    foreach ($a in $Arguments) { $null = $psi.ArgumentList.Add($a) }
    $psi.WorkingDirectory = $RepoRoot
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8
    $psi.StandardErrorEncoding = [System.Text.Encoding]::UTF8
    $proc = [System.Diagnostics.Process]::new()
    $proc.StartInfo = $psi
    try {
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $null = $proc.Start()
        $outTask = $proc.StandardOutput.ReadToEndAsync()
        $errTask = $proc.StandardError.ReadToEndAsync()
        $proc.WaitForExit()
        $sw.Stop()
        $stdout = $outTask.GetAwaiter().GetResult()
        $stderr = $errTask.GetAwaiter().GetResult()
        if ($proc.ExitCode -ne 0) {
            throw "memlog $($Arguments -join ' ') failed (exit=$($proc.ExitCode)): $stderr $stdout"
        }
        return [pscustomobject]@{ Ms = $sw.Elapsed.TotalMilliseconds; StdOut = $stdout }
    } finally {
        $proc.Dispose()
    }
}

function Get-Percentile([double[]]$Values, [double]$P) {
    if ($Values.Count -eq 0) { return 0.0 }
    $sorted = @($Values | Sort-Object)
    $rank = [Math]::Ceiling(($P / 100.0) * $sorted.Count) - 1
    if ($rank -lt 0) { $rank = 0 }
    if ($rank -ge $sorted.Count) { $rank = $sorted.Count - 1 }
    return [Math]::Round($sorted[$rank], 1)
}

$utf8NoBom = [System.Text.UTF8Encoding]::new($false)

function Write-BenchEvents([string]$L2Path, [int]$From, [int]$Count, [int]$ProjectCount = 5) {
    $sb = [System.Text.StringBuilder]::new()
    for ($i = 0; $i -lt $Count; $i++) {
        $n = $From + $i
        $role = if ($n % 4 -eq 0) { 'decision' } else { 'assistant' }
        $weight = if ($n % 4 -eq 0) { 1.5 } else { 1.0 }
        $ev = [ordered]@{
            id            = "evt_b_$n"
            session_id    = "s_$($n % 200)"
            project_root  = "D:/bench/proj$($n % $ProjectCount)"
            timestamp     = 1796000000 + $n
            role          = $role
            content       = "bench topic$($n % 80) component$($n % 40) 中文分词 索引 方案 number$n detail"
            tool_name     = ''
            touched_files = "src/mod$($n % 30).ae"
            weight        = $weight
        }
        $null = $sb.AppendLine(($ev | ConvertTo-Json -Compress))
    }
    [System.IO.File]::AppendAllText($L2Path, $sb.ToString(), $utf8NoBom)
}

function Write-OneBenchEvent([string]$L2Path, [int]$N) {
    $ev = [ordered]@{
        id            = "evt_inc_$N"
        session_id    = "s_inc_$($N % 10)"
        project_root  = 'D:/bench/proj1'
        timestamp     = 1797000000 + $N
        role          = 'decision'
        content       = "incremental event $N topic42 中文分词 detail"
        tool_name     = ''
        touched_files = ''
        weight        = 1.5
    }
    [System.IO.File]::AppendAllText($L2Path, (($ev | ConvertTo-Json -Compress) + "`n"), $utf8NoBom)
}

$results = @()
$tempRoot = Join-Path ([System.IO.Path]::GetTempPath()) ('memlog-bench-' + [guid]::NewGuid().ToString('N').Substring(0, 10))
$null = New-Item -ItemType Directory -Path $tempRoot -Force

try {
    foreach ($size in $Sizes) {
        Write-Host ""
        Write-Host "=== Benchmarking $size events ==="
        $coldTimes = @()
        $dataDir = ''
        for ($run = 1; $run -le $ColdRuns; $run++) {
            $dir = Join-Path $tempRoot ("data_${size}_${run}")
            $null = Invoke-Timed @('init', '--data-dir', $dir)
            Write-BenchEvents (Join-Path $dir 'l2\events.jsonl') 0 $size
            $r = Invoke-Timed @('sleep', '--shallow', '--data-dir', $dir)
            $coldTimes += $r.Ms
            if ($run -eq $ColdRuns) { $dataDir = $dir }
        }
        $coldP95 = Get-Percentile $coldTimes 95.0

        # Warm incremental path on the last built database
        $l2Path = Join-Path $dataDir 'l2\events.jsonl'
        $recordTimes = @()
        $incSleepTimes = @()
        for ($k = 0; $k -lt $RecordOps; $k++) {
            $rRec = Invoke-Timed @('record', '--content', "incremental record $k topic42", '--project-root', 'D:/bench/proj1', '--role', 'decision', '--data-dir', $dataDir)
            $recordTimes += $rRec.Ms
            if ($k -lt $IncrementalSleepOps) {
                $rSl = Invoke-Timed @('sleep', '--shallow', '--data-dir', $dataDir)
                $incSleepTimes += $rSl.Ms
            }
        }

        $searchTimes = @()
        for ($q = 0; $q -lt $SearchOps; $q++) {
            $topic = 10 + ($q % 40)
            $rS = Invoke-Timed @('search', "topic$topic 中文分词", '--project-root', 'D:/bench/proj1', '--json', '--data-dir', $dataDir)
            $searchTimes += $rS.Ms
        }
        $explainTimes = @()
        for ($q = 0; $q -lt $ExplainOps; $q++) {
            $topic = 10 + ($q % 40)
            $rE = Invoke-Timed @('explain', "topic$topic 中文分词", '--project-root', 'D:/bench/proj1', '--limit', '5', '--json', '--data-dir', $dataDir)
            $explainTimes += $rE.Ms
        }
        $rDeep = Invoke-Timed @('sleep', '--deep', '--data-dir', $dataDir)
        $segFiles = @(Get-ChildItem (Join-Path $dataDir 'l1\segments') -Filter '*.jsonl' -ErrorAction SilentlyContinue).Count

        $row = [pscustomobject]@{
            events                  = $size
            cold_shallow_p95_ms     = $coldP95
            incremental_record_p95  = Get-Percentile $recordTimes 95.0
            incremental_sleep_p95   = Get-Percentile $incSleepTimes 95.0
            search_p95_ms           = Get-Percentile $searchTimes 95.0
            explain_p95_ms          = Get-Percentile $explainTimes 95.0
            deep_compaction_ms      = [Math]::Round($rDeep.Ms, 1)
            segments_after_compact  = $segFiles
            cold_runs_ms            = ($coldTimes | ForEach-Object { [Math]::Round($_, 1) }) -join '/'
        }
        $results += $row
        $row | Format-List | Out-String | Write-Host
    }

    Write-Host "=== Benchmark Summary (P95, ms) ==="
    $results | Format-Table -AutoSize | Out-String | Write-Host

    if ($OutFile -ne '') {
        $payload = [ordered]@{
            generated_at_utc = [DateTimeOffset]::UtcNow.ToString('o')
            memlog_exe       = $MemlogExe
            sizes            = $Sizes
            results          = $results
        }
        $dir = Split-Path -Parent $OutFile
        if ($dir -and -not (Test-Path -LiteralPath $dir)) { $null = New-Item -ItemType Directory -Path $dir -Force }
        [System.IO.File]::WriteAllText($OutFile, ($payload | ConvertTo-Json -Depth 10), $utf8NoBom)
        Write-Host "Wrote benchmark JSON to $OutFile"
    }
} finally {
    if (Test-Path -LiteralPath $tempRoot) {
        try { Remove-Item -LiteralPath $tempRoot -Recurse -Force -ErrorAction Stop } catch { Write-Warning "Could not clean $tempRoot : $($_.Exception.Message)" }
    }
}
