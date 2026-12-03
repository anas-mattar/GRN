# One-time setup of the local OCR service on Windows.
# Needs 64-bit Python 3.10, 3.11, 3.12 or 3.13 (https://www.python.org/downloads/windows/).
# Run in this folder:  powershell -ExecutionPolicy Bypass -File .\setup.ps1
$ErrorActionPreference = 'Stop'
Set-Location (Split-Path -Parent $MyInvocation.MyCommand.Path)

$python = $null
foreach ($v in '3.13', '3.12', '3.11', '3.10') {
    if (Get-Command py -ErrorAction SilentlyContinue) {
        & py "-$v" -c "import sys" 2>$null
        if ($LASTEXITCODE -eq 0) { $python = @('py', "-$v"); break }
    }
}
if (-not $python) {
    if (-not (Get-Command python -ErrorAction SilentlyContinue)) {
        throw 'Python 3.10 to 3.13 (64-bit) is required: https://www.python.org/downloads/windows/'
    }
    $python = @('python')
}

Write-Host "Creating .venv with: $($python -join ' ')"
$exe = $python[0]
$extra = @($python | Select-Object -Skip 1)
& $exe @extra -m venv .venv
& .\.venv\Scripts\python.exe -m pip install --upgrade pip
& .\.venv\Scripts\python.exe -m pip install -r requirements.txt

Write-Host 'Downloading the OCR models (about 100-200 MB, once)...'
& .\.venv\Scripts\python.exe app.py --download

Write-Host ''
Write-Host 'Done. Start it with .\run.ps1 (or ..\start-servers.ps1 starts everything).'
