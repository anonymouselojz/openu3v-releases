# Several cameras on one trigger pulse train, through the u3v_cam.dll SDK (PowerShell only, no Python).
# PowerShell counterpart of multi_burst_capture.py: every camera gets its own thread, all cameras are
# started, the script prints
#   >>> all N cameras armed - start the pulse source now <<<
# and each thread records, per frame: block id, status, arrival time and camera timestamp. The report
# lines the cameras up pulse by pulse, so a pulse that one camera missed shows as a gap in that camera.
#
# Requirements: Windows PowerShell 5.1, cameras bound to WinUSB; u3v_cam.dll and libusb-1.0.dll
# from the bin\ folder of the openu3v Windows package, next to this script or given with -Dll.
# Usage:
#   powershell -ExecutionPolicy Bypass -File sdk_multi_burst.ps1 -Serials S1,S2,S3,S4 -Count 200
#       [-Width 1280] [-Height 432] [-ExposureUs 10000] [-Format bayerrg8]
#       [-Trigger line1|line0|line2|line3|software|off] [-Activation rising|falling] [-Rate 20]
#       [-Buffers 32] [-TimeoutMs 2000] [-MaxTimeouts 3] [-SettleMs 1500] [-Runs 1]
#       [-OutDir sdk_multi_burst] [-Dll <path\u3v_cam.dll>]
#   powershell -ExecutionPolicy Bypass -File sdk_multi_burst.ps1 -All -Trigger off -Count 50
# -Serials sets the camera order in the report; -All takes every camera found (max 8).
# Stops per camera: Count frames received (complete), or no frame for SettleMs after the first camera
# is complete (pulse train over), or MaxTimeouts consecutive grab timeouts (timeout).
# Exit code 0 = every camera complete, 3 = frames missing or incomplete, 2 = no frame at all.
param([string]$Serials = "", [switch]$All, [int]$Count = 200, [int]$Width = 1280, [int]$Height = 432,
      [int]$ExposureUs = 10000, [string]$Format = "bayerrg8",
      [ValidateSet("line0", "line1", "line2", "line3", "software", "off")][string]$Trigger = "line1",
      [ValidateSet("rising", "falling")][string]$Activation = "rising",
      [double]$Rate = 20, [int]$Buffers = 32, [int]$TimeoutMs = 2000, [int]$MaxTimeouts = 3,
      [int]$SettleMs = 1500, [int]$Runs = 1, [string]$OutDir = "sdk_multi_burst",
      [string]$Dll = "$PSScriptRoot\u3v_cam.dll", [string]$Sizes = "", [switch]$Continuous, [int]$WaitMaxS = 0)
# -WaitMaxS N: give up waiting for the first external pulse after N seconds (0 = wait forever; stop with Ctrl+C) and stop the
#   cameras cleanly, so an unattended run never has to be killed mid-stream.
# -Continuous: the pulse source runs all the time (e.g. gpioset toggling); the per-pulse comparison then uses
#   the pulse window all cameras cover instead of expecting every camera to start at pulse 0.
# -Sizes 1280x432,1100x800,...  runs -Runs rounds at each size in turn (overrides -Width/-Height).
# With an external trigger (line0..3) the cameras wait for the first pulse indefinitely: the timeout
# rules only start once any camera has delivered a frame, so the pulse source can be started whenever
# convenient after the "armed" line.

$ErrorActionPreference = "Stop"
if ($Serials -eq "" -and -not $All) { Write-Host "give -Serials S1,S2,... or -All"; exit 2 }
$Trigger = $Trigger.ToLower(); $Activation = $Activation.ToLower(); $Format = $Format.ToLower()
. "$PSScriptRoot\u3v_sdk.ps1"
. "$PSScriptRoot\multi_burst_report.ps1"
$null = New-Item -ItemType Directory -Force -Path $OutDir
$log = [IO.StreamWriter]::new((Join-Path $OutDir "sdk_multi_burst.log"), $true); $log.AutoFlush = $true
function Out-Both([string]$s) { Write-Host $s; $log.WriteLine($s) }

Out-Both (Initialize-U3V $Dll)

