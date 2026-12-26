# Local replica of the CI "Package release artifact" step.
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$RepoRoot = 'D:\用户\trevv\桌面\memlog'
Set-Location $RepoRoot
$dist = Join-Path $RepoRoot 'dist'
if (Test-Path $dist) { Remove-Item $dist -Recurse -Force }
New-Item -ItemType Directory -Path $dist -Force | Out-Null
$baseName = 'memlog-windows-x64'
$stage = Join-Path $dist $baseName
New-Item -ItemType Directory -Path $stage -Force | Out-Null
Copy-Item README.md, DESIGN.md -Destination $stage
New-Item -ItemType Directory -Path (Join-Path $stage 'eval/sessions') -Force | Out-Null
Copy-Item eval/baseline.json, eval/golden.jsonl -Destination (Join-Path $stage 'eval')
Copy-Item eval/sessions/sample_cn_code.jsonl -Destination (Join-Path $stage 'eval/sessions')
Copy-Item memlog.exe -Destination $stage
Compress-Archive -Path (Join-Path $stage '*') -DestinationPath (Join-Path $dist "$baseName.zip") -Force
$verify = Join-Path ([IO.Path]::GetTempPath()) ('memlog-pkg-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Path $verify | Out-Null
Expand-Archive -LiteralPath (Join-Path $dist "$baseName.zip") -DestinationPath $verify
Push-Location $verify
try {
    $report = & ./memlog.exe eval --json --baseline eval/baseline.json | ConvertFrom-Json
    if ($LASTEXITCODE -ne 0 -or $report.has_regression -ne $false -or $report.total_cases -lt 40) {
        throw "packaged eval failed: exit=$LASTEXITCODE regression=$($report.has_regression) cases=$($report.total_cases)"
    }
    Write-Host "PACKAGED EVAL OK: cases=$($report.total_cases) regression=$($report.has_regression)"
    & ./memlog.exe init --data-dir .\pkgdata | Out-Null
    & ./memlog.exe record --data-dir .\pkgdata --content 'packaged smoke decision' | Out-Null
    $hits = & ./memlog.exe search --data-dir .\pkgdata 'packaged smoke' --json | ConvertFrom-Json
    if (@($hits).Count -lt 1) { throw 'packaged search found nothing' }
    Write-Host "PACKAGED SMOKE OK: search found $(@($hits).Count) hit(s)"
    & ./memlog.exe sleep --data-dir .\pkgdata --shallow | Out-Null
    $hits2 = & ./memlog.exe search --data-dir .\pkgdata 'packaged smoke' --json | ConvertFrom-Json
    if (@($hits2).Count -lt 1) { throw 'packaged search after sleep found nothing' }
    Write-Host "PACKAGED POST-SLEEP SEARCH OK"
} finally { Pop-Location }
Get-ChildItem $dist | Format-Table Name, Length
Write-Host "PACKAGE REPLICATION PASSED"
