# multi_burst_report.ps1 - shared report for sdk_multi_burst.ps1 (dot-sourced, not run directly).
# Dot-source it. The caller provides Out-Both (console + log).
#
# Each camera is an object with: slot, serial, payload, received, incomplete, timeouts,
# firstBlock, firstMs, lastMs, stopReason and records = ArrayList of
#   @(seq, block_id, status, arrival_ms, camera_timestamp, extra, result_text)
# where status is "ok", "incomplete" or "error" and block_id is -1 when unknown.

function Ranges([int[]]$values) {
    $out = @(); $start = $null; $prev = $null
    foreach ($v in $values) {
        if ($null -eq $start) { $start = $v; $prev = $v }
        elseif ($v -eq $prev + 1) { $prev = $v }
        else { if ($start -ne $prev) { $out += "$start-$prev" } else { $out += "$start" }; $start = $v; $prev = $v }
    }
    if ($null -ne $start) { if ($start -ne $prev) { $out += "$start-$prev" } else { $out += "$start" } }
    return ($out -join ", ")
}

function Stats([double[]]$v) {
    if (-not $v -or $v.Count -eq 0) { return $null }
    $s = @($v | Sort-Object)
    $n = $s.Count
    $med = $s[[int][math]::Floor(($n - 1) / 2)]; if ($n % 2 -eq 0) { $med = ($s[$n / 2 - 1] + $s[$n / 2]) / 2 }
    $p95 = $s[[math]::Min($n - 1, [int][math]::Ceiling(0.95 * $n) - 1)]
    return @{ median = $med; p95 = $p95; max = $s[$n - 1] }
}

