# Multi-camera test scripts

Scripts that run several cameras at the same time, in free-run or on a common
trigger, and report frame by frame which camera delivered each frame. Use them
to check a multi-camera setup (cameras, cables, hubs, trigger wiring) before
building your own application.

| Script | Language | What it does |
|---|---|---|
| `python/multi_burst_capture.py` | Python | Captures N frames on every camera at once (external trigger, software trigger or free-run) and compares the cameras pulse by pulse |
| `python/roi_roundtrip_multi.py` | Python | Changes the ROI back and forth on every camera at once and checks every frame after each change |
| `powershell/sdk_multi_burst.ps1` | Windows PowerShell | Same test as `multi_burst_capture.py`, without Python |
| `powershell/rereport_multi_burst.ps1` | Windows PowerShell | Rebuilds the report of an earlier run from its `frames_<serial>.csv` files |

`powershell/u3v_sdk.ps1` and `powershell/multi_burst_report.ps1` are helpers
used by the PowerShell scripts; keep them in the same folder.

For a single camera, the Python package already contains
`examples/frameloss_freerun.py` and `examples/frameloss_trigger.py`.

## Requirements

- Cameras connected and, on Windows, bound to the WinUSB driver
  ([docs/WINUSB_DRIVER_INSTALL.md](../../docs/WINUSB_DRIVER_INSTALL.md)).
- Python scripts: the openu3v Python package (`openu3v-<version>-python.zip`)
  and Python 3.8+ with `numpy`.
- PowerShell scripts: Windows PowerShell 5.1 and the openu3v Windows package
  (`openu3v-<version>-windows-x64.zip`).

Find the serial numbers of your cameras with `--all`: the first line of every
report lists the cameras found.

## Python

Copy both `.py` files into the `examples/` folder of the extracted Python
package, then run them from the package folder.

```
# Free-run: 300 frames on every camera
python examples/multi_burst_capture.py --all --trigger off --count 300

# External trigger on line 1: 200 pulses, 1280x432, 10 ms exposure
python examples/multi_burst_capture.py --serials SERIAL1,SERIAL2,SERIAL3,SERIAL4 ^
    --trigger line1 --count 200 --roi-w 1280 --roi-h 432 --exposure 10000

# Software trigger at 20 Hz, no pulse source needed
python examples/multi_burst_capture.py --all --trigger software --rate 20 --count 50
```

With an external trigger, start the pulse source only after the script prints
`all N cameras armed`; pulses sent before that line are not counted. Send
exactly `--count` pulses. With `--trigger software`, a trigger is sent only after
the previous frame has arrived, so the report shows the rate actually reached
if the camera cannot keep up with `--rate`. Add `--save` to keep the raw frames and `--outdir DIR`
to choose where the report is written.

```
# ROI round trips: 5 rounds of 1456x1088 -> 464x1088 -> 1456x1088, 20 frames per step
python examples/roi_roundtrip_multi.py --all --trigger line1 --rounds 5 --count 20 ^
    --sequence 1456x1088,464x1088,1456x1088

# Same in free-run
python examples/roi_roundtrip_multi.py --all --trigger off --rounds 2 --count 10
```

The default `--sequence` is sized for the U3V-CAM-IMX296; use your camera's
full width and height.

Run either script with `--help` for every option.

## PowerShell

Copy `u3v_cam.dll` and `libusb-1.0.dll` from the `bin\` folder of the Windows
package next to the `.ps1` files, or pass the DLL path with `-Dll`.

```
# Free-run: 50 frames on every camera
powershell -ExecutionPolicy Bypass -File sdk_multi_burst.ps1 -All -Trigger off -Count 50

# External trigger on line 1: 200 pulses, 1280x432, 10 ms exposure
powershell -ExecutionPolicy Bypass -File sdk_multi_burst.ps1 -Serials SERIAL1,SERIAL2,SERIAL3,SERIAL4 `
    -Trigger line1 -Count 200 -Width 1280 -Height 432 -ExposureUs 10000 -WaitMaxS 60

# Software trigger at 20 Hz
powershell -ExecutionPolicy Bypass -File sdk_multi_burst.ps1 -All -Trigger software -Rate 20 -Count 50
```

Start the pulse source after the line `all N cameras armed - start the pulse
source now`. `-WaitMaxS 60` ends the run if no pulse arrives within 60 s;
without it the script waits until the first pulse (stop it with Ctrl+C). The report is written to `sdk_multi_burst\` (change it with
`-OutDir`).

## Reading the report

Each run prints a table per camera (frames received, incomplete frames,
timeouts, frame rate, data rate) and, with a trigger, a per-pulse comparison
that shows which camera missed which pulse. The same data is written to
`report.txt` / `summary.json` and one `frames_<serial>.csv` per camera.

| Exit code | Meaning |
|---|---|
| 0 | Every camera received every frame |
| 3 | Some frames were missing or incomplete |
| 2 | No frame was received |

If a camera receives fewer frames than pulses sent, see
[docs/FRAME_LOSS_TESTING.md](../../docs/FRAME_LOSS_TESTING.md).
