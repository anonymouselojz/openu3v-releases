# Rebuild the report of an earlier run from its frames_<serial>.csv files (sdk_multi_burst.ps1 and
# multi_burst_capture.py write the same columns).
# Usage: powershell -ExecutionPolicy Bypass -File rereport_multi_burst.ps1 -RunDir sdk_multi_burst\run1_1280x432_160435
#        [-Count 200] [-ExposureUs 10000] [-Serials S1,S2,...] (order of the cameras; default = file order)
#        [-Continuous] (the pulse source ran all the time) [-PayloadBytes 552960] (for the MB/s column)
# Writes the rebuilt report (and csv copies) into <RunDir>\rebuilt\ and prints it; the original files stay untouched.
param([Parameter(Mandatory = $true)][string]$RunDir, [int]$Count = 200, [int]$ExposureUs = 10000, [string]$Serials = "",
      [double]$KnownPeriodMs = 0, [switch]$Continuous, [int64]$PayloadBytes = 0)
$ErrorActionPreference = "Stop"
. "$PSScriptRoot\multi_burst_report.ps1"
function Out-Both([string]$s) { Write-Host $s }

$files = @(Get-ChildItem $RunDir -Filter "frames_*.csv" | Sort-Object Name)
if ($Serials -ne "") { $order = @($Serials -split "[,; ]+" | Where-Object { $_ -ne "" }); $files = @($order | ForEach-Object { $s = $_; $files | Where-Object { $_.Name -eq "frames_$s.csv" } }) }
if ($files.Count -eq 0) { Write-Host "no frames_*.csv in $RunDir"; exit 2 }
$cams = @()
foreach ($f in $files) {
    $serial = $f.BaseName.Substring(7)
    $c = [pscustomobject]@{ slot = $cams.Count; serial = $serial; payload = 0; records = (New-Object System.Collections.ArrayList)
                            received = 0; incomplete = 0; errors = 0; timeouts = 0
                            firstBlock = -1; firstMs = -1.0; lastMs = -1.0; stopReason = "" }
    foreach ($row in (Import-Csv $f.FullName)) {
        $status = $row.status; $t = [double]$row.arrival_ms
        $bid = -1; try { $bid = [int64]$row.block_id } catch { }
        $ts = 0; try { $ts = [uint64]$row.camera_timestamp } catch { }
        $extra = 0; $extraName = $null; foreach ($n in "extra", "received_size", "reception_time") { if ($row.PSObject.Properties[$n]) { $extraName = $n; break } }
        if ($extraName) { try { $extra = [int64]$row.$extraName } catch { } }
        if ($status -eq "ok") {
            $c.received++; if ($c.firstBlock -lt 0) { $c.firstBlock = $bid; $c.firstMs = $t }; $c.lastMs = $t
            if ($extraName -eq "received_size" -and $extra -gt 0) { $c.payload = $extra }
        } elseif ($status -eq "incomplete") { $c.incomplete++ } else { $c.errors++ }
        $null = $c.records.Add(@([int]$row.seq, $bid, $status, $t, $ts, $extra, [string]$row.result))
    }
    if ($PayloadBytes -gt 0) { $c.payload = $PayloadBytes }
    if ($c.received -ge $Count) { $c.stopReason = "complete" } elseif ($c.received -gt 0) { $c.stopReason = "stopped early" } else { $c.stopReason = "no frames" }
    $cams += $c
}
$out = Join-Path $RunDir "rebuilt"; $null = New-Item -ItemType Directory -Force -Path $out
$hdr = "rebuilt from " + $RunDir + " (" + $cams.Count + " camera(s), " + $Count + " frames each)"
$code = Write-MultiBurstReport $cams 0 $out $hdr $Count $true "" $KnownPeriodMs ($ExposureUs / 1000.0 + 2) ([bool]$Continuous)
Write-Host "  (written to $out; the original files are unchanged)"
exit $code
