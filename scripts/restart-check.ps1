<#
.SYNOPSIS
  Restart scenario: results stored by a demo run survive `docker compose restart` and
  `docker compose down` + `up` (volumes kept); replaying the events afterwards creates no duplicates.

.EXAMPLE
  powershell -ExecutionPolicy Bypass -File .\scripts\restart-check.ps1            # uses the last demo run
  powershell -ExecutionPolicy Bypass -File .\scripts\restart-check.ps1 -RunId 20261126-120000
#>
[CmdletBinding()]
param(
    [string]$RunId,
    [string]$N8nUrl = "http://localhost:5678",
    [string]$ResultsUrl = "http://localhost:8000"
)
$ErrorActionPreference = "Stop"
. (Join-Path $PSScriptRoot "docker.ps1")
Set-Location (Join-Path $PSScriptRoot "..")
Add-Type -AssemblyName System.Net.Http
$client = New-Object System.Net.Http.HttpClient
$client.Timeout = [TimeSpan]::FromSeconds(30)

if (-not $RunId) {
    $f = "artifacts\demo-runs\last-run-id.txt"
    if (-not (Test-Path $f)) { Write-Host "No demo run found. Run scripts\demo.ps1 first." -ForegroundColor Red; exit 2 }
    $RunId = (Get-Content $f -TotalCount 1).Trim()
}

function Invoke-Http([string]$Method, [string]$Url, [string]$Json) {
    $req = New-Object System.Net.Http.HttpRequestMessage([System.Net.Http.HttpMethod]::new($Method), $Url)
    if (-not [string]::IsNullOrEmpty($Json)) { $req.Content = New-Object System.Net.Http.StringContent($Json, [Text.Encoding]::UTF8, "application/json") }
    $resp = $client.SendAsync($req).GetAwaiter().GetResult()
    $raw = $resp.Content.ReadAsStringAsync().GetAwaiter().GetResult()
    [pscustomobject]@{ Status = [int]$resp.StatusCode; Body = ($raw | ConvertFrom-Json) }
}
$failures = 0
function Assert-That([string]$Name, [bool]$Ok, [string]$Detail = "") {
    if ($Ok) { Write-Host "  [PASS] $Name $Detail" -ForegroundColor Green } else { Write-Host "  [FAIL] $Name $Detail" -ForegroundColor Red; $script:failures++ }
}

# Events from the demo run: 02 = MISMATCH with alert, 04 = MATCH after a timeout.
$events = @(
    [ordered]@{ event_id = "evt-$RunId-02"; order_id = "ORD-$RunId-02"; tracking_id = "TRK-002"; store_status = "shipped" },
    [ordered]@{ event_id = "evt-$RunId-04"; order_id = "ORD-$RunId-04"; tracking_id = "TRK-004"; store_status = "shipped" }
)

Write-Host "Restart check for demo run $RunId" -ForegroundColor Cyan
$before = @{}
foreach ($e in $events) {
    $s = (Invoke-Http "GET" "$ResultsUrl/api/events/$($e.event_id)").Body
    $before[$e.event_id] = $s
    Write-Host ("  before: {0} outcome={1} reconciliation_id={2} alert_id={3}" -f $e.event_id, $s.reconciliation.outcome, $s.reconciliation.reconciliation_id, $s.reconciliation.alert.alert_id)
}
if (-not $before[$events[0].event_id].reconciliation) { Write-Host "Run $RunId has no stored results." -ForegroundColor Red; exit 2 }

function Test-AfterRestart([string]$Label) {
    foreach ($e in $events) {
        $id = $e.event_id
        $s = (Invoke-Http "GET" "$ResultsUrl/api/events/$id").Body
        Assert-That "[$Label] $id still stored" ($s.reconciliation.reconciliation_id -eq $before[$id].reconciliation.reconciliation_id -and $s.reconciliation.outcome -eq $before[$id].reconciliation.outcome) "(reconciliation_id=$($s.reconciliation.reconciliation_id), $($s.reconciliation.outcome))"
        $r = Invoke-Http "POST" "$N8nUrl/webhook/order-status-events" ($e | ConvertTo-Json -Compress)
        Write-Host ("  replay {0}: HTTP {1} {2}" -f $id, $r.Status, $r.Body.outcome)
        Assert-That "[$Label] $id replay -> DUPLICATE" ($r.Status -eq 200 -and $r.Body.outcome -eq "DUPLICATE")
        $s2 = (Invoke-Http "GET" "$ResultsUrl/api/events/$id").Body
        Assert-That "[$Label] $id counts unchanged" ($s2.counts.reconciliations -eq 1 -and $s2.counts.alerts -eq $before[$id].counts.alerts) "(reconciliations=$($s2.counts.reconciliations) alerts=$($s2.counts.alerts))"
    }
}

function Wait-Stack {
    Write-Host "  docker compose up -d --wait" -ForegroundColor Yellow
    & docker compose up -d --wait --wait-timeout 300
    if ($LASTEXITCODE -ne 0) { Write-Host "Stack did not become healthy" -ForegroundColor Red; exit 1 }
}

Write-Host "  [1/2] docker compose restart   (same containers)" -ForegroundColor Yellow
& docker compose restart
if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
Wait-Stack
Test-AfterRestart "restart"

Write-Host "  [2/2] docker compose down      (containers removed, volumes kept)" -ForegroundColor Yellow
& docker compose down
if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
Wait-Stack
Test-AfterRestart "down/up"

if ($failures -gt 0) { Write-Host "Restart check FAILED ($failures)" -ForegroundColor Red; exit 1 }
Write-Host "Restart check passed." -ForegroundColor Green
exit 0
