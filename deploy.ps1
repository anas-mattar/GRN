# One command to deploy the GRN receiving system on Docker Desktop (Windows PowerShell 5.1 or PowerShell 7).
#
#   .\deploy.ps1                  build and start; asks for the Cloudflare tunnel token the first time
#   .\deploy.ps1 -Token <token>   same, with the token given here (saved in .env)
#   .\deploy.ps1 -Quick           temporary https://<random>.trycloudflare.com address, no Cloudflare account
#   .\deploy.ps1 -Local           no tunnel: http://localhost:5090 on this PC only
#   .\deploy.ps1 -NoBuild         start without rebuilding the images (faster when the code has not changed)
#
# If Windows blocks the script:  powershell -ExecutionPolicy Bypass -File .\deploy.ps1
# Safe to run again: existing keys and token in .env are kept; containers are updated in place.
param(
    [string]$Token = '',
    [switch]$Quick,
    [switch]$Local,
    [switch]$NoBuild
)
$ErrorActionPreference = 'Stop'
Set-Location -LiteralPath $PSScriptRoot

function Say([string]$text) { Write-Host ''; Write-Host $text -ForegroundColor Cyan }
function Fail([string]$text) { Write-Host ''; Write-Host "Error: $text" -ForegroundColor Red; exit 1 }

# docker writes progress to stderr; run it without turning that into PowerShell errors.
function Docker-Run([string[]]$arguments, [switch]$Quiet) {
    $previous = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        if ($Quiet) { & docker @arguments *> $null } else { & docker @arguments 2>&1 | ForEach-Object { "$_" } | Out-Host }
        return $LASTEXITCODE
    } finally { $ErrorActionPreference = $previous }
}
function Docker-Output([string[]]$arguments) {
    $previous = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try { return (& docker @arguments 2>&1 | ForEach-Object { "$_" }) -join "`n" }
    finally { $ErrorActionPreference = $previous }
}

# --- 1. Docker ---------------------------------------------------------------
if (-not (Get-Command docker -ErrorAction SilentlyContinue)) {
    Fail 'Docker is not installed. Install Docker Desktop: https://www.docker.com/products/docker-desktop/'
}
if ((Docker-Run @('info') -Quiet) -ne 0) {
    Fail "Docker is not running. Start Docker Desktop, wait until it says 'Engine running', then run this again."
}
if ((Docker-Run @('compose', 'version') -Quiet) -ne 0) { Fail "'docker compose' is missing. Update Docker Desktop." }

# --- 2. .env with access keys ---------------------------------------------------
$envFile = Join-Path $PSScriptRoot '.env'

function New-Key {
    $bytes = New-Object byte[] 32
    $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
    $rng.GetBytes($bytes)
    $rng.Dispose()
    [Convert]::ToBase64String($bytes).TrimEnd('=').Replace('+', '-').Replace('/', '_')
}
function Get-EnvValue([string]$name) {
    foreach ($line in [IO.File]::ReadAllLines($envFile)) {
        if ($line.StartsWith("$name=")) { return $line.Substring($name.Length + 1).Trim() }
    }
    return ''
}
function Set-EnvValue([string]$name, [string]$value) {
    $lines = [Collections.Generic.List[string]]([IO.File]::ReadAllLines($envFile))
    $found = $false
    for ($i = 0; $i -lt $lines.Count; $i++) {
        if ($lines[$i].StartsWith("$name=")) { $lines[$i] = "$name=$value"; $found = $true }
    }
    if (-not $found) { $lines.Add("$name=$value") }
    # No BOM and LF endings, so docker compose reads it exactly as written.
    [IO.File]::WriteAllText($envFile, (($lines -join "`n") + "`n"), (New-Object Text.UTF8Encoding $false))
}
function Test-Token([string]$value) { return $value -match '^[A-Za-z0-9+/=_.-]+$' }

if (-not (Test-Path $envFile)) {
    Copy-Item (Join-Path $PSScriptRoot '.env.example') $envFile
    Say 'Created .env with new access keys'
}
if (-not (Get-EnvValue 'DEVICE_KEY')) { Set-EnvValue 'DEVICE_KEY' (New-Key) }
if (-not (Get-EnvValue 'SUPERVISOR_KEY')) { Set-EnvValue 'SUPERVISOR_KEY' (New-Key) }

