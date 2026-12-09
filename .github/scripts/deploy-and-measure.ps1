$ErrorActionPreference = 'Stop'

$imageTag = $env:IMAGE_TAG
$dockerHubUsername = $env:DOCKERHUB_USERNAME
$imageOverride = $env:IMAGE_REF
$versionOverride = $env:APP_VERSION_OVERRIDE
$runId = $env:GITHUB_RUN_ID
$runAttempt = $env:GITHUB_RUN_ATTEMPT
$proxyName = 'health-tracker-proxy'
$networkName = 'health-tracker-network'
$templatePath = Join-Path $PSScriptRoot '..\nginx\default.conf.template'
$probeCsvPath = Join-Path $env:RUNNER_TEMP ("health-tracker-probes-{0}-{1}.csv" -f $runId, $runAttempt)
$probeDirectory = Join-Path $env:RUNNER_TEMP ("health-tracker-probe-{0}-{1}" -f $runId, $runAttempt)
$phasePath = Join-Path $probeDirectory 'phase.txt'
$stopPath = Join-Path $probeDirectory 'stop.txt'
$summaryPath = $env:GITHUB_STEP_SUMMARY
$probeJob = $null
$deployError = $null
$rollbackError = $null
$records = @()
$activeSlot = $null
$candidateSlot = $null
$versionBefore = 'unknown'
$versionAfter = 'unknown'
$imageBefore = 'unknown'
$imageIdBefore = 'unknown'
$imageAfter = 'unknown'
$imageIdAfter = 'unknown'
$proxySwitched = $false
$oldSlotStopped = $false
$rollbackPerformed = $false

function Invoke-Docker {
    param([Parameter(Mandatory = $true)][string[]]$Arguments)

    $result = & docker @Arguments
    $exitCode = $LASTEXITCODE
    if ($exitCode -ne 0) {
        throw "docker $($Arguments -join ' ') failed with exit code $exitCode. $($result -join ' ')"
    }
    return $result
}

function Get-ActiveSlot {
    $config = Invoke-Docker @('exec', $proxyName, 'cat', '/etc/nginx/conf.d/default.conf')
    $configText = $config -join [Environment]::NewLine
    if ($configText -notmatch 'server\s+(health-tracker-(blue|green)):8000') {
        throw 'The active app slot could not be identified from the Nginx upstream configuration.'
    }
    return $Matches[1]
}

function Write-ProxyConfig {
    param(
        [Parameter(Mandatory = $true)][string]$Slot,
        [Parameter(Mandatory = $true)][string]$Destination
    )

    $template = Get-Content -LiteralPath $templatePath -Raw
    $config = $template.Replace('__ACTIVE_SLOT__', $Slot)
    [System.IO.File]::WriteAllText($Destination, $config, [System.Text.Encoding]::ASCII)
}

function Set-ProxySlot {
    param([Parameter(Mandatory = $true)][string]$Slot)

    $configPath = Join-Path $probeDirectory ("upstream-$Slot.conf")
    $restorePath = Join-Path $probeDirectory 'upstream-restore.conf'
    $previousConfig = Invoke-Docker @('exec', $proxyName, 'cat', '/etc/nginx/conf.d/default.conf')
    [System.IO.File]::WriteAllText($restorePath, ($previousConfig -join [Environment]::NewLine), [System.Text.Encoding]::ASCII)
    Write-ProxyConfig -Slot $Slot -Destination $configPath
    try {
        $null = Invoke-Docker @('cp', $configPath, "${proxyName}:/etc/nginx/conf.d/default.conf")
        $null = Invoke-Docker @('exec', $proxyName, 'nginx', '-t')
        $null = Invoke-Docker @('exec', $proxyName, 'nginx', '-s', 'reload')
    }
    catch {
        $null = Invoke-Docker @('cp', $restorePath, "${proxyName}:/etc/nginx/conf.d/default.conf")
        $null = Invoke-Docker @('exec', $proxyName, 'nginx', '-t')
        $null = Invoke-Docker @('exec', $proxyName, 'nginx', '-s', 'reload')
        throw
    }
}

