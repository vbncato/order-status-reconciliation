<#
.SYNOPSIS
  Replays every reconciliation scenario against the real n8n webhook and checks the results
  in PostgreSQL through the results API. Exit code 0 = all checks passed.

.DESCRIPTION
  Each run uses fresh IDs (evt-<RunId>-NN), so the demo can be repeated without wiping the
  database; earlier runs stay in the database. A JSON report is written to artifacts/demo-runs/.
  Tested with Windows PowerShell 5.1.

.EXAMPLE
  powershell -ExecutionPolicy Bypass -File .\scripts\demo.ps1
#>
[CmdletBinding()]
param(
    [string]$N8nUrl = "http://localhost:5678",
    [string]$ResultsUrl = "http://localhost:8000",
    [string]$CarrierUrl = "http://localhost:8001",
    [string]$RunId = (Get-Date -Format "yyyyMMdd-HHmmss")
)

$ErrorActionPreference = "Stop"
Add-Type -AssemblyName System.Net.Http
$Webhook = "$N8nUrl/webhook/order-status-events"
$client = New-Object System.Net.Http.HttpClient
$client.Timeout = [TimeSpan]::FromSeconds(30)
$script:checks = New-Object System.Collections.ArrayList
$script:currentScenario = ""

# ---------------------------------------------------------------- helpers
function ConvertTo-Response($task, $sw) {
    $resp = $task.GetAwaiter().GetResult()
    $raw = $resp.Content.ReadAsStringAsync().GetAwaiter().GetResult()
    $body = $null
    try { $body = $raw | ConvertFrom-Json } catch { $body = $null }
    [pscustomobject]@{ Status = [int]$resp.StatusCode; Body = $body; Raw = $raw; Ms = $sw.ElapsedMilliseconds }
}

function Start-Request([string]$Method, [string]$Url, [string]$Json) {
    $req = New-Object System.Net.Http.HttpRequestMessage([System.Net.Http.HttpMethod]::new($Method), $Url)
    # Note: a [string] parameter turns $null into "", so test for empty, not for $null.
    if (-not [string]::IsNullOrEmpty($Json)) {
        $req.Content = New-Object System.Net.Http.StringContent($Json, [Text.Encoding]::UTF8, "application/json")
    }
    return $client.SendAsync($req)
}

function Invoke-Http([string]$Method, [string]$Url, [string]$Json = $null) {
    $sw = [Diagnostics.Stopwatch]::StartNew()
    ConvertTo-Response (Start-Request $Method $Url $Json) $sw
}

function ConvertTo-EventJson($evt) { ($evt | ConvertTo-Json -Compress) }
function Send-Event($evt) { Invoke-Http "POST" $Webhook (ConvertTo-EventJson $evt) }
function Get-Stored([string]$EventId) { (Invoke-Http "GET" "$ResultsUrl/api/events/$EventId").Body }
function Get-CarrierCount([string]$TrackingId) { [int](Invoke-Http "GET" "$CarrierUrl/admin/requests/$TrackingId").Body.count }
function Get-CarrierTotal { [int](Invoke-Http "GET" "$CarrierUrl/admin/requests").Body.total }

function New-Event([string]$n, [string]$tracking, [string]$status) {
    [ordered]@{
        event_id     = "evt-$RunId-$n"
        order_id     = "ORD-$RunId-$n"
        tracking_id  = $tracking
        store_status = $status
    }
}

function Write-Scenario([string]$Title, [string]$Text) {
    $script:currentScenario = $Title
    Write-Host ""
    Write-Host ("=" * 78) -ForegroundColor DarkGray
    Write-Host " $Title" -ForegroundColor Cyan
    if ($Text) { Write-Host " $Text" -ForegroundColor DarkGray }
    Write-Host ("=" * 78) -ForegroundColor DarkGray
}

function Write-Response([string]$Label, $r) {
    $outcome = if ($r.Body) { $r.Body.outcome } else { "-" }
    $msg = if ($r.Body -and $r.Body.message) { $r.Body.message } elseif ($r.Body -and $r.Body.hint) { "$($r.Body.message): $($r.Body.hint)" } else { $r.Raw }
    Write-Host ("  {0,-26} HTTP {1}  {2,-16} {3,5} ms" -f $Label, $r.Status, $outcome, $r.Ms) -ForegroundColor White
    Write-Host ("  {0,-26} {1}" -f "", $msg) -ForegroundColor DarkGray
    if ($r.Body -and $r.Body.error -and $r.Body.error.detail) {
        Write-Host ("  {0,-26} detail: {1}" -f "", $r.Body.error.detail) -ForegroundColor DarkGray
    }
}