# ---- find the cameras ----
$arr = New-Object 'U3V+DeviceInfo[]' 8
$nFound = [U3V]::u3v_discover($arr, 8)
$found = @{}
for ($i = 0; $i -lt $nFound; $i++) { $found[$arr[$i].serial] = @{ index = $arr[$i].device_index; model = $arr[$i].model } }
Out-Both ("found " + $found.Count + " camera(s): " + (($found.Keys | Sort-Object) -join ", "))
$order = @()
if ($All) { $order = @($found.Keys | Sort-Object | Select-Object -First 8) }
else {
    foreach ($s in ($Serials -split "[,; ]+")) {
        if ($s -eq "") { continue }
        if (-not $found.ContainsKey($s)) { Out-Both "camera $s not found"; $log.Close(); exit 2 }
        $order += $s
    }
}
if ($order.Count -eq 0) { Out-Both "no camera found"; $log.Close(); exit 2 }

$sizeList = @(); $sizeList += ,@($Width, $Height)   # one entry holding a pair (a nested @() would be flattened)
if ($Sizes -ne "") {
    $sizeList = @()
    foreach ($s in ($Sizes -split "[,; ]+")) { if ($s -match "^(\d+)x(\d+)$") { $sizeList += ,@([int]$Matches[1], [int]$Matches[2]) } elseif ($s -ne "") { Out-Both "bad size '$s' (use WxH)"; $log.Close(); exit 2 } }
}
$Width = $sizeList[0][0]; $Height = $sizeList[0][1]   # the cameras are configured with the first size

# ---- open and configure ----
$cams = @()
foreach ($s in $order) {
    $c = [pscustomobject]@{ slot = $cams.Count; serial = $s; model = $found[$s].model; cam = [IntPtr]::Zero; S = $null; payload = 0
                            records = $null; received = 0; incomplete = 0; timeouts = 0; errors = 0
                            firstBlock = -1; firstMs = -1.0; lastMs = -1.0; stopReason = "" }
    $c.cam = Open-U3VCamera $found[$s].index
    Set-U3VConfig $c.cam $Width $Height $Format $ExposureUs $Trigger $Activation
    $c.S = New-U3VStream $c.cam $Buffers $TimeoutMs $false
    $c.payload = [int64]$c.S.payload
    $info = Get-U3VCameraInfo $c.cam
    Out-Both ("[{0}:{1}] {2}  {3}x{4} {5}  exposure {6} us  payload {7}  trigger {8}" -f $c.slot, $c.serial, $info.model, $Width, $Height, $Format, $ExposureUs, $c.payload, $Trigger)
    $cams += $c
}
$n = $cams.Count