function Get-HealthPayload {
    $response = Invoke-WebRequest -Uri 'http://localhost:8001/health' -UseBasicParsing -TimeoutSec 3
    if ($response.StatusCode -ne 200) {
        throw "The public health endpoint returned HTTP $($response.StatusCode)."
    }
    return ($response.Content | ConvertFrom-Json)
}

function Test-ContainerHealth {
    param(
        [Parameter(Mandatory = $true)][string]$ContainerName,
        [Parameter(Mandatory = $true)][string]$ExpectedVersion
    )

    $python = "import urllib.request; print(urllib.request.urlopen('http://127.0.0.1:8000/health', timeout=2).read().decode())"
    $body = Invoke-Docker @('exec', $ContainerName, 'python', '-c', $python)
    $payload = (($body -join [Environment]::NewLine) | ConvertFrom-Json)
    if ($payload.status -ne 'ok' -or $payload.version -ne $ExpectedVersion) {
        throw "$ContainerName returned an unexpected health response: $($body -join ' ')"
    }
}

function Restore-PreviousSlot {
    if (-not $activeSlot) { return }

    $oldContainers = & docker container ls --all --filter "name=^/$activeSlot$" --format '{{.Names}}'
    if ($LASTEXITCODE -eq 0 -and $oldContainers -contains $activeSlot) {
        $oldState = & docker inspect --format '{{.State.Running}}' $activeSlot
        if ($LASTEXITCODE -eq 0 -and ([string]$oldState).Trim() -ne 'true') {
            $null = Invoke-Docker @('start', $activeSlot)
        }
        $oldHealthy = $false
        for ($attempt = 1; $attempt -le 15; $attempt++) {
            try {
                Test-ContainerHealth -ContainerName $activeSlot -ExpectedVersion $versionBefore
                $oldHealthy = $true
                break
            }
            catch { Start-Sleep -Milliseconds 300 }
        }
        if (-not $oldHealthy) { throw "Previous slot $activeSlot failed its health check during rollback." }
        Set-ProxySlot -Slot $activeSlot
        $oldResponse = Get-HealthPayload
        if ($oldResponse.version -ne $versionBefore) {
            throw "Rollback endpoint returned version '$($oldResponse.version)', expected '$versionBefore'."
        }
        $script:rollbackPerformed = $true
    }
}

if ($imageTag -notmatch '^[0-9a-f]{40}$') {
    throw "Unexpected commit SHA: $imageTag"
}
if ([string]::IsNullOrWhiteSpace($imageOverride) -and [string]::IsNullOrWhiteSpace($dockerHubUsername)) {
    throw 'DOCKERHUB_USERNAME is not configured.'
}
$targetImage = $imageOverride
if ([string]::IsNullOrWhiteSpace($targetImage)) {
    $targetImage = "$dockerHubUsername/health-tracker:$imageTag"
}
$deploymentVersion = $versionOverride
if ([string]::IsNullOrWhiteSpace($deploymentVersion)) {
    $deploymentVersion = $imageTag
}

New-Item -ItemType Directory -Path $probeDirectory -Force | Out-Null
Remove-Item -LiteralPath $phasePath, $stopPath -Force -ErrorAction SilentlyContinue

