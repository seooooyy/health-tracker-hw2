$ErrorActionPreference = 'Stop'

$proxyName = 'health-tracker-proxy'
$stageProxyName = 'health-tracker-proxy-stage'
$networkName = 'health-tracker-network'
$volumeName = 'health-tracker-proxy-config'
$templatePath = Join-Path $PSScriptRoot '..\nginx\default.conf.template'
$runId = if ($env:GITHUB_RUN_ID) { $env:GITHUB_RUN_ID } else { 'local-bootstrap' }
$attempt = if ($env:GITHUB_RUN_ATTEMPT) { $env:GITHUB_RUN_ATTEMPT } else { '1' }
$taskTemp = if ($env:RUNNER_TEMP) { $env:RUNNER_TEMP } else { $env:TEMP }
$probeDirectory = Join-Path $taskTemp ("health-tracker-bootstrap-{0}-{1}" -f $runId, $attempt)
$phasePath = Join-Path $probeDirectory 'phase.txt'
$stopPath = Join-Path $probeDirectory 'stop.txt'
$csvPath = Join-Path (Get-Location) 'redeployment-bootstrap-http-probes-local.csv'
$summaryPath = Join-Path (Get-Location) 'redeployment-bootstrap-summary-local.md'
$probeJob = $null
$records = @()
$oldStopped = $false
$bootstrapCompleted = $false
$bootstrapError = $null
$oldVersion = 'unknown'

function Invoke-Docker {
    param([Parameter(Mandatory = $true)][string[]]$Arguments)
    $result = & docker @Arguments
    $exitCode = $LASTEXITCODE
    if ($exitCode -ne 0) {
        throw "docker $($Arguments -join ' ') failed with exit code $exitCode. $($result -join ' ')"
    }
    return $result
}

function Test-ContainerHealth {
    param([string]$ContainerName, [string]$ExpectedVersion)
    $python = "import urllib.request; print(urllib.request.urlopen('http://127.0.0.1:8000/health', timeout=2).read().decode())"
    $body = Invoke-Docker @('exec', $ContainerName, 'python', '-c', $python)
    $payload = (($body -join [Environment]::NewLine) | ConvertFrom-Json)
    if ($payload.status -ne 'ok' -or $payload.version -ne $ExpectedVersion) {
        throw "$ContainerName health response did not match expected version '$ExpectedVersion'."
    }
}

$existingProxy = & docker container ls --all --filter "name=^/$proxyName$" --format '{{.Names}}'
if ($LASTEXITCODE -ne 0) { throw 'Could not inspect the current Docker containers.' }
if ($existingProxy -contains $proxyName) {
    throw 'The Nginx proxy already exists. The one-time bootstrap is only for a direct-port deployment.'
}
$legacyJson = Invoke-Docker @('inspect', 'health-tracker-hw3')
$legacy = (($legacyJson -join [Environment]::NewLine) | ConvertFrom-Json)[0]
if (-not $legacy.State.Running) {
    throw 'The legacy health-tracker-hw3 container is not running; start it before the one-time proxy bootstrap.'
}
$oldImage = [string]$legacy.Config.Image
$versionSetting = @($legacy.Config.Env | Where-Object { $_ -like 'APP_VERSION=*' } | Select-Object -First 1)
if ($versionSetting.Count -gt 0) {
    $oldVersion = $versionSetting[0].Substring('APP_VERSION='.Length)
}
else {
    $oldVersion = $oldImage
}

New-Item -ItemType Directory -Path $probeDirectory -Force | Out-Null
Remove-Item -LiteralPath $phasePath, $stopPath -Force -ErrorAction SilentlyContinue