function Assert-That([string]$Name, [bool]$Condition, [string]$Detail = "") {
    $null = $script:checks.Add([pscustomobject]@{ Scenario = $script:currentScenario; Check = $Name; Passed = $Condition; Detail = $Detail })
    if ($Condition) { Write-Host "  [PASS] $Name $Detail" -ForegroundColor Green }
    else { Write-Host "  [FAIL] $Name $Detail" -ForegroundColor Red }
}

function Write-Counts([string]$EventId) {
    $s = Get-Stored $EventId
    Write-Host ("  DB for {0}: reconciliations={1} alerts={2} carrier_failures={3}" -f $EventId, $s.counts.reconciliations, $s.counts.alerts, $s.counts.carrier_failures) -ForegroundColor Yellow
    return $s
}

# ---------------------------------------------------------------- preflight
Write-Host "Order Status Reconciliation demo - run id $RunId" -ForegroundColor Cyan
Write-Host "Webhook: $Webhook"
foreach ($u in @("$ResultsUrl/health", "$CarrierUrl/health")) {
    try { $h = Invoke-Http "GET" $u } catch { $h = $null }
    if (-not $h -or $h.Status -ne 200) { Write-Host "Service not ready: $u. Run 'docker compose up -d --build --wait' first." -ForegroundColor Red; exit 2 }
}
# Make sure no fault is left over from an interrupted run.
$null = Invoke-Http "DELETE" "$CarrierUrl/admin/faults/TRK-004"

# ---------------------------------------------------------------- 1. MATCH
Write-Scenario "1. MATCH" "Store says shipped, carrier says IN_TRANSIT (-> shipped). Result stored, no alert."
$e1 = New-Event "01" "TRK-001" "shipped"
$r = Send-Event $e1; Write-Response "first delivery" $r
Assert-That "HTTP 200 + outcome MATCH" ($r.Status -eq 200 -and $r.Body.outcome -eq "MATCH")
$s = Write-Counts $e1.event_id
Assert-That "1 result stored, 0 alerts" ($s.counts.reconciliations -eq 1 -and $s.counts.alerts -eq 0)

# ---------------------------------------------------------------- 2. MISMATCH
Write-Scenario "2. MISMATCH" "Store says shipped, carrier says DELIVERED. Result + operator alert stored atomically."
$e2 = New-Event "02" "TRK-002" "shipped"
$r = Send-Event $e2; Write-Response "first delivery" $r
Assert-That "HTTP 200 + outcome MISMATCH" ($r.Status -eq 200 -and $r.Body.outcome -eq "MISMATCH")
$s = Write-Counts $e2.event_id
$alert = $s.reconciliation.alert
Assert-That "1 result, 1 alert" ($s.counts.reconciliations -eq 1 -and $s.counts.alerts -eq 1)
Assert-That "alert shows event_id, order_id, both statuses, time" ($alert.event_id -eq $e2.event_id -and $alert.order_id -eq $e2.order_id -and $alert.store_status -eq "shipped" -and $alert.carrier_status -eq "delivered" -and $alert.created_at) "(alert #$($alert.alert_id): $($alert.message))"
$originalAlertId = $alert.alert_id
$originalRecId = $s.reconciliation.reconciliation_id

# ---------------------------------------------------------------- 3. DUPLICATE (sequential)
Write-Scenario "3. DUPLICATE (sequential)" "Same event delivered again. Original result returned, carrier not asked again, no second alert."
$before = Get-CarrierCount "TRK-002"
$r = Send-Event $e2; Write-Response "second delivery" $r
$after = Get-CarrierCount "TRK-002"
Assert-That "HTTP 200 + outcome DUPLICATE" ($r.Status -eq 200 -and $r.Body.outcome -eq "DUPLICATE")
Assert-That "response carries the original alert" ($r.Body.result.alert.alert_id -eq $originalAlertId) "(alert #$($r.Body.result.alert.alert_id))"
Assert-That "carrier not called for the duplicate" ($after -eq $before) "(TRK-002 lookups $before -> $after)"
$s = Write-Counts $e2.event_id
Assert-That "still exactly 1 alert for the event" ($s.counts.alerts -eq 1 -and $s.counts.reconciliations -eq 1)