try {
    $proxyState = & docker container ls --all --filter "name=^/$proxyName$" --format '{{.Names}}'
    if ($LASTEXITCODE -ne 0) { throw 'Could not inspect Docker containers.' }
    if ($proxyState -notcontains $proxyName) {
        throw 'The Nginx proxy is not installed. Run .github/scripts/bootstrap-nginx-proxy.ps1 once on the Windows Docker host before deploying.'
    }
    $activeSlot = Get-ActiveSlot
    $candidateSlot = if ($activeSlot -eq 'health-tracker-blue') { 'health-tracker-green' } else { 'health-tracker-blue' }
    $beforePayload = Get-HealthPayload
    $versionBefore = [string]$beforePayload.version
    $activeInfo = Invoke-Docker @('inspect', '--format', '{{.Config.Image}}|{{.Image}}', $activeSlot)
    $activeParts = ([string]($activeInfo -join '')).Trim() -split '\|', 2
    $imageBefore = $activeParts[0]
    if ($activeParts.Count -gt 1) { $imageIdBefore = $activeParts[1] }

    [System.IO.File]::WriteAllText($phasePath, 'Before')
    $probeJob = Start-Job -ArgumentList 'http://localhost:8001/health', $phasePath, $stopPath -ScriptBlock {
        param($TargetUri, $PhaseFile, $StopFile)
        $samples = New-Object 'System.Collections.Generic.List[object]'
        while (-not (Test-Path -LiteralPath $StopFile)) {
            $phase = 'Unknown'
            try { $phase = (Get-Content -LiteralPath $PhaseFile -Raw).Trim() } catch { }
            $timestamp = [DateTime]::UtcNow
            $timer = [System.Diagnostics.Stopwatch]::StartNew()
            $status = $null
            $version = ''
            $errorText = ''
            $ok = $false
            try {
                $response = Invoke-WebRequest -Uri $TargetUri -UseBasicParsing -Method Get -TimeoutSec 2
                $status = [int]$response.StatusCode
                $ok = $status -eq 200
                try {
                    $payload = $response.Content | ConvertFrom-Json
                    if ($payload.version) { $version = [string]$payload.version }
                }
                catch { }
            }
            catch {
                try { if ($_.Exception.Response) { $status = [int]$_.Exception.Response.StatusCode } } catch { }
                $errorText = $_.Exception.Message -replace '[\r\n]+', ' '
            }
            finally { $timer.Stop() }
            $samples.Add([pscustomobject]@{
                timestamp_utc = $timestamp.ToString('o')
                phase = $phase
                success = $ok
                http_status = $status
                latency_ms = [Math]::Round($timer.Elapsed.TotalMilliseconds, 2)
                version = $version
                error = $errorText
            })
            Start-Sleep -Milliseconds 100
        }
        $samples
    }

    # Collect a stable baseline before pulling or starting the candidate.
    Start-Sleep -Seconds 2
    [System.IO.File]::WriteAllText($phasePath, 'During')

    if ($env:SKIP_IMAGE_PULL -ne 'true') {
        $null = Invoke-Docker @('pull', $targetImage)
    }

    $network = & docker network ls --filter "name=^$networkName$" --format '{{.Name}}'
    if ($LASTEXITCODE -ne 0) { throw 'Could not inspect Docker networks.' }
    if ($network -notcontains $networkName) {
        throw "Docker network '$networkName' is missing. Run the proxy bootstrap script again."
    }

    $inactive = & docker container ls --all --filter "name=^/$candidateSlot$" --format '{{.Names}}'
    if ($LASTEXITCODE -ne 0) { throw 'Could not inspect the inactive app slot.' }
    if ($inactive -contains $candidateSlot) {
        $null = Invoke-Docker @('container', 'rm', '--force', $candidateSlot)
    }

    $null = Invoke-Docker @(
        'run', '--detach', '--name', $candidateSlot, '--restart', 'unless-stopped',
        '--network', $networkName, '--env', "APP_VERSION=$deploymentVersion", $targetImage
    )
    $candidateHealthy = $false
    for ($attempt = 1; $attempt -le 15; $attempt++) {
        try {
            Test-ContainerHealth -ContainerName $candidateSlot -ExpectedVersion $deploymentVersion
            $candidateHealthy = $true
            break
        }
        catch {
            Write-Host "Candidate health attempt $attempt failed: $($_.Exception.Message)"
            Start-Sleep -Seconds 1
        }
    }
    if (-not $candidateHealthy) {
        throw "Candidate $candidateSlot did not become healthy with version $deploymentVersion."
    }

    Set-ProxySlot -Slot $candidateSlot
    $proxySwitched = $true
    $publicHealthy = $false
    for ($attempt = 1; $attempt -le 20; $attempt++) {
        try {
            $publicPayload = Get-HealthPayload
            if ($publicPayload.version -eq $deploymentVersion) {
                $publicHealthy = $true
                break
            }
        }
        catch { Write-Host "Public health attempt $attempt failed: $($_.Exception.Message)" }
        Start-Sleep -Milliseconds 300
    }
    if (-not $publicHealthy) {
        throw "The proxy did not serve the expected version $deploymentVersion after switching upstream."
    }

    [System.IO.File]::WriteAllText($phasePath, 'After')
    Start-Sleep -Seconds 2
    $null = Invoke-Docker @('stop', $activeSlot)
    $oldSlotStopped = $true
    Start-Sleep -Seconds 1

    $afterInfo = Invoke-Docker @('inspect', '--format', '{{.Config.Image}}|{{.Image}}', $candidateSlot)
    $afterParts = ([string]($afterInfo -join '')).Trim() -split '\|', 2
    $imageAfter = $afterParts[0]
    if ($afterParts.Count -gt 1) { $imageIdAfter = $afterParts[1] }
    $versionAfter = $deploymentVersion
}
catch {
    $deployError = $_.Exception
    Write-Host "Deployment failed: $($deployError.Message)"
    if ($proxySwitched) {
        try { Restore-PreviousSlot }
        catch { $rollbackError = $_.Exception; Write-Host "Automatic rollback failed: $($rollbackError.Message)" }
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

    if ($records.Count -gt 0) {
        $records | Export-Csv -LiteralPath $probeCsvPath -NoTypeInformation -Encoding UTF8
    }
    else {
        'timestamp_utc,phase,success,http_status,latency_ms,version,error' | Set-Content -LiteralPath $probeCsvPath -Encoding UTF8
    }

    $successful = @($records | Where-Object { $_.success })
    $failed = @($records | Where-Object { -not $_.success })
    if ($failed.Count -gt 0 -and $proxySwitched -and -not $rollbackPerformed) {
        try { Restore-PreviousSlot }
        catch { $rollbackError = $_.Exception; Write-Host "Automatic rollback failed: $($rollbackError.Message)" }
    }

    $summary = @(
        '# Blue/Green Redeployment Verification'
        ''
        "- Run: $runId (attempt $runAttempt), target commit: ``$imageTag``"
        "- Before version: ``$versionBefore`` (image ``$imageBefore``)"
        "- After version observed: ``$versionAfter`` (image ``$imageAfter``)"
        "- Image digest changed: $([bool]($imageIdBefore -ne 'unknown' -and $imageIdAfter -ne 'unknown' -and $imageIdBefore -ne $imageIdAfter))"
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
    $zeroVerified = ($records.Count -gt 0 -and $failed.Count -eq 0 -and $versionBefore -ne $versionAfter -and $versionAfter -eq $deploymentVersion -and -not $deployError)
    $summary += ''
    $summary += "- Total requests: $($records.Count)"
    $summary += "- Total failures: $($failed.Count)"
    $successRate = 0
    if ($records.Count -gt 0) { $successRate = [Math]::Round(100 * $successful.Count / $records.Count, 2) }
    $summary += "- Overall HTTP 200 success rate: $successRate%"
    $summary += '- Probe cadence: approximately 100 ms plus HTTP request time; interruptions shorter than the sampling gap may not be observed.'
    $summary += "- Zero-downtime verification passed: **$([bool]$zeroVerified)** (every sampled request must return HTTP 200 and the app version must change)."
    if ($rollbackPerformed) { $summary += "- Automatic rollback restored version ``$versionBefore``; the prior app slot remains available." }
    if ($deployError) { $summary += "- Deployment error: $($deployError.Message)" }
    if ($rollbackError) { $summary += "- Rollback error: $($rollbackError.Message)" }
    if ($env:GITHUB_ACTIONS -eq 'true') {
        $summary += '- Request-level timestamps, HTTP codes, versions, and latency are attached as the `redeployment-http-probes` CSV artifact.'
    }
    else {
        $summary += "- Request-level CSV: ``$probeCsvPath``"
    }

    if ($summaryPath) {
        [System.IO.File]::AppendAllText($summaryPath, (($summary -join [Environment]::NewLine) + [Environment]::NewLine), [System.Text.UTF8Encoding]::new($false))
    }
    if ($env:GITHUB_OUTPUT) { Add-Content -LiteralPath $env:GITHUB_OUTPUT -Value "probe-csv=$probeCsvPath" }
    Write-Host ($summary -join [Environment]::NewLine)
}

if ($failed.Count -gt 0) {
    throw "Zero-downtime verification failed: $($failed.Count) HTTP probe(s) did not return 200."
}
if ($deployError) { throw $deployError }
if (-not $zeroVerified) { throw 'Zero-downtime verification did not meet all success conditions.' }
