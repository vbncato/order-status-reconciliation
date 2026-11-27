<#
.SYNOPSIS
  Builds and starts the whole stack and waits until the n8n webhook answers.
  Equivalent to:  docker compose up -d --build --wait
#>
[CmdletBinding()]
param()
$ErrorActionPreference = "Stop"
. (Join-Path $PSScriptRoot "docker.ps1")

Set-Location (Join-Path $PSScriptRoot "..")
Write-Host "Starting the stack (first run pulls images and builds the API image)..." -ForegroundColor Cyan
& docker compose up -d --build --wait --wait-timeout 300
if ($LASTEXITCODE -ne 0) {
    Write-Host "docker compose up failed. Logs: docker compose logs n8n-import n8n n8n-setup" -ForegroundColor Red
    exit $LASTEXITCODE
}
& docker compose ps -a --format "table {{.Service}}\t{{.State}}\t{{.Status}}"
Write-Host ""
Write-Host "Ready." -ForegroundColor Green
Write-Host "  Webhook      POST http://localhost:5678/webhook/order-status-events"
Write-Host "  n8n editor   http://localhost:5678   (demo login: operator@example.com / DemoOperator1)"
Write-Host "  Results API  http://localhost:8000/docs"
Write-Host "  Carrier sim  http://localhost:8001/docs"
Write-Host "Next: powershell -ExecutionPolicy Bypass -File .\scripts\demo.ps1"