try {
    $network = & docker network ls --filter "name=^$networkName$" --format '{{.Name}}'
    if ($LASTEXITCODE -ne 0) { throw 'Could not inspect Docker networks.' }
    if ($network -notcontains $networkName) { $null = Invoke-Docker @('network', 'create', $networkName) }
    $volume = & docker volume ls --filter "name=^$volumeName$" --format '{{.Name}}'
    if ($LASTEXITCODE -ne 0) { throw 'Could not inspect Docker volumes.' }
    if ($volume -notcontains $volumeName) { $null = Invoke-Docker @('volume', 'create', $volumeName) }

    $oldBlue = & docker container ls --all --filter 'name=^/health-tracker-blue$' --format '{{.Names}}'
    if ($LASTEXITCODE -ne 0) { throw 'Could not inspect the blue app slot.' }
    if ($oldBlue -contains 'health-tracker-blue') {
        $null = Invoke-Docker @('container', 'rm', '--force', 'health-tracker-blue')
    }
    $null = Invoke-Docker @(
        'run', '--detach', '--name', 'health-tracker-blue', '--restart', 'unless-stopped',
        '--network', $networkName, '--env', "APP_VERSION=$oldVersion", $oldImage
    )
    $blueHealthy = $false
    for ($attemptNumber = 1; $attemptNumber -le 15; $attemptNumber++) {
        try { Test-ContainerHealth -ContainerName 'health-tracker-blue' -ExpectedVersion $oldVersion; $blueHealthy = $true; break }
        catch { Start-Sleep -Seconds 1 }
    }
    if (-not $blueHealthy) { throw 'The blue copy of the currently serving app did not pass its internal health check.' }

    $existingStage = & docker container ls --all --filter "name=^/$stageProxyName$" --format '{{.Names}}'
    if ($LASTEXITCODE -ne 0) { throw 'Could not inspect the temporary proxy container.' }
    if ($existingStage -contains $stageProxyName) { $null = Invoke-Docker @('container', 'rm', '--force', $stageProxyName) }
    $null = Invoke-Docker @(
        'run', '--detach', '--name', $stageProxyName, '--network', $networkName,
        '--publish', '127.0.0.1:18081:80', '--mount', "source=$volumeName,target=/etc/nginx/conf.d",
        'nginx:stable-alpine'
    )

    $configPath = Join-Path $probeDirectory 'bootstrap-default.conf'
    $template = Get-Content -LiteralPath $templatePath -Raw
    $config = $template.Replace('__ACTIVE_SLOT__', 'health-tracker-blue')
    [System.IO.File]::WriteAllText($configPath, $config, [System.Text.Encoding]::ASCII)
    $null = Invoke-Docker @('cp', $configPath, "${stageProxyName}:/etc/nginx/conf.d/default.conf")
    $null = Invoke-Docker @('exec', $stageProxyName, 'nginx', '-t')
    $null = Invoke-Docker @('exec', $stageProxyName, 'nginx', '-s', 'reload')

    $stageReady = $false
    for ($attemptNumber = 1; $attemptNumber -le 15; $attemptNumber++) {
        try {
            $stageResponse = Invoke-WebRequest -Uri 'http://127.0.0.1:18081/health' -UseBasicParsing -TimeoutSec 2
            $stagePayload = $stageResponse.Content | ConvertFrom-Json
            if ($stageResponse.StatusCode -eq 200 -and $stagePayload.version -eq $oldVersion) { $stageReady = $true; break }
        }
        catch { Start-Sleep -Milliseconds 300 }
    }
    if (-not $stageReady) { throw 'The staging Nginx proxy did not serve the current app version.' }

    $null = Invoke-Docker @('container', 'rm', '--force', $stageProxyName)
    [System.IO.File]::WriteAllText($phasePath, 'Before')
    $probeJob = Start-Job -ArgumentList 'http://localhost:8001/health', $phasePath, $stopPath -ScriptBlock {
        param($TargetUri, $PhaseFile, $StopFile)
        $samples = New-Object 'System.Collections.Generic.List[object]'
        while (-not (Test-Path -LiteralPath $StopFile)) {
            $phase = 'Unknown'
            try { $phase = (Get-Content -LiteralPath $PhaseFile -Raw).Trim() } catch { }
            $timestamp = [DateTime]::UtcNow
            $timer = [System.Diagnostics.Stopwatch]::StartNew()
            $status = $null; $version = ''; $errorText = ''; $ok = $false
            try {
                $response = Invoke-WebRequest -Uri $TargetUri -UseBasicParsing -Method Get -TimeoutSec 2
                $status = [int]$response.StatusCode; $ok = $status -eq 200
                try { $payload = $response.Content | ConvertFrom-Json; if ($payload.version) { $version = [string]$payload.version } } catch { }
            }
            catch {
                try { if ($_.Exception.Response) { $status = [int]$_.Exception.Response.StatusCode } } catch { }
                $errorText = $_.Exception.Message -replace '[\r\n]+', ' '
            }
            finally { $timer.Stop() }
            $samples.Add([pscustomobject]@{
                timestamp_utc = $timestamp.ToString('o'); phase = $phase; success = $ok
                http_status = $status; latency_ms = [Math]::Round($timer.Elapsed.TotalMilliseconds, 2)
                version = $version; error = $errorText
            })
            Start-Sleep -Milliseconds 100
        }
        $samples
    }
    Start-Sleep -Seconds 2
    [System.IO.File]::WriteAllText($phasePath, 'During')
    $null = Invoke-Docker @('stop', 'health-tracker-hw3')
    $oldStopped = $true

    $null = Invoke-Docker @(
        'run', '--detach', '--name', $proxyName, '--restart', 'unless-stopped', '--network', $networkName,
        '--publish', '8001:80', '--mount', "source=$volumeName,target=/etc/nginx/conf.d", 'nginx:stable-alpine'
    )
    $publicReady = $false
    for ($attemptNumber = 1; $attemptNumber -le 20; $attemptNumber++) {
        try {
            $response = Invoke-WebRequest -Uri 'http://localhost:8001/health' -UseBasicParsing -TimeoutSec 3
            $payload = $response.Content | ConvertFrom-Json
            if ($response.StatusCode -eq 200 -and $payload.version -eq $oldVersion) { $publicReady = $true; break }
        }
        catch { Write-Host "Proxy cutover health attempt $attemptNumber failed: $($_.Exception.Message)" }
        Start-Sleep -Milliseconds 300
    }
    if (-not $publicReady) { throw 'Proxy cutover did not restore the previous app version on port 8001.' }
    $bootstrapCompleted = $true
    [System.IO.File]::WriteAllText($phasePath, 'After')
    Start-Sleep -Seconds 2
}
catch {
    $bootstrapError = $_.Exception
    Write-Host "Proxy bootstrap failed: $($bootstrapError.Message)"
    if ($oldStopped) {
        try {
            $runningProxy = & docker container ls --all --filter "name=^/$proxyName$" --format '{{.Names}}'
            if ($runningProxy -contains $proxyName) { $null = Invoke-Docker @('container', 'rm', '--force', $proxyName) }
            $null = Invoke-Docker @('start', 'health-tracker-hw3')
            $oldStopped = $false
        }
        catch { Write-Host "Legacy container recovery failed: $($_.Exception.Message)" }
    }
}
finally {
    if ($probeJob) {
        [System.IO.File]::WriteAllText($stopPath, 'stop')
        $null = Wait-Job -Job $probeJob -Timeout 30
        if ($probeJob.State -eq 'Running') { Stop-Job -Job $probeJob }
        $records = @(Receive-Job -Job $probeJob -ErrorAction SilentlyContinue)
        Remove-Job -Job $probeJob -Force -ErrorAction SilentlyContinue
    }
    if ($records.Count -gt 0) { $records | Export-Csv -LiteralPath $csvPath -NoTypeInformation -Encoding UTF8 }
    else { 'timestamp_utc,phase,success,http_status,latency_ms,version,error' | Set-Content -LiteralPath $csvPath -Encoding UTF8 }

    $summary = @(
        '# One-time Nginx Proxy Bootstrap'
        ''
        "- Prior app version: ``$oldVersion``"
        "- Bootstrap completed: **$bootstrapCompleted**"
        '- This first-time port handoff is a migration measurement, not a zero-downtime Blue/Green proof.'
        ''
        '| Phase | Requests | HTTP 200 | Failed | Success rate |'
        '|---|---:|---:|---:|---:|'
    )
    foreach ($phaseName in @('Before', 'During', 'After')) {
        $phaseRecords = @($records | Where-Object { $_.phase -eq $phaseName })
        $phaseSuccess = @($phaseRecords | Where-Object { $_.success })
        $phaseFailed = @($phaseRecords | Where-Object { -not $_.success })
        $phaseRate = 0
        if ($phaseRecords.Count -gt 0) { $phaseRate = [Math]::Round(100 * $phaseSuccess.Count / $phaseRecords.Count, 2) }
        $summary += "| $phaseName | $($phaseRecords.Count) | $($phaseSuccess.Count) | $($phaseFailed.Count) | $phaseRate% |"
    }
    $summary += ''
    $totalFailures = @($records | Where-Object { -not $_.success }).Count
    $totalSuccess = @($records | Where-Object { $_.success }).Count
    $totalRate = 0
    if ($records.Count -gt 0) { $totalRate = [Math]::Round(100 * $totalSuccess / $records.Count, 2) }
    $summary += "- Total failures: $totalFailures"
    $summary += "- Overall HTTP 200 success rate: $totalRate%"
    $summary += "- Raw CSV: ``$csvPath``"
    if ($bootstrapError) { $summary += "- Bootstrap error: $($bootstrapError.Message)" }
    $summaryText = $summary -join [Environment]::NewLine
    [System.IO.File]::WriteAllText($summaryPath, ($summaryText + [Environment]::NewLine), [System.Text.UTF8Encoding]::new($false))
    Write-Host $summaryText
}

if ($bootstrapError) { throw $bootstrapError }
