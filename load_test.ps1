<#
.SYNOPSIS
  Concurrency load test for the booking engine (needs only the `mysql` client).

.DESCRIPTION
  Fires many simultaneous client PROCESSES (one MySQL connection each) at the
  real stored procedures, then asserts the invariants:

    A. Random contention : N users each try to hold 2 random seats of a 100-seat show
                           -> no seat held twice, HELD rows == 2 x winning holds
    B. Single hot seat   : N users fight for ONE seat -> exactly 1 winner
    C. Webhook replay    : the same payment event delivered 50x concurrently
                           -> exactly 1 CONFIRMED, 49 DUPLICATE
    D. Hold expiry       : a 1-second hold is released by the sweeper and re-bookable
    E. sql\05_invariant_checks.sql returns zero rows

  Prerequisite: sql\01..03 already loaded. The password is read from the
  MYSQL_PWD environment variable (never put it on the command line).

.EXAMPLE
  $env:MYSQL_PWD = 'secret'
  .\tests\load_test.ps1 -User root -Users 300
#>
param(
  [string]$MysqlExe = 'mysql',
  [string]$DbHost   = '127.0.0.1',
  [int]$Port        = 3306,
  [string]$User     = 'root',
  [int]$Users       = 300
)

$ErrorActionPreference = 'Stop'
$root   = Split-Path -Parent $PSScriptRoot
$failed = $false

