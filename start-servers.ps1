# Starts the mock inventory API (port 5080) and the gateway (port 5090), each in its own window,
# and prints the address to enter in the phone app.
#
# Run from PowerShell in this folder:
#   powershell -ExecutionPolicy Bypass -File .\start-servers.ps1
#
# The phone must reach the gateway through Windows Firewall. Once, in PowerShell opened "as Administrator":
#   New-NetFirewallRule -DisplayName "GRN Gateway" -Direction Inbound -Protocol TCP -LocalPort 5090 -Action Allow
# (Port 5080 does not need opening: only the gateway talks to the mock API, on this PC.)

$root = Split-Path -Parent $MyInvocation.MyCommand.Path

Start-Process powershell -ArgumentList '-NoExit', '-Command', "Set-Location '$root\src\Grn.MockApi'; dotnet run"
Start-Process powershell -ArgumentList '-NoExit', '-Command', "Set-Location '$root\src\Grn.Gateway'; dotnet run"

$ips = Get-NetIPAddress -AddressFamily IPv4 |
    Where-Object { $_.IPAddress -notlike '127.*' -and $_.IPAddress -notlike '169.254.*' } |
    Select-Object -ExpandProperty IPAddress

Write-Host ""
Write-Host "Mock inventory API: http://localhost:5080"
Write-Host "Gateway:            http://localhost:5090"
Write-Host ""
Write-Host "In the phone app settings, use this PC's Wi-Fi address:"
foreach ($ip in $ips) { Write-Host "  http://${ip}:5090" }
