# Starts the local OCR service on http://127.0.0.1:5100 (this PC only: the gateway calls it locally).
# Use the faster, less accurate model with:  $env:GRN_OCR_MODEL = 'mobile'; .\run.ps1
Set-Location (Split-Path -Parent $MyInvocation.MyCommand.Path)
if (-not (Test-Path .\.venv\Scripts\python.exe)) {
    throw 'Run .\setup.ps1 first.'
}
& .\.venv\Scripts\python.exe -m uvicorn app:app --host 127.0.0.1 --port 5100