function New-MysqlProcess([string]$sql) {
  $psi = New-Object System.Diagnostics.ProcessStartInfo
  $psi.FileName  = $MysqlExe
  $psi.Arguments = "-h $DbHost -P $Port -u $User -D bookmyshow --batch --skip-column-names -e `"$sql`""
  $psi.RedirectStandardOutput = $true
  $psi.RedirectStandardError  = $true
  $psi.UseShellExecute = $false
  $psi.CreateNoWindow  = $true
  return [System.Diagnostics.Process]::Start($psi)
}

# Single query/statement, returns trimmed output lines.
function Invoke-Mysql([string]$sql) {
  $p = New-MysqlProcess $sql
  $out = $p.StandardOutput.ReadToEnd()
  $err = $p.StandardError.ReadToEnd()
  $p.WaitForExit()
  if ($p.ExitCode -ne 0) { throw "mysql failed: $err" }
  return @($out -split "`r?`n" | Where-Object { $_ -ne '' })
}

# Start all statements at (nearly) the same time, return the last output line of each.
function Invoke-Parallel([string[]]$statements) {
  $procs = foreach ($s in $statements) { New-MysqlProcess $s }
  foreach ($p in $procs) {
    $out = $p.StandardOutput.ReadToEnd()
    $err = $p.StandardError.ReadToEnd()
    $p.WaitForExit()
    if ($p.ExitCode -ne 0) {
      if ($err -match '1213|1205') { 'RETRYABLE_ERROR' } else { "ERROR: $err" }
    } else {
      ($out -split "`r?`n" | Where-Object { $_ -ne '' } | Select-Object -Last 1)
    }
  }
}

function Assert-That([bool]$condition, [string]$okMessage, [string]$failMessage) {
  if ($condition) { Write-Host "[ok]   $okMessage" -ForegroundColor Green }
  else { Write-Host "[FAIL] $failMessage" -ForegroundColor Red; $script:failed = $true }
}

# ---- seed ------------------------------------------------------------
Write-Host "Seeding..." 
$seedFile = Join-Path $PSScriptRoot 'load_seed.sql'
$seedOut = Get-Content $seedFile -Raw | & $MysqlExe -h $DbHost -P $Port -u $User --batch --skip-column-names
$ids = ($seedOut | Select-Object -Last 1) -split "`t"
$showA = [int64]$ids[0]; $showB = [int64]$ids[1]

$seatIds = Invoke-Mysql "SELECT show_seat_id FROM show_seat WHERE show_id = $showA ORDER BY show_seat_id" | ForEach-Object { [int64]$_ }
$userIds = Invoke-Mysql "SELECT user_id FROM app_user WHERE email LIKE 'load%@example.com' ORDER BY user_id LIMIT $Users" | ForEach-Object { [int64]$_ }
$Users   = $userIds.Count
Write-Host "Show A=$showA (seats: $($seatIds.Count)), Show B=$showB, users: $Users"

# ---- A. random contention -------------------------------------------
$stmts = foreach ($u in $userIds) {
  $pick = $seatIds | Get-Random -Count 2
  "CALL sp_hold_seats($showA, $u, '[$($pick -join ',')]', 600, @b, @r); SELECT @r;"
}
$res = @(Invoke-Parallel $stmts)
$won = @($res | Where-Object { $_ -eq 'HELD' }).Count
$lost = @($res | Where-Object { $_ -eq 'SEATS_UNAVAILABLE' }).Count
$retry = @($res | Where-Object { $_ -eq 'RETRYABLE_ERROR' }).Count
$other = $Users - $won - $lost - $retry
Write-Host "A: held=$won unavailable=$lost retryable_errors=$retry other=$other"
$heldRows = [int](Invoke-Mysql "SELECT COUNT(*) FROM show_seat WHERE show_id = $showA AND status = 'HELD'")[0]
$dupSeats = [int](Invoke-Mysql "SELECT COUNT(*) FROM (SELECT show_seat_id FROM booking_seat WHERE active_flag = 1 GROUP BY show_seat_id HAVING COUNT(*) > 1) x")[0]
Assert-That ($dupSeats -eq 0) "A: no seat has two active bookings" "A: $dupSeats seats double booked"
Assert-That ($heldRows -eq 2 * $won) "A: HELD rows ($heldRows) == 2 x winning holds ($won)" "A: HELD rows ($heldRows) != 2 x holds ($won)"
Assert-That ($other -eq 0) "A: every request ended in a defined outcome" "A: $other requests ended in an unexpected outcome"

# ---- B. single hot seat -------------------------------------------------
$hotSeat = [int64](Invoke-Mysql "SELECT MIN(show_seat_id) FROM show_seat WHERE show_id = $showB")[0]
$stmts = foreach ($u in $userIds) { "CALL sp_hold_seats($showB, $u, '[$hotSeat]', 600, @b, @r); SELECT @r;" }
$res = @(Invoke-Parallel $stmts)
$winners = @($res | Where-Object { $_ -eq 'HELD' }).Count
Assert-That ($winners -eq 1) "B: $Users users, exactly 1 winner for the hot seat" "B: expected 1 winner, got $winners"

# ---- C. webhook replay ----------------------------------------------------
$booking = [int64](Invoke-Mysql "SELECT booking_id FROM booking WHERE show_id = $showB AND status = 'PENDING' LIMIT 1")[0]
$txn = "pay_LOAD_$([guid]::NewGuid().ToString('N').Substring(0,12))"
$amt = (Invoke-Mysql "SELECT SUM(price_paid) FROM booking_seat WHERE booking_id = $booking")[0]
Invoke-Mysql "INSERT INTO payment (booking_id, gateway_txn_id, amount) VALUES ($booking, '$txn', $amt)" | Out-Null
$evt = "evt_$txn"
$stmts = 1..50 | ForEach-Object {
  "CALL sp_handle_payment_webhook('$evt', '$txn', 'payment.captured', $amt, JSON_OBJECT('n', $_), @r); SELECT @r;"
}
$res = @(Invoke-Parallel $stmts)
$conf = @($res | Where-Object { $_ -eq 'CONFIRMED' }).Count
$dup  = @($res | Where-Object { $_ -eq 'DUPLICATE' }).Count
Assert-That ($conf -eq 1 -and $dup -eq 49) "C: 50 concurrent deliveries -> 1 CONFIRMED, 49 DUPLICATE" "C: confirmed=$conf duplicate=$dup (expected 1 / 49)"
$status = (Invoke-Mysql "SELECT status FROM booking WHERE booking_id = $booking")[0]
Assert-That ($status -eq 'CONFIRMED') "C: booking is CONFIRMED" "C: booking status is $status"

# ---- D. hold expiry -----------------------------------------------------
$seatD = [int64](Invoke-Mysql "SELECT MAX(show_seat_id) FROM show_seat WHERE show_id = $showB")[0]
$first = (Invoke-Mysql "CALL sp_hold_seats($showB, $($userIds[0]), '[$seatD]', 1, @b, @r); SELECT @r;")[-1]
Start-Sleep -Seconds 2
Invoke-Mysql "CALL sp_release_expired_holds(NULL)" | Out-Null
$second = (Invoke-Mysql "CALL sp_hold_seats($showB, $($userIds[1]), '[$seatD]', 600, @b, @r); SELECT @r;")[-1]
Assert-That ($first -eq 'HELD' -and $second -eq 'HELD') "D: 1s hold expired and the seat was re-bookable" "D: first=$first second=$second"

# ---- E. invariants ------------------------------------------------------
$inv = Get-Content (Join-Path $root 'sql\05_invariant_checks.sql') -Raw | & $MysqlExe -h $DbHost -P $Port -u $User --batch --skip-column-names
Assert-That (-not $inv) "E: all invariant queries returned zero rows" "E: invariant violations:`n$($inv -join "`n")"

if ($failed) { Write-Host "LOAD TEST FAILED" -ForegroundColor Red; exit 1 }
Write-Host "LOAD TEST PASSED" -ForegroundColor Green
