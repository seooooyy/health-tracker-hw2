$ErrorActionPreference = 'Stop'

$proxyName = 'health-tracker-proxy'
$templatePath = Join-Path $PSScriptRoot '..\nginx\default.conf.template'
$tempRoot = if ($env:RUNNER_TEMP) { $env:RUNNER_TEMP } else { $env:TEMP }
$configPath = Join-Path $tempRoot 'health-tracker-rollback.conf'

function Invoke-Docker {
    param([Parameter(Mandatory = $true)][string[]]$Arguments)
    $result = & docker @Arguments
    $exitCode = $LASTEXITCODE
    if ($exitCode -ne 0) {
        throw "docker $($Arguments -join ' ') failed with exit code $exitCode. $($result -join ' ')"
    }
    return $result
}

$currentConfig = Invoke-Docker @('exec', $proxyName, 'cat', '/etc/nginx/conf.d/default.conf')
$configText = $currentConfig -join [Environment]::NewLine
if ($configText -notmatch 'server\s+(health-tracker-(blue|green)):8000') {
    throw 'Could not identify the active slot in the Nginx configuration.'
}
$activeSlot = $Matches[1]
$rollbackSlot = if ($activeSlot -eq 'health-tracker-blue') { 'health-tracker-green' } else { 'health-tracker-blue' }

$rollbackInspect = Invoke-Docker @('inspect', $rollbackSlot)
$rollbackContainer = (($rollbackInspect -join [Environment]::NewLine) | ConvertFrom-Json)[0]
$wasRunning = [bool]$rollbackContainer.State.Running
if (-not $wasRunning) { $null = Invoke-Docker @('start', $rollbackSlot) }

$python = "import urllib.request; print(urllib.request.urlopen('http://127.0.0.1:8000/health', timeout=2).read().decode())"
$health = $null
$healthReady = $false
for ($attempt = 1; $attempt -le 15; $attempt++) {
    try {
        $healthText = Invoke-Docker @('exec', $rollbackSlot, 'python', '-c', $python)
        $health = (($healthText -join [Environment]::NewLine) | ConvertFrom-Json)
        if ($health.status -eq 'ok') { $healthReady = $true; break }
    }
    catch { Start-Sleep -Milliseconds 300 }
}
if (-not $healthReady) { throw "Rollback slot $rollbackSlot did not pass its internal health check." }

$template = Get-Content -LiteralPath $templatePath -Raw
$newConfig = $template.Replace('__ACTIVE_SLOT__', $rollbackSlot)
[System.IO.File]::WriteAllText($configPath, $newConfig, [System.Text.Encoding]::ASCII)
$null = Invoke-Docker @('cp', $configPath, "${proxyName}:/etc/nginx/conf.d/default.conf")
try {
    $null = Invoke-Docker @('exec', $proxyName, 'nginx', '-t')
    $null = Invoke-Docker @('exec', $proxyName, 'nginx', '-s', 'reload')
    $expectedVersion = [string]$health.version
    $restored = $false
    for ($attempt = 1; $attempt -le 20; $attempt++) {
        try {
            $response = Invoke-WebRequest -Uri 'http://localhost:8001/health' -UseBasicParsing -TimeoutSec 3
            $payload = $response.Content | ConvertFrom-Json
            if ($response.StatusCode -eq 200 -and $payload.version -eq $expectedVersion) { $restored = $true; break }
        }
        catch { }
        Start-Sleep -Milliseconds 300
    }
    if (-not $restored) { throw "Public health endpoint did not return rollback version $expectedVersion." }
    $null = Invoke-Docker @('stop', $activeSlot)
    Write-Host "Traffic rolled back to $rollbackSlot (version $expectedVersion). Previous slot $activeSlot is stopped and retained."
}
catch {
    # Restore the proxy's prior route if the rollback slot or config cannot be verified.
    $oldConfigPath = Join-Path $tempRoot 'health-tracker-rollback-restore.conf'
    [System.IO.File]::WriteAllText($oldConfigPath, $configText, [System.Text.Encoding]::ASCII)
    $null = Invoke-Docker @('cp', $oldConfigPath, "${proxyName}:/etc/nginx/conf.d/default.conf")
    $null = Invoke-Docker @('exec', $proxyName, 'nginx', '-t')
    $null = Invoke-Docker @('exec', $proxyName, 'nginx', '-s', 'reload')
    if (-not $wasRunning) { $null = Invoke-Docker @('stop', $rollbackSlot) }
    throw
}