# ---------------------------------------------------------------- 4. DUPLICATE (parallel)
Write-Scenario "4. DUPLICATE (parallel)" "Two copies of one event at the same time. TRK-003 answers after 1.5 s so both pass the pre-check."
$e4 = New-Event "03" "TRK-003" "processing"
$json4 = ConvertTo-EventJson $e4
$before = Get-CarrierCount "TRK-003"
$sw = [Diagnostics.Stopwatch]::StartNew()
$t1 = Start-Request "POST" $Webhook $json4
$t2 = Start-Request "POST" $Webhook $json4
[System.Threading.Tasks.Task]::WaitAll(@($t1, $t2))
$p1 = ConvertTo-Response $t1 $sw; $p2 = ConvertTo-Response $t2 $sw
Write-Response "copy A" $p1; Write-Response "copy B" $p2
$after = Get-CarrierCount "TRK-003"
$outs = @($p1.Body.outcome, $p2.Body.outcome) | Sort-Object
Assert-That "both HTTP 200: one MISMATCH, one DUPLICATE" ($p1.Status -eq 200 -and $p2.Status -eq 200 -and ($outs -join ",") -eq "DUPLICATE,MISMATCH") "($($outs -join ' + '))"
Write-Host "  carrier lookups for TRK-003: $before -> $after (2 = both copies raced past the pre-check)" -ForegroundColor Yellow
$s = Write-Counts $e4.event_id
Assert-That "exactly 1 result and 1 alert in PostgreSQL" ($s.counts.reconciliations -eq 1 -and $s.counts.alerts -eq 1)
Assert-That "both responses point at the same alert" ($p1.Body.result.alert.alert_id -eq $p2.Body.result.alert.alert_id) "(alert #$($p1.Body.result.alert.alert_id))"

# ---------------------------------------------------------------- 5. CONFLICT
Write-Scenario "5. CONFLICT" "Same event_id as scenario 2 but store_status=delivered. 409, original result untouched."
$e5 = New-Event "02" "TRK-002" "delivered"
$r = Send-Event $e5; Write-Response "conflicting payload" $r
Assert-That "HTTP 409 + outcome CONFLICT" ($r.Status -eq 409 -and $r.Body.outcome -eq "CONFLICT") "(conflicting: $($r.Body.conflicting_fields -join ', '))"
$s = Write-Counts $e2.event_id
Assert-That "original result kept (store_status shipped, same ids)" ($s.reconciliation.store_status.raw -eq "shipped" -and $s.reconciliation.reconciliation_id -eq $originalRecId -and $s.reconciliation.alert.alert_id -eq $originalAlertId)
Assert-That "still 1 result and 1 alert" ($s.counts.reconciliations -eq 1 -and $s.counts.alerts -eq 1)

# ---------------------------------------------------------------- 6. INVALID_EVENT
Write-Scenario "6. INVALID_EVENT" "Bad requests get 4xx. The carrier request counter must not move."
$invTracking = "TRK-INV-$RunId"
$totalBefore = Get-CarrierTotal
$bad1 = [ordered]@{ event_id = "evt-$RunId-90"; order_id = "ORD-$RunId-90"; tracking_id = $invTracking; store_status = "teleported" }
$r1 = Send-Event $bad1; Write-Response "unknown store_status" $r1
$bad2 = [ordered]@{ event_id = "evt-$RunId-91"; tracking_id = $invTracking }
$r2 = Send-Event $bad2; Write-Response "missing fields" $r2
$r3 = Invoke-Http "POST" $Webhook ('{"event_id": "evt-' + $RunId + '-92", "order_id": ')
Write-Response "malformed JSON" $r3
$totalAfter = Get-CarrierTotal
Assert-That "unknown status -> 400 INVALID_EVENT" ($r1.Status -eq 400 -and $r1.Body.outcome -eq "INVALID_EVENT")
Assert-That "missing fields -> 400 INVALID_EVENT" ($r2.Status -eq 400 -and $r2.Body.outcome -eq "INVALID_EVENT") "($($r2.Body.errors -join '; '))"
Assert-That "malformed JSON -> 4xx (rejected by n8n body parser)" ($r3.Status -ge 400 -and $r3.Status -lt 500) "(HTTP $($r3.Status))"
Assert-That "carrier not called" ((Get-CarrierCount $invTracking) -eq 0 -and $totalAfter -eq $totalBefore) "(carrier total $totalBefore -> $totalAfter, $invTracking = 0)"
$s90 = Get-Stored "evt-$RunId-90"
Assert-That "nothing stored for the invalid event" ($s90.counts.reconciliations -eq 0 -and $s90.counts.alerts -eq 0)