# ---- per-camera worker (runs in its own runspace; only [U3V] and .NET inside) ----
$worker = {
    param($cam, $stream, $buf, $count, $settleMs, $maxTimeouts, $shared, $barrier, $records, $swPeriodMs, $external)
    # $swPeriodMs > 0: software trigger - this thread triggers its own camera before each grab, paced to
    # the period (all control traffic to a camera stays on the camera's own thread).
    $received = 0; $incomplete = 0; $errors = 0; $timeouts = 0; $consecutive = 0
    $firstBlock = -1; $firstMs = -1.0; $lastMs = -1.0; $lastEventMs = 0.0; $stopReason = ""
    $startRc = [U3V]::u3v_camera_start($cam)
    $barrier.SignalAndWait()
    $sw = $shared.sw
    $swNext = 300.0; $swSent = 0
    while ($true) {
        if ($swPeriodMs -gt 0) {
            # One trigger per grab, on a fixed schedule: a trigger is sent only after the previous grab
            # returned (frame or timeout), so a lost trigger is replaced and a camera that cannot keep up
            # runs at the rate it delivers. Start-Sleep has ~15 ms granularity: sleep coarsely, spin the rest.
            $wait = $swNext - $sw.Elapsed.TotalMilliseconds
            if ($wait -gt 20) { [Threading.Thread]::Sleep([int]($wait - 20)) }
            while ($sw.Elapsed.TotalMilliseconds -lt $swNext) { }
            $null = [U3V]::u3v_camera_send_software_trigger($cam)
            $swSent++; $swNext = [Math]::Max($swNext + $swPeriodMs, $sw.Elapsed.TotalMilliseconds)
        }
        $rc = [U3V]::u3v_stream_grab($stream, [ref]$buf)
        $t = $sw.Elapsed.TotalMilliseconds
        if ($rc -eq 0) {
            $received++; $consecutive = 0; $lastEventMs = $t; $shared.trainStarted = $true
            $bid = [int64]$buf.block_id
            if ($firstBlock -lt 0) { $firstBlock = $bid; $firstMs = $t }
            $lastMs = $t
            $null = $records.Add(@(($received + $incomplete - 1), $bid, "ok", $t, [uint64]$buf.timestamp, $buf.received_size, "0"))
            if ($received -ge $count) { $stopReason = "complete"; [Threading.Monitor]::Enter($shared); try { if ($shared.firstDoneMs -lt 0) { $shared.firstDoneMs = $t } } finally { [Threading.Monitor]::Exit($shared) }; break }
        } elseif ($rc -eq -13) {
            $incomplete++; $consecutive = 0; $lastEventMs = $t
            $null = $records.Add(@(($received + $incomplete - 1), [int64]$buf.block_id, "incomplete", $t, [uint64]$buf.timestamp, $buf.received_size, "-13"))
        } elseif ($rc -eq -5) {
            # waiting for an external pulse train to start is not a timeout
            if ($external -and -not $shared.trainStarted) { $lastEventMs = $t; if ($shared.giveUp) { $stopReason = "no pulses"; break } } else { $timeouts++; $consecutive++ }
        } else {
            $errors++; $consecutive = 0
            $null = $records.Add(@(-1, -1, "error", $t, 0, 0, "$rc"))
            if ($errors -ge 50) { $stopReason = "error $rc"; break }
        }
        $now = $sw.Elapsed.TotalMilliseconds
        if ($shared.firstDoneMs -ge 0 -and ($now - $lastEventMs) -ge $settleMs) { $stopReason = "pulse train over"; break }
        if ($consecutive -ge $maxTimeouts) { $stopReason = "timeout"; break }
    }
    $stopRc = [U3V]::u3v_camera_stop($cam)
    return @{ received = $received; incomplete = $incomplete; errors = $errors; timeouts = $timeouts
              firstBlock = $firstBlock; firstMs = $firstMs; lastMs = $lastMs; stopReason = $stopReason
              startRc = $startRc; stopRc = $stopRc }
}