function Write-MultiBurstReport($cams, [int]$runNo, [string]$runDir, [string]$header, [int]$Count, [bool]$triggered, [string]$arrivalNote = "", [double]$knownPeriodMs = 0, [double]$minLatencyMs = 12, [bool]$continuous = $false) {
    # $continuous: the pulse source runs all the time (not one burst started after arming); each camera then
    # starts its window at a different pulse and the comparison starts at the latest first pulse.
    # $minLatencyMs: a frame cannot arrive sooner than this after arming (exposure + readout); an earlier first frame
    # means the pulse source was already running when the cameras were armed.
    # Returns the exit code: 0 every camera complete and no incomplete frame, 3 frames missing or incomplete, 2 nothing received.
    # $knownPeriodMs: the pulse period when the script itself is the pulse source (software trigger); 0 = estimate it.
    $n = $cams.Count
    $lines = New-Object System.Collections.ArrayList
    $null = $lines.Add("run ${runNo}: $header")
    $null = $lines.Add("")
    $null = $lines.Add(("  {0,-10} {1,9} {2,7} {3,8} {4,7} {5,7} {6,6} {7,6}  stop reason" -f "serial", "frames", "incompl", "timeouts", "first", "last", "fps", "MB/s"))
    $totalOk = 0
    foreach ($c in $cams) {
        $totalOk += $c.received
        $first = "-"; $last = "-"; $fps = 0.0; $mbps = 0.0
        if ($c.firstMs -ge 0) {
            $first = "{0:0}" -f $c.firstMs; $last = "{0:0}" -f $c.lastMs
            if ($c.received -gt 1 -and $c.lastMs -gt $c.firstMs) { $fps = ($c.received - 1) * 1000.0 / ($c.lastMs - $c.firstMs); $mbps = $fps * $c.payload / 1e6 }
        }
        $null = $lines.Add(("  {0,-10} {1,5}/{2,-3} {3,7} {4,8} {5,7} {6,7} {7,6:0.0} {8,6:0.0}  {9}" -f $c.serial, $c.received, $Count, $c.incomplete, $c.timeouts, $first, $last, $fps, $mbps, $c.stopReason))
    }
    $null = $lines.Add("  (first/last = arrival of the first/last complete frame, ms after arming)")

    $allComplete = $true; foreach ($c in $cams) { if ($c.received -lt $Count) { $allComplete = $false } }
    if ($totalOk -gt 0 -and $triggered) {
        # Pulse numbering. The camera's block id counts only the frames it transmitted, so a camera
        # that skipped pulses (internal reset) still has contiguous block ids - block ids cannot number
        # the pulses. Instead: the pulse period is the median spacing between consecutive frames of the
        # camera with the most frames; pulse 0 is the earliest first frame of any camera; a camera's
        # first frame is placed by its arrival time, its later frames by the camera's own timestamp
        # (precise, immune to host jitter) relative to that first frame.
        $best = $null; foreach ($c in $cams) { if ($null -eq $best -or $c.received -gt $best.received) { $best = $c } }
        $tickUs = 0.0; $periodMs = 0.0
        if ($best.received -ge 2) {
            $okr = @($best.records | Where-Object { $_[2] -eq "ok" })
            # tick = median over frame gaps of (arrival gap / timestamp gap); gaps under 2 ms of arrival time are
            # frames delivered in a burst from a queue and say nothing about the clock
            $ratios = New-Object System.Collections.Generic.List[double]
            for ($i = 1; $i -lt $okr.Count; $i++) {
                $da = [double]$okr[$i][3] - [double]$okr[$i - 1][3]; $dt = [double]$okr[$i][4] - [double]$okr[$i - 1][4]
                if ($da -ge 2.0 -and $dt -gt 0) { $ratios.Add($da * 1e3 / $dt) }
            }
            if ($ratios.Count -ge 3) { $tickUs = (Stats $ratios.ToArray()).median }
            elseif ([double]$okr[$okr.Count - 1][4] -gt [double]$okr[0][4]) { $tickUs = ([double]$okr[$okr.Count - 1][3] - [double]$okr[0][3]) * 1e3 / ([double]$okr[$okr.Count - 1][4] - [double]$okr[0][4]) }
            $gaps = New-Object System.Collections.Generic.List[double]
            for ($i = 1; $i -lt $okr.Count; $i++) {
                if ($tickUs -gt 0) { $gaps.Add(([double]$okr[$i][4] - [double]$okr[$i - 1][4]) * $tickUs / 1e3) } else { $gaps.Add([double]$okr[$i][3] - [double]$okr[$i - 1][3]) }
            }
            $periodMs = (Stats $gaps.ToArray()).median
        }
        $periodSource = "from the camera with the most frames"
        if ($knownPeriodMs -gt 0) { $periodMs = $knownPeriodMs; $periodSource = "set by this script" }
        # Pass 1: number each camera's frames relative to its own first frame (k_rel = 0), later frames by
        # the camera clock: each gap to the previous frame is rounded to whole periods on its own, so an
        # error in the period estimate cannot accumulate over a long train.
        $relMaps = @()
        foreach ($c in $cams) {
            $rel = @{}
            if ($c.firstMs -ge 0 -and $periodMs -gt 0) {
                $frames = @($c.records | Where-Object { $_[2] -eq "ok" -or $_[2] -eq "incomplete" })
                $k = 0; $prev = $null
                foreach ($r in $frames) {
                    if ($null -ne $prev) {
                        if ($tickUs -gt 0 -and [double]$r[4] -gt 0 -and [double]$prev[4] -gt 0) { $k += [math]::Max(1, [int][math]::Round(([double]$r[4] - [double]$prev[4]) * $tickUs / 1e3 / $periodMs)) }
                        else { $k += [math]::Max(1, [int][math]::Round(([double]$r[3] - [double]$prev[3]) / $periodMs)) }
                    }
                    $prev = $r
                    if (-not $rel.ContainsKey($k) -or $r[2] -eq "ok") { $rel[$k] = $r }
                }
            }
            $relMaps += ,$rel
        }
        # Pass 2: shift each camera's numbering against the reference camera (earliest first frame). A frame
        # can arrive late (queueing behind the other cameras) but never before the reference frame of the
        # same pulse, so the shift is floor((median arrival offset + P/4) / P), taken over all common frames
        # rather than the first frame alone. anchorOffsetMs (optional, per camera) removes a known send
        # delay, e.g. the order in which software triggers were issued.
        $offs = New-Object double[] $n
        for ($i = 0; $i -lt $n; $i++) { $pr = $cams[$i].PSObject.Properties["anchorOffsetMs"]; if ($pr -and $null -ne $pr.Value) { $offs[$i] = [double]$pr.Value } }
        $ref = -1; $refT = [double]::MaxValue
        for ($i = 0; $i -lt $n; $i++) { if ($cams[$i].firstMs -ge 0 -and ($cams[$i].firstMs - $offs[$i]) -lt $refT) { $refT = $cams[$i].firstMs - $offs[$i]; $ref = $i } }
        $okMaps = @(); $incMaps = @()
        for ($i = 0; $i -lt $n; $i++) {
            $ok = @{}; $inc = @{}
            if ($relMaps[$i].Count -gt 0 -and $ref -ge 0) {
                $shift = 0
                if ($i -ne $ref) {
                    $d = New-Object System.Collections.Generic.List[double]
                    foreach ($k in $relMaps[$i].Keys) { if ($relMaps[$ref].ContainsKey($k)) { $d.Add(([double]$relMaps[$i][$k][3] - $offs[$i]) - ([double]$relMaps[$ref][$k][3] - $offs[$ref])) } }
                    $m = 0.0
                    if ($d.Count -gt 0) { $m = (Stats $d.ToArray()).median } else { $m = ($cams[$i].firstMs - $offs[$i]) - $refT }
                    $shift = [math]::Max(0, [int][math]::Floor(($m + 0.25 * $periodMs) / $periodMs))
                }
                foreach ($k in $relMaps[$i].Keys) { $r = $relMaps[$i][$k]; if ($r[2] -eq "ok") { $ok[$k + $shift] = $r } else { $inc[$k + $shift] = $r } }
            }
            $okMaps += ,$ok; $incMaps += ,$inc
        }
        $maxK = $Count - 1; foreach ($ok in $okMaps) { foreach ($k in $ok.Keys) { if ($k -gt $maxK) { $maxK = $k } } }
        $pulses = $maxK + 1
        # Camera clocks are not synchronised (each starts at power-up), so camera timestamps are compared
        # as elapsed time since the first pulse that every camera delivered (k0): on a shared hardware
        # pulse train the elapsed times should agree to well under a millisecond, drifting slowly (ppm).
        $k0 = -1
        for ($k = 0; $k -lt $pulses -and $k0 -lt 0; $k++) { $all = $true; for ($i = 0; $i -lt $n; $i++) { if (-not $okMaps[$i].ContainsKey($k)) { $all = $false } }; if ($all) { $k0 = $k } }
        $tsBase = New-Object double[] $n
        if ($k0 -ge 0) { for ($i = 0; $i -lt $n; $i++) { $tsBase[$i] = [double]$okMaps[$i][$k0][4] } }
        $hist = New-Object int[] ($n + 1)
        $skew = New-Object System.Collections.Generic.List[double]
        $spread = New-Object System.Collections.Generic.List[double]
        $missing = @(); $torn = @(); for ($i = 0; $i -lt $n; $i++) { $missing += ,(New-Object System.Collections.Generic.List[int]); $torn += ,(New-Object System.Collections.Generic.List[int]) }
        # Pulse window covered by all cameras. If the pulse train was already running when the cameras were
        # armed, each camera's window starts at a different pulse (they were armed one after another), so
        # the comparison starts at the latest first pulse; otherwise at pulse 0. It ends at the earliest last
        # pulse of the cameras that completed their count (a camera that stopped early keeps its losses).
        $trainRunning = $continuous; foreach ($c in $cams) { if ($c.firstMs -ge 0 -and $c.firstMs -lt $minLatencyMs) { $trainRunning = $true } }
        [int]$kStart = 0; [int]$kEnd = $pulses - 1; $lastComplete = @()
        for ($i = 0; $i -lt $n; $i++) {
            $keys = @($okMaps[$i].Keys) + @($incMaps[$i].Keys)
            if ($keys.Count -eq 0) { continue }
            [int]$mn = ($keys | Measure-Object -Minimum).Minimum; [int]$mx = ($keys | Measure-Object -Maximum).Maximum
            if ($trainRunning -and $mn -gt $kStart) { $kStart = $mn }
            if ($cams[$i].stopReason -eq "complete") { $lastComplete += $mx }
        }
        if ($lastComplete.Count) { [int]$kEnd = ($lastComplete | Measure-Object -Minimum).Minimum }
        $srcGaps = New-Object System.Collections.Generic.List[int]
        for ($k = $kStart; $k -le $kEnd; $k++) {
            # a pulse number that no camera has at all is a gap or a hiccup of the pulse source, not camera loss
            $anyFrame = $false; for ($i = 0; $i -lt $n; $i++) { if ($okMaps[$i].ContainsKey($k) -or $incMaps[$i].ContainsKey($k)) { $anyFrame = $true } }
            if (-not $anyFrame) { $srcGaps.Add($k); $hist[0]++; continue }
            $hs = New-Object System.Collections.Generic.List[double]; $rel = New-Object System.Collections.Generic.List[double]
            for ($i = 0; $i -lt $n; $i++) {
                if ($okMaps[$i].ContainsKey($k)) {
                    $r = $okMaps[$i][$k]; $hs.Add([double]$r[3])
                    if ($k0 -ge 0 -and $tickUs -gt 0 -and [double]$r[4] -gt 0) { $rel.Add(([double]$r[4] - $tsBase[$i]) * $tickUs / 1e3) }
                }
                elseif ($incMaps[$i].ContainsKey($k)) { $torn[$i].Add($k) }
                else { $missing[$i].Add($k) }
            }
            $hist[$hs.Count]++
            if ($hs.Count -ge 2) { $skew.Add(($hs | Measure-Object -Maximum).Maximum - ($hs | Measure-Object -Minimum).Minimum) }
            if ($rel.Count -ge 2) { $spread.Add(($rel | Measure-Object -Maximum).Maximum - ($rel | Measure-Object -Minimum).Minimum) }
        }
        $null = $lines.Add("")
        $null = $lines.Add(("  pulse period {0:0.00} ms ({1:0.0} Hz), {2}" -f $periodMs, $(if ($periodMs -gt 0) { 1000.0 / $periodMs } else { 0 }), $periodSource))
        if ($continuous) { $null = $lines.Add("  continuous pulse source: each camera's window starts at a different pulse (cameras are armed one after another)") }
        elseif ($trainRunning) { $null = $lines.Add("  the pulse source was already running when the cameras were armed (first frame < {0:0} ms after arming); each camera's window starts at a different pulse" -f $minLatencyMs) }
        $null = $lines.Add(("  pulse window compared across all cameras: {0}-{1} ({2} pulses)" -f $kStart, $kEnd, ($kEnd - $kStart + 1 - $srcGaps.Count)))
        $null = $lines.Add("  pulses seen by at least one camera: " + ($pulses - $srcGaps.Count))
        if ($srcGaps.Count) { $null = $lines.Add("  pulse numbers with no frame from any camera (pulse-source gap or timing jitter, not camera loss): " + (Ranges $srcGaps.ToArray())) }
        if ($n -gt 1) {
            $null = $lines.Add("  pulses with a complete frame from all $n cameras: " + $hist[$n])
            $parts = @(); for ($i = $n - 1; $i -ge 0; $i--) { if ($hist[$i]) { $parts += "$i camera(s): " + $hist[$i] } }
            if ($parts.Count) { $null = $lines.Add("  pulses delivered by fewer cameras - " + ($parts -join "; ")) }
        }
        for ($i = 0; $i -lt $n; $i++) {
            if ($missing[$i].Count -or $torn[$i].Count) {
                $m = Ranges $missing[$i].ToArray(); if ($m -eq "") { $m = "-" }
                $t = Ranges $torn[$i].ToArray(); if ($t -eq "") { $t = "-" }
                $null = $lines.Add(("  {0}: missing pulses {1}; incomplete at pulses {2}" -f $cams[$i].serial, $m, $t))
            }
        }
        $s = Stats $skew.ToArray()
        if ($s) { $null = $lines.Add(("  arrival spread between cameras per pulse: median {0:0.0} ms, 95% {1:0.0} ms, max {2:0.0} ms{3}" -f $s.median, $s.p95, $s.max, $arrivalNote)) }
        $s = Stats $spread.ToArray()
        if ($s) {
            $note = ""; if ($knownPeriodMs -gt 0) { $note = " - software triggers reach the cameras one after another, so this is the trigger send order, not camera skew" }
            $null = $lines.Add(("  exposure timing spread between cameras per pulse (camera clocks, elapsed since pulse {3}): median {0:0.000} ms, max {1:0.000} ms (timestamp tick estimated at {2:0.000} us){4}" -f $s.median, $s.max, $tickUs, $k0, $note))
        }
    }
    $text = ($lines -join "`n")
    Out-Both ("`n" + $text + "`n")
    [IO.File]::WriteAllText((Join-Path $runDir "report.txt"), $text + "`n")
    foreach ($c in $cams) {
        $csv = New-Object System.Collections.Generic.List[string]
        $csv.Add("seq,block_id,status,arrival_ms,camera_timestamp,extra,result")
        foreach ($r in $c.records) { $csv.Add(("{0},{1},{2},{3:0.000},{4},{5},{6}" -f $r[0], $r[1], $r[2], $r[3], $r[4], $r[5], $r[6])) }
        [IO.File]::WriteAllLines((Join-Path $runDir ("frames_" + $c.serial + ".csv")), $csv)
    }
    Out-Both "  records in $runDir"
    if ($totalOk -eq 0) { return 2 }
    if ($allComplete) { $inc = 0; foreach ($c in $cams) { $inc += $c.incomplete }; if ($inc -eq 0) { return 0 } }
    return 3
}

function Merge-ExitCode([int]$code, [int]$rc, [bool]$first) {
    # worst result over several runs: 2 (nothing received) > 3 (missing/incomplete) > 0
    if ($first -or $rc -eq 2 -or ($rc -eq 3 -and $code -eq 0)) { return $rc }
    return $code
}