# ---------------------------------------------------------------- 7. CARRIER_TIMEOUT + recovery
Write-Scenario "7. CARRIER_TIMEOUT -> recovery" "Inject a hang on TRK-004 (n8n timeout 3000 ms), then clear it and re-deliver the same event."
$e7 = New-Event "04" "TRK-004" "shipped"
$null = Invoke-Http "PUT" "$CarrierUrl/admin/faults/TRK-004" '{"mode":"timeout"}'
Write-Host "  fault injected: TRK-004 -> timeout" -ForegroundColor Yellow
$r = Send-Event $e7; Write-Response "carrier hangs" $r
Assert-That "HTTP 504 + outcome CARRIER_TIMEOUT, retryable" ($r.Status -eq 504 -and $r.Body.outcome -eq "CARRIER_TIMEOUT" -and $r.Body.retryable -eq $true)
$s = Write-Counts $e7.event_id
Assert-That "no result, no alert, failure logged" ($s.counts.reconciliations -eq 0 -and $s.counts.alerts -eq 0 -and $s.counts.carrier_failures -eq 1)
$null = Invoke-Http "DELETE" "$CarrierUrl/admin/faults/TRK-004"
Write-Host "  fault cleared: carrier recovered" -ForegroundColor Yellow
$r = Send-Event $e7; Write-Response "same event re-delivered" $r
Assert-That "same event_id now HTTP 200 MATCH" ($r.Status -eq 200 -and $r.Body.outcome -eq "MATCH")
$s = Write-Counts $e7.event_id
Assert-That "1 result, 0 alerts, failure history kept" ($s.counts.reconciliations -eq 1 -and $s.counts.alerts -eq 0 -and $s.counts.carrier_failures -eq 1)

# ---------------------------------------------------------------- 8. CARRIER_ERROR
Write-Scenario "8. CARRIER_ERROR" "Carrier answers 500, HTML instead of JSON, or an unknown status. 502, no alert, still retryable."
$cases = @(
    @{ n = "05"; trk = "TRK-005"; label = "HTTP 500 from carrier" },
    @{ n = "06"; trk = "TRK-006"; label = "HTML body (not JSON)" },
    @{ n = "07"; trk = "TRK-007"; label = "unknown carrier status" }
)
foreach ($c in $cases) {
    $ev = New-Event $c.n $c.trk "shipped"
    $r = Send-Event $ev; Write-Response $c.label $r
    $s = Get-Stored $ev.event_id
    Assert-That "$($c.label) -> 502 CARRIER_ERROR, no result/alert" ($r.Status -eq 502 -and $r.Body.outcome -eq "CARRIER_ERROR" -and $s.counts.reconciliations -eq 0 -and $s.counts.alerts -eq 0)
}
$ev = New-Event "05" "TRK-005" "shipped"
$r = Send-Event $ev; Write-Response "re-delivery of evt-05" $r
Assert-That "re-delivery is processed again (not DUPLICATE)" ($r.Status -eq 502 -and $r.Body.outcome -eq "CARRIER_ERROR")

# ---------------------------------------------------------------- operator view
Write-Scenario "Operator view" "GET $ResultsUrl/api/alerts?event_prefix=evt-$RunId"
$alerts = (Invoke-Http "GET" "$ResultsUrl/api/alerts?event_prefix=evt-$RunId").Body
$alerts.alerts | Select-Object alert_id, event_id, order_id, store_status, carrier_status, created_at | Format-Table -AutoSize | Out-String -Width 200 | Write-Host
$sum = (Invoke-Http "GET" "$ResultsUrl/api/summary?event_prefix=evt-$RunId").Body
Write-Host ("  Run summary: MATCH={0} MISMATCH={1} alerts={2} carrier_failures={3}" -f $sum.match, $sum.mismatch, $sum.alerts, $sum.carrier_failures) -ForegroundColor Yellow
Assert-That "run totals: 2 MATCH, 2 MISMATCH, 2 alerts, 5 failures logged" ($sum.match -eq 2 -and $sum.mismatch -eq 2 -and $sum.alerts -eq 2 -and $sum.carrier_failures -eq 5)

# ---------------------------------------------------------------- summary
$failed = @($script:checks | Where-Object { -not $_.Passed })
$reportDir = Join-Path $PSScriptRoot "..\artifacts\demo-runs"
New-Item -ItemType Directory -Force -Path $reportDir | Out-Null
$report = [ordered]@{ run_id = $RunId; finished_at = (Get-Date).ToString("o"); passed = ($failed.Count -eq 0); checks = $script:checks }
$report | ConvertTo-Json -Depth 5 | Set-Content -Encoding UTF8 -Path (Join-Path $reportDir "$RunId.json")
Set-Content -Encoding ASCII -Path (Join-Path $reportDir "last-run-id.txt") -Value $RunId

Write-Host ""
Write-Host ("=" * 78) -ForegroundColor DarkGray
$color = if ($failed.Count -eq 0) { "Green" } else { "Red" }
Write-Host (" {0} of {1} checks passed (run {2})" -f ($script:checks.Count - $failed.Count), $script:checks.Count, $RunId) -ForegroundColor $color
foreach ($f in $failed) { Write-Host "   FAILED: [$($f.Scenario)] $($f.Check) $($f.Detail)" -ForegroundColor Red }
Write-Host " Report: artifacts/demo-runs/$RunId.json"
Write-Host ("=" * 78) -ForegroundColor DarkGray
if ($failed.Count -gt 0) { exit 1 } else { exit 0 }
