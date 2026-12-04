# Creates .env next to docker-compose.yml with two new random access keys.
# Run from the project folder:  powershell -ExecutionPolicy Bypass -File deploy\init-env.ps1
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent (Split-Path -Parent $MyInvocation.MyCommand.Path)
$envFile = Join-Path $root '.env'
if (Test-Path $envFile) {
    throw ".env already exists. To make a new key, run deploy\new-key.ps1 and paste it into .env yourself."
}

function New-Key {
    $bytes = New-Object byte[] 32
    $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
    $rng.GetBytes($bytes)
    $rng.Dispose()
    [Convert]::ToBase64String($bytes).TrimEnd('=').Replace('+', '-').Replace('/', '_')
}

$device = New-Key
$supervisor = New-Key
(Get-Content (Join-Path $root '.env.example') -Raw) `
    -replace '(?m)^DEVICE_KEY=.*$', "DEVICE_KEY=$device" `
    -replace '(?m)^SUPERVISOR_KEY=.*$', "SUPERVISOR_KEY=$supervisor" |
    Set-Content -Path $envFile -Encoding ascii -NoNewline

Write-Host "Created $envFile"
Write-Host ''
Write-Host "Device key (enter it in the app: Settings > Access key):"
Write-Host "  $device"
Write-Host ''
Write-Host 'Supervisor key is in .env (SUPERVISOR_KEY). Keep it to supervisors.'
Write-Host 'Next: put your Cloudflare tunnel token in .env (CLOUDFLARE_TUNNEL_TOKEN).'