# --- 3. Tunnel -------------------------------------------------------------------
$mode = ''
if ($Token) {
    if (-not (Test-Token $Token)) { Fail 'That does not look like a tunnel token.' }
    Set-EnvValue 'CLOUDFLARE_TUNNEL_TOKEN' $Token
    $mode = 'tunnel'
}
if ($Quick) { $mode = 'quick' }
if ($Local) { $mode = 'local' }
if (-not $mode) {
    if (Get-EnvValue 'CLOUDFLARE_TUNNEL_TOKEN') {
        $mode = 'tunnel'
    } else {
        Write-Host ''
        Write-Host 'Cloudflare tunnel token (Cloudflare > Networking > Tunnels > your tunnel).'
        $entered = Read-Host 'Paste it and press Enter, or just press Enter for a temporary trycloudflare.com address'
        $entered = "$entered".Trim()
        if ($entered) {
            if (-not (Test-Token $entered)) { Fail 'That does not look like a tunnel token.' }
            Set-EnvValue 'CLOUDFLARE_TUNNEL_TOKEN' $entered
            $mode = 'tunnel'
        } else {
            $mode = 'quick'
        }
    }
}

switch ($mode) {
    'tunnel' { $profileArgs = @('--profile', 'tunnel'); $stopOther = @('cloudflared-quick') }
    'quick' { $profileArgs = @('--profile', 'quick-tunnel'); $stopOther = @('cloudflared') }
    'local' { $profileArgs = @(); $stopOther = @('cloudflared', 'cloudflared-quick') }
}

# --- 4. Build and start -----------------------------------------------------------
Say 'Building and starting (the first build takes 10-20 minutes and downloads about 3 GB)...'
# Stop a tunnel left over from another mode.
[void](Docker-Run (@('compose', '--profile', 'tunnel', '--profile', 'quick-tunnel', 'rm', '-sf') + $stopOther) -Quiet)
$upArgs = @('compose') + $profileArgs + @('up', '-d')
if (-not $NoBuild) { $upArgs += '--build' }
$code = Docker-Run $upArgs
if ($code -ne 0) { Fail 'docker compose up failed. See the messages above.' }

Say 'Waiting for the server...'
$up = $false
for ($i = 0; $i -lt 90; $i++) {
    try {
        Invoke-WebRequest -Uri 'http://localhost:5090/' -UseBasicParsing -TimeoutSec 3 | Out-Null
        $up = $true
        break
    } catch { Start-Sleep -Seconds 2 }
}
if (-not $up) {
    [void](Docker-Run @('compose', 'logs', '--tail', '40', 'gateway', 'ocr'))
    Fail 'The server did not start. See the logs above.'
}
Write-Host 'Server is up.'

$address = 'http://localhost:5090 (this PC only)'
if ($mode -eq 'quick') {
    $url = ''
    for ($i = 0; $i -lt 30 -and -not $url; $i++) {
        $logs = Docker-Output @('compose', '--profile', 'quick-tunnel', 'logs', 'cloudflared-quick')
        # The tunnel's own address; api.trycloudflare.com only appears in error messages.
        $found = @([regex]::Matches($logs, 'https://[a-z0-9-]+\.trycloudflare\.com') |
            ForEach-Object { $_.Value } | Where-Object { -not $_.StartsWith('https://api.') })
        if ($found.Count -gt 0) { $url = $found[$found.Count - 1] } else { Start-Sleep -Seconds 2 }
    }
    if (-not $url) { Fail 'No trycloudflare.com address yet. Check: docker compose --profile quick-tunnel logs cloudflared-quick' }
    $address = "$url (temporary: changes on every restart)"
} elseif ($mode -eq 'tunnel') {
    Start-Sleep -Seconds 3
    $logs = Docker-Output @('compose', '--profile', 'tunnel', 'logs', 'cloudflared')
    if ($logs -match 'Registered tunnel connection') {
        $address = 'the hostname you set in Cloudflare for this tunnel (service http://gateway:8080)'
    } else {
        [void](Docker-Run @('compose', '--profile', 'tunnel', 'logs', '--tail', '20', 'cloudflared'))
        Fail 'The tunnel did not connect. Check the token in .env (CLOUDFLARE_TUNNEL_TOKEN) and the logs above.'
    }
}

# --- 5. Summary ---------------------------------------------------------------------
Say 'Done'
Write-Host "Server address for the phones: $address"
Write-Host "Access key for the phones:     $(Get-EnvValue 'DEVICE_KEY')"
Write-Host 'Supervisor key:                in .env (SUPERVISOR_KEY): keep it to supervisors'
Write-Host ''
Write-Host 'Status:   docker compose ps'
Write-Host 'Logs:     docker compose logs -f gateway'
Write-Host 'Stop:     docker compose --profile tunnel --profile quick-tunnel down   (data is kept)'
