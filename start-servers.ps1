# Starts the local OCR service (port 5100, if set up), the mock inventory API (port 5080) and the
# gateway (port 5090), each in its own window,
# and prints the address to enter in the phone app.
#
# Run from PowerShell in this folder:
#   powershell -ExecutionPolicy Bypass -File .\start-servers.ps1
#
# The phone must reach the gateway through Windows Firewall. Once, in PowerShell opened "as Administrator":
#   New-NetFirewallRule -DisplayName "GRN Gateway" -Direction Inbound -Protocol TCP -LocalPort 5090 -Action Allow
# (Port 5080 does not need opening: only the gateway talks to the mock API, on this PC.)

$root = Split-Path -Parent $MyInvocation.MyCommand.Path

# Local OCR service (photos stay on this PC). Skipped until ocr-service\setup.ps1 has been run once;
# without it the gateway reads the text sent by the phone instead.
if (Test-Path "$root\ocr-service\.venv\Scripts\python.exe") {
    Start-Process powershell -ArgumentList '-NoExit', '-Command', "& '$root\ocr-service\run.ps1'"
} else {
    Write-Host "Local OCR service not set up (run ocr-service\setup.ps1 once): the gateway will use the phone's text."
}
Start-Process powershell -ArgumentList '-NoExit', '-Command', "Set-Location '$root\src\Grn.MockApi'; dotnet run"
Start-Process powershell -ArgumentList '-NoExit', '-Command', "Set-Location '$root\src\Grn.Gateway'; dotnet run"

$ips = Get-NetIPAddress -AddressFamily IPv4 |
    Where-Object { $_.IPAddress -notlike '127.*' -and $_.IPAddress -notlike '169.254.*' } |
    Select-Object -ExpandProperty IPAddress

Write-Host ""
Write-Host "Local OCR service:  http://127.0.0.1:5100 (this PC only)"
Write-Host "Mock inventory API: http://localhost:5080"
Write-Host "Gateway:            http://localhost:5090"
Write-Host ""
Write-Host "In the phone app settings, use this PC's Wi-Fi address:"
foreach ($ip in $ips) { Write-Host "  http://${ip}:5090" }