function Run-Once([int]$runNo) {
    $runDir = Join-Path $OutDir ("run{0}_{1}x{2}_{3}" -f $runNo, $Width, $Height, (Get-Date).ToString("HHmmss"))
    $null = New-Item -ItemType Directory -Force -Path $runDir
    $external = ($Trigger -ne "off" -and $Trigger -ne "software")
    $shared = [hashtable]::Synchronized(@{ firstDoneMs = -1.0; sw = $null; trainStarted = $false; giveUp = $false })
    $barrier = New-Object System.Threading.Barrier ($n + 1)
    $pool = [runspacefactory]::CreateRunspacePool(1, $n); $pool.Open()
    $jobs = @()
    foreach ($c in $cams) {
        $c.records = New-Object System.Collections.ArrayList
        $ps = [powershell]::Create(); $ps.RunspacePool = $pool
        $swPeriod = 0.0; if ($Trigger -eq "software") { $swPeriod = 1000.0 / $Rate }
        $null = $ps.AddScript($worker).AddArgument($c.cam).AddArgument($c.S.stream).AddArgument($c.S.buf).AddArgument($Count).AddArgument($SettleMs).AddArgument($MaxTimeouts).AddArgument($shared).AddArgument($barrier).AddArgument($c.records).AddArgument($swPeriod).AddArgument($external)
        $jobs += @{ ps = $ps; handle = $ps.BeginInvoke(); cam = $c }
    }
    $shared.sw = [Diagnostics.Stopwatch]::StartNew()
    $barrier.SignalAndWait()          # every worker has called u3v_camera_start
    $shared.sw.Restart()
    if ($Trigger -eq "off") { Out-Both ("`n>>> all $n cameras armed (free run) <<<`n") }
    elseif ($Trigger -eq "software") { Out-Both ("`n>>> all $n cameras armed - sending software triggers at $Rate Hz <<<`n") }
    else { Out-Both ("`n>>> all $n cameras armed - start the pulse source now <<<`n") }

    $lastWaitMsg = 0.0
    while ($true) {
        $allDone = $true; foreach ($j in $jobs) { if (-not $j.handle.IsCompleted) { $allDone = $false } }
        if ($allDone) { break }
        Start-Sleep -Milliseconds 200
        $nowMs = $shared.sw.Elapsed.TotalMilliseconds
        if ($external -and -not $shared.trainStarted -and $WaitMaxS -gt 0 -and $nowMs -ge $WaitMaxS * 1000 -and -not $shared.giveUp) { Out-Both ("  no pulse within {0} s - giving up this run" -f $WaitMaxS); $shared.giveUp = $true }
        if ($external -and -not $shared.trainStarted -and ($nowMs - $lastWaitMsg) -ge 10000) { Out-Both ("  waiting for the first pulse... {0} s" -f [int]($nowMs / 1000)); $lastWaitMsg = $nowMs }
    }
    foreach ($j in $jobs) {
        $r = $j.ps.EndInvoke($j.handle)[0]
        $c = $j.cam
        $c.received = $r.received; $c.incomplete = $r.incomplete; $c.errors = $r.errors; $c.timeouts = $r.timeouts
        $c.firstBlock = $r.firstBlock; $c.firstMs = $r.firstMs; $c.lastMs = $r.lastMs; $c.stopReason = $r.stopReason
        if ($j.ps.Streams.Error.Count) { foreach ($e in $j.ps.Streams.Error) { Out-Both ("[{0}:{1}] worker error: {2}" -f $c.slot, $c.serial, $e.ToString()) } }
        $j.ps.Dispose()
        Out-Both ("[{0}:{1}] {2}/{3} frames, incomplete {4}, timeouts {5} - {6} (start rc={7})" -f $c.slot, $c.serial, $c.received, $Count, $c.incomplete, $c.timeouts, $c.stopReason, $r.startRc)
    }
    $pool.Close(); $pool.Dispose(); $barrier.Dispose()
    $hdr = ("{0} camera(s), {1} frames each, trigger {2}, {3}x{4} {5}, exposure {6} us, buffers {7}  (u3v_cam.dll {8})" -f $n, $Count, $Trigger, $Width, $Height, $Format, $ExposureUs, $Buffers, (Get-FileHash (Resolve-Path $Dll).Path -Algorithm MD5).Hash.ToLower().Substring(0, 8))
    # software triggers are paced by the frames that come back, so measure the period like an external one
    $known = 0.0
    return (Write-MultiBurstReport $cams $runNo $runDir $hdr $Count ($Trigger -ne "off") "" $known ($ExposureUs / 1000.0 + 2) ([bool]$Continuous))
}

# ---- main ----
$code = 2
Out-Both ("cameras: " + ($order -join ", ") + "  " + (Get-Date).ToString("yyyy-MM-dd HH:mm:ss"))
try {
    $first = $true; $runNo = 0
    foreach ($wh in $sizeList) {
        if (-not $first) {
            $Width = $wh[0]; $Height = $wh[1]
            Out-Both ("`n##### switching to {0}x{1}" -f $Width, $Height)
            foreach ($c in $cams) {
                Close-U3VStream $c.S; $c.S = $null
                Set-U3VConfig $c.cam $Width $Height $Format $ExposureUs $Trigger $Activation
                $c.S = New-U3VStream $c.cam $Buffers $TimeoutMs $false
                $c.payload = [int64]$c.S.payload
                Out-Both ("[{0}:{1}] {2}x{3} {4}  payload {5}" -f $c.slot, $c.serial, $Width, $Height, $Format, $c.payload)
            }
        }
        for ($r = 1; $r -le $Runs; $r++) {
            $runNo++
            Out-Both ("`n===== run $r of $Runs at {0}x{1}  " -f $Width, $Height); Out-Both ("      " + (Now))
            $rc = Run-Once $runNo
            $code = Merge-ExitCode $code $rc $first
            $first = $false
            if ($r -lt $Runs) { Start-Sleep -Milliseconds 1000 }
        }
    }
} finally {
    foreach ($c in $cams) {
        try { $null = [U3V]::u3v_camera_stop($c.cam) } catch { }
        try { if ($c.S) { Close-U3VStream $c.S } } catch { }
        try { [U3V]::u3v_camera_close($c.cam) } catch { }
    }
    Out-Both ("end " + (Now)); $log.Close()
}
exit $code
