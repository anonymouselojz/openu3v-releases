"""multi_burst_capture.py — one triggered burst on several cameras at once.

Opens the cameras you name, arms them all before the pulse train begins, then
captures N triggered frames per camera. Every frame is recorded with its
sequence number, camera timestamp and arrival time, so the report can say for
each trigger pulse which cameras delivered a frame and which did not, instead
of one loss count per camera.

Prints a per-camera table and a per-pulse comparison, and writes next to them:

    frames_<serial>.csv       one line per frame (pulse, status, arrival time)
    summary.json              everything the report shows, machine-readable
    burst_<serial>.npy/.json  the raw frames, only with --save; the .json is
                              what offline_to_color.py expects

Usage::

    # four cameras by serial, 200 pulses on line1, 1280x432, frames kept
    python multi_burst_capture.py --serials SERIAL1,SERIAL2,SERIAL3,SERIAL4 ^
        --count 200 --roi-w 1280 --roi-h 432 --exposure 10000 --save --outdir run1

    # every camera found, report only (no frames written)
    python multi_burst_capture.py --all --count 200 --roi-w 1100 --roi-h 800

    # no pulse source at hand: each camera triggers itself at 20 Hz
    python multi_burst_capture.py --all --trigger software --rate 20 --count 50

    # free-run check of the cameras and the link, 300 frames each
    python multi_burst_capture.py --all --trigger off --count 300

Start the pulse source only after the line "all N cameras armed" has been
printed; pulses sent before it are not counted. The burst ends when every
camera has its N frames, or --settle-ms after the last frame once the first
camera has finished (the pulse train is over by then), or after --max-timeouts
consecutive empty waits on a camera.

Exit code: 0 = every camera received every frame, 3 = frames short or lost,
2 = nothing captured.
"""
from __future__ import annotations

import argparse
import csv
import json
import os
import sys
import threading
import time
from datetime import datetime

import numpy as np

# Running this as `python examples/<script>.py` puts examples/ on sys.path, not
# the package root, so make the package importable however it is invoked.
sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))

import u3v_cam

PIXEL_FORMATS = {
    "bayerrg8": u3v_cam.PFNC_BAYERRG8,
    "bayergr8": u3v_cam.PFNC_BAYERGR8,
    "bayergb8": u3v_cam.PFNC_BAYERGB8,
    "bayerbg8": u3v_cam.PFNC_BAYERBG8,
    "mono8":    u3v_cam.PFNC_MONO8,
}

MAX_CAMS = 8


def parse_args() -> argparse.Namespace:
    p = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    sel = p.add_mutually_exclusive_group(required=True)
    sel.add_argument("--serials", default=None,
                     help="Comma-separated camera serial numbers, in report order")
    sel.add_argument("--all", action="store_true",
                     help="Use every camera found (up to 8), in serial-number order")
    p.add_argument("--count", type=int, default=200,
                   help="Frames to capture per camera = pulses you will send (default: 200)")
    p.add_argument("--format", default="bayerrg8", choices=sorted(PIXEL_FORMATS),
                   help="Raw pixel format (default: bayerrg8)")
    p.add_argument("--roi-w", type=int, default=None, help="ROI width")
    p.add_argument("--roi-h", type=int, default=None, help="ROI height")
    p.add_argument("--exposure", dest="exposure_us", type=int, default=None,
                   help="Exposure in microseconds")
    p.add_argument("--gain", type=int, default=None, help="Sensor gain")
    p.add_argument("--trigger", default="line1",
                   choices=["line0", "line1", "line2", "line3", "software", "off"],
                   help="Trigger source, or 'off' for free-run (default: line1)")
    p.add_argument("--activation", default="rising", choices=["rising", "falling"])
    p.add_argument("--continuous", action="store_true",
                   help="The pulse source runs all the time (not one burst started after arming); "
                        "compare the cameras over the pulse window they all cover")
    p.add_argument("--rate", type=float, default=20.0,
                   help="Software-trigger rate in Hz per camera (default: 20); the real rate "
                        "is lower if a frame takes longer than one period to arrive")
    p.add_argument("--buffers", type=int, default=64,
                   help="Stream buffers per camera (default: 64)")
    p.add_argument("--timeout-ms", type=int, default=2000,
                   help="Per-frame receive timeout (default: 2000)")
    p.add_argument("--max-timeouts", type=int, default=3,
                   help="Stop a camera after this many timeouts in a row (default: 3)")
    p.add_argument("--settle-ms", type=int, default=1500,
                   help="Once one camera has all its frames, the others stop this "
                        "long after their last frame (default: 1500)")
    p.add_argument("--runs", type=int, default=1,
                   help="Repeat the whole burst this many times (default: 1)")
    p.add_argument("--save", action="store_true",
                   help="Also write the raw frames (burst_<serial>.npy + .json)")
    p.add_argument("--outdir", default="multi_burst",
                   help="Where to write the records (default: ./multi_burst)")
    return p.parse_args()


# --------------------------------------------------------------------------
# camera selection
# --------------------------------------------------------------------------
def select_cameras(args: argparse.Namespace) -> list:
    """Return [(index, serial, model)] in report order. Indices shift with plug
    order, so the report is keyed by serial throughout."""
    cams = u3v_cam.list_cameras()
    if not cams:
        raise SystemExit("No camera found.")
    by_serial = {c["serial"]: c for c in cams}
    if args.all:
        wanted = sorted(by_serial)[:MAX_CAMS]
    else:
        wanted = [s.strip() for s in args.serials.split(",") if s.strip()]
        missing = [s for s in wanted if s not in by_serial]
        if missing:
            raise SystemExit(f"Serial(s) not found: {', '.join(missing)}. "
                             f"Visible: {', '.join(sorted(by_serial)) or '(none)'}")
        if len(wanted) > MAX_CAMS:
            raise SystemExit(f"At most {MAX_CAMS} cameras.")
    return [(by_serial[s]["index"], s, by_serial[s].get("model", "")) for s in wanted]


def configure(cam: u3v_cam.Camera, args: argparse.Namespace) -> None:
    cam.pixel_format = PIXEL_FORMATS[args.format]
    if args.roi_w and args.roi_h:
        cam.set_roi(args.roi_w, args.roi_h)
    if args.exposure_us is not None:
        cam.exposure_us = args.exposure_us
    if args.gain is not None:
        cam.gain = args.gain
    if args.trigger == "off":
        cam.configure_trigger(on=False)
    else:
        cam.configure_trigger(on=True, source=args.trigger,
                              activation=args.activation, selector="frame_start")


# --------------------------------------------------------------------------
# one camera, one burst
# --------------------------------------------------------------------------
class Shared:
    """State the capture threads share for one burst."""

    def __init__(self, n: int, external_trigger: bool):
        self.armed = threading.Barrier(n, action=self._on_armed)
        self.external = external_trigger
        self.armed_ns = 0
        self.first_done_ns = 0          # when the first camera reached --count
        self.lock = threading.Lock()
        self.print_lock = threading.Lock()

    def _on_armed(self) -> None:
        self.armed_ns = time.perf_counter_ns()
        n = self.armed.parties
        msg = f"all {n} cameras armed" if n > 1 else "camera armed"
        if self.external:
            msg += " - start the pulse source now"
        print(f"\n>>> {msg} <<<\n", flush=True)

    def say(self, tag: str, text: str) -> None:
        with self.print_lock:
            print(f"[{tag}] {text}", flush=True)

    def camera_done(self) -> None:
        with self.lock:
            if self.first_done_ns == 0:
                self.first_done_ns = time.perf_counter_ns()


def capture_one(slot: int, cam: u3v_cam.Camera, serial: str, args: argparse.Namespace,
                shared: Shared, result: dict) -> None:
    tag = f"{slot}:{serial}"
    software = args.trigger == "software"
    period = 1.0 / args.rate if (software and args.rate > 0) else 0.0
    width, height = result["width"], result["height"]
    frames = None
    if args.save:
        frames = np.empty((args.count, height, width), dtype=np.uint8)

    records = []            # (seq, block_id, status, host_ms, cam_ts)
    received = incomplete = timeouts = 0
    consecutive_timeouts = 0
    last_frame_ns = 0
    stop_reason = "complete"

    try:
        cam.start()
        shared.armed.wait()
        t_armed = shared.armed_ns

        next_trigger = time.perf_counter()
        while received < args.count:
            if software:
                # One trigger per period, on a fixed schedule. A trigger is sent
                # only after the previous frame has arrived, so when the camera
                # cannot keep up the rate drops to what it delivers.
                wait = next_trigger - time.perf_counter()
                if wait > 0:
                    time.sleep(wait)
                cam.software_trigger()
                next_trigger = max(next_trigger + period, time.perf_counter())
            try:
                if frames is not None:
                    cam.read_frame_into(frames[received])
                else:
                    cam.read_frame(copy=False)
            except u3v_cam.U3VIncompleteFrame:
                now = time.perf_counter_ns()
                incomplete += 1
                consecutive_timeouts = 0
                last_frame_ns = now
                records.append((received, cam.last_frame_block_id, "incomplete",
                                (now - t_armed) / 1e6, cam.last_frame_timestamp_ns))
                continue
            except u3v_cam.U3VError as e:
                now = time.perf_counter_ns()
                timeouts += 1
                consecutive_timeouts += 1
                records.append((received, -1, f"error:{e.code}",
                                (now - t_armed) / 1e6, 0))
                # The pulse train is finite. Once one camera has every frame,
                # a camera still waiting will not be sent the frames it missed,
                # so it stops --settle-ms after its own last frame.
                ref = last_frame_ns or t_armed
                if shared.first_done_ns and (now - ref) / 1e6 >= args.settle_ms:
                    stop_reason = "pulse train over"
                    break
                if consecutive_timeouts >= args.max_timeouts:
                    stop_reason = f"{consecutive_timeouts} timeouts in a row"
                    break
                continue

            now = time.perf_counter_ns()
            consecutive_timeouts = 0
            last_frame_ns = now
            records.append((received, cam.last_frame_block_id, "ok",
                            (now - t_armed) / 1e6, cam.last_frame_timestamp_ns))
            received += 1

        if received >= args.count:
            shared.camera_done()
    except threading.BrokenBarrierError:
        stop_reason = "another camera failed to arm"
    except Exception as e:  # report, do not take the other cameras down
        stop_reason = f"error: {e}"
    finally:
        try:
            cam.stop()
        except Exception:
            pass

    ok = [r for r in records if r[2] == "ok"]
    first_ms = ok[0][3] if ok else None
    last_ms = ok[-1][3] if ok else None
    span_s = (last_ms - first_ms) / 1e3 if len(ok) > 1 else 0.0
    rate = (len(ok) - 1) / span_s if span_s > 0 else 0.0
    block_ids = [r[1] for r in records if r[1] >= 0]
    result.update({
        "received": received, "incomplete": incomplete, "timeouts": timeouts,
        "stop_reason": stop_reason, "records": records, "frames": frames,
        "first_block": min(block_ids) if block_ids else None,
        "last_block": max(block_ids) if block_ids else None,
        "first_frame_ms": first_ms, "last_frame_ms": last_ms,
        "fps": rate, "mbps": rate * width * height / 1e6,
        "restarts": cam.restart_count,
    })
    shared.say(tag, f"{received}/{args.count} frames, incomplete {incomplete}, "
                    f"timeouts {timeouts} - {stop_reason}")


# --------------------------------------------------------------------------
# report
# --------------------------------------------------------------------------
def ranges(values: list) -> str:
    """Compact '3-5, 9, 12-14' form of a sorted integer list."""
    out, start, prev = [], None, None
    for v in values:
        if start is None:
            start = prev = v
        elif v == prev + 1:
            prev = v
        else:
            out.append(f"{start}-{prev}" if start != prev else f"{start}")
            start = prev = v
    if start is not None:
        out.append(f"{start}-{prev}" if start != prev else f"{start}")
    return ", ".join(out)


def per_pulse(results: list, count: int, known_period_ms: float = None,
              min_latency_ms: float = 12.0, continuous: bool = False) -> dict:
    """Line the cameras up pulse by pulse.

    A camera's block id counts only the frames it transmitted, so a camera
    that skipped pulses still has contiguous block ids; block ids cannot
    number the pulses. Instead: the pulse period is the median spacing between
    consecutive frames of the camera with the most frames; pulse 0 is the
    earliest first frame of any camera; a camera's first frame is placed by
    its arrival time, and its later frames by the camera's own timestamp
    (precise, immune to host-side jitter) relative to that first frame."""
    n = len(results)
    frames_by_cam = []
    for r in results:
        frames_by_cam.append([(host_ms, cam_ts, status)
                              for _, _, status, host_ms, cam_ts in r["records"]
                              if status in ("ok", "incomplete")])

    # Tick length of the camera timestamp and the pulse period, both from the
    # camera with the most complete frames.
    best = max(frames_by_cam, key=lambda f: sum(1 for x in f if x[2] == "ok"))
    ok_best = [x for x in best if x[2] == "ok"]
    tick_us = None
    period_ms = None
    if len(ok_best) >= 2:
        # tick = median over frame gaps of (arrival gap / timestamp gap); gaps
        # under 2 ms of arrival time are frames delivered in a burst from a
        # queue and say nothing about the clock
        ratios = [(b[0] - a[0]) * 1e3 / (b[1] - a[1]) for a, b in zip(ok_best, ok_best[1:])
                  if b[0] - a[0] >= 2.0 and b[1] > a[1]]
        if len(ratios) >= 3:
            tick_us = float(np.median(ratios))
        elif ok_best[-1][1] > ok_best[0][1]:
            tick_us = (ok_best[-1][0] - ok_best[0][0]) * 1e3 / (ok_best[-1][1] - ok_best[0][1])
        if tick_us:
            gaps = [(b[1] - a[1]) * tick_us / 1e3 for a, b in zip(ok_best, ok_best[1:])]
        else:
            gaps = [b[0] - a[0] for a, b in zip(ok_best, ok_best[1:])]
        period_ms = float(np.median(gaps))
    if known_period_ms:          # the script itself is the pulse source
        period_ms = known_period_ms
    # Pass 1: number each camera's frames relative to its own first frame
    # (k_rel = 0); later frames by the camera clock, each gap rounded to whole
    # periods on its own so an error in the period cannot accumulate.
    rel_maps = []
    for fr in frames_by_cam:
        rel = {}
        if fr and period_ms:
            k, prev = 0, None
            for host_ms, cam_ts, status in fr:
                if prev is not None:
                    if tick_us and cam_ts and prev[1]:
                        k += max(1, int(round((cam_ts - prev[1]) * tick_us / 1e3 / period_ms)))
                    else:
                        k += max(1, int(round((host_ms - prev[0]) / period_ms)))
                prev = (host_ms, cam_ts)
                if k not in rel or status == "ok":
                    rel[k] = (host_ms, cam_ts, status)
        rel_maps.append(rel)
    # Pass 2: shift each camera against the reference camera (earliest first
    # frame). A frame can arrive late (queueing behind the other cameras) but
    # never before the reference frame of the same pulse, so the shift is
    # floor((median arrival offset + P/4) / P) over all common frames.
    firsts = [(fr[0][0], i) for i, fr in enumerate(frames_by_cam) if fr]
    ref = min(firsts)[1] if firsts else None
    cams = []
    for i, rel in enumerate(rel_maps):
        ok, inc = {}, {}
        if rel and ref is not None:
            shift = 0
            if i != ref:
                d = [rel[k][0] - rel_maps[ref][k][0] for k in rel if k in rel_maps[ref]]
                m = float(np.median(d)) if d else frames_by_cam[i][0][0] - frames_by_cam[ref][0][0]
                shift = max(0, int((m + 0.25 * period_ms) // period_ms))
            for k, (host_ms, cam_ts, status) in rel.items():
                if status == "ok":
                    ok[k + shift] = (host_ms, cam_ts)
                else:
                    inc[k + shift] = (host_ms, cam_ts)
        cams.append((ok, inc))

    max_k = max([max(ok) for ok, _ in cams if ok] + [count - 1])
    pulses = max_k + 1
    # Camera clocks are not synchronised (each starts at power-up), so camera
    # timestamps are compared as elapsed time since the first pulse that every
    # camera delivered (k0): on a shared hardware pulse train the elapsed times
    # agree to well under a millisecond and drift apart only slowly (ppm).
    k0 = next((k for k in range(pulses) if all(k in ok for ok, _ in cams)), None)
    ts_base = [ok[k0][1] for ok, _ in cams] if k0 is not None else None
    delivered_hist = [0] * (n + 1)           # pulses by how many cameras delivered
    skew_ms, cam_ts_spread = [], []
    missing = [[] for _ in range(n)]
    torn = [[] for _ in range(n)]
    # Pulse window covered by all cameras. If the pulse train was already
    # running when the cameras were armed (a first frame arrived before one
    # exposure could complete), each camera's window starts at a different
    # pulse, so the comparison starts at the latest first pulse; otherwise at
    # pulse 0. It ends at the earliest last pulse of the cameras that completed
    # their count (a camera that stopped early keeps its losses).
    train_running = continuous or any(
        r["first_frame_ms"] is not None and r["first_frame_ms"] < min_latency_ms for r in results)
    k_start, k_end = 0, pulses - 1
    last_complete = []
    for r, (ok, inc) in zip(results, cams):
        keys = list(ok) + list(inc)
        if not keys:
            continue
        if train_running:
            k_start = max(k_start, min(keys))
        if r["stop_reason"] == "complete":
            last_complete.append(max(keys))
    if last_complete:
        k_end = min(last_complete)
    source_gaps = []
    for k in range(k_start, k_end + 1):
        # a pulse number that no camera has at all is a gap or a hiccup of the
        # pulse source, not camera loss
        if not any(k in ok or k in inc for ok, inc in cams):
            source_gaps.append(k)
            delivered_hist[0] += 1
            continue
        hs, rel = [], []
        for i, (ok, inc) in enumerate(cams):
            if k in ok:
                host_ms, cam_ts = ok[k]
                hs.append(host_ms)
                if ts_base is not None and tick_us and cam_ts:
                    rel.append((cam_ts - ts_base[i]) * tick_us / 1e3)
            elif k in inc:
                torn[i].append(k)
            else:
                missing[i].append(k)
        delivered_hist[len(hs)] += 1
        if len(hs) >= 2:
            skew_ms.append(max(hs) - min(hs))
        if len(rel) >= 2:
            cam_ts_spread.append(max(rel) - min(rel))

    def stats(v):
        if not v:
            return None
        a = np.array(v)
        return {"median_ms": float(np.median(a)), "p95_ms": float(np.percentile(a, 95)),
                "max_ms": float(a.max())}

    return {
        "pulses_seen": pulses - len(source_gaps),
        "source_gaps": ranges(source_gaps),
        "train_running_at_arm": train_running,
        "window": [k_start, k_end],
        "pulses_all_cameras": delivered_hist[n],
        "delivered_by_count": {str(i): delivered_hist[i] for i in range(n + 1)},
        "missing_by_camera": [ranges(m) for m in missing],
        "incomplete_by_camera": [ranges(t) for t in torn],
        "arrival_skew": stats(skew_ms),
        "camera_timestamp_spread": stats(cam_ts_spread),
        "camera_tick_us_estimated": tick_us,
        "pulse_period_ms": period_ms,
        "timing_reference_pulse": k0,
    }


def report(args: argparse.Namespace, results: list, run_dir: str, run_no: int) -> int:
    lines = []
    n = len(results)
    lines.append(f"run {run_no}: {n} camera(s), {args.count} frames each, "
                 f"trigger {args.trigger}, "
                 f"{results[0]['width']}x{results[0]['height']} {args.format}, "
                 f"exposure {results[0]['exposure_us']} us, buffers {args.buffers}")
    lines.append("")
    lines.append(f"  {'serial':<10} {'frames':>9} {'incompl':>7} {'timeouts':>8} "
                 f"{'first':>7} {'last':>7} {'fps':>6} {'MB/s':>6}  stop reason")
    total_ok = 0
    for r in results:
        total_ok += r["received"]
        first = f"{r['first_frame_ms']:.0f}" if r["first_frame_ms"] is not None else "-"
        last = f"{r['last_frame_ms']:.0f}" if r["last_frame_ms"] is not None else "-"
        lines.append(f"  {r['serial']:<10} {r['received']:>5}/{args.count:<3} {r['incomplete']:>7} "
                     f"{r['timeouts']:>8} {first:>7} {last:>7} {r['fps']:>6.1f} {r['mbps']:>6.1f}  "
                     f"{r['stop_reason']}")
    lines.append("  (first/last = arrival of the first/last complete frame, ms after arming)")

    pp = None
    if total_ok and args.trigger != "off":
        # Software triggers are paced by the frames that come back, so the
        # real period can be longer than 1/--rate: measure it like an external one.
        pp = per_pulse(results, args.count, None,
                       results[0]["exposure_us"] / 1000.0 + 2, args.continuous)
        lines.append("")
        if pp["pulse_period_ms"]:
            src = "measured on the camera with the most frames"
            if args.trigger == "software" and args.rate > 0 and pp["pulse_period_ms"] > 1000.0 / args.rate * 1.1:
                src += f"; slower than the requested {args.rate:g} Hz because each software trigger waits for the previous frame"
            lines.append(f"  pulse period {pp['pulse_period_ms']:.2f} ms "
                         f"({1000 / pp['pulse_period_ms']:.1f} Hz), {src}")
        if args.continuous:
            lines.append("  continuous pulse source: each camera's window starts at a different pulse "
                         "(cameras are armed one after another)")
        elif pp["train_running_at_arm"]:
            lines.append("  the pulse source was already running when the cameras were armed; "
                         "each camera's window starts at a different pulse")
        lines.append(f"  pulse window compared across all cameras: {pp['window'][0]}-{pp['window'][1]}")
        lines.append(f"  pulses seen by at least one camera: {pp['pulses_seen']}")
        if pp["source_gaps"]:
            lines.append("  pulse numbers with no frame from any camera (pulse-source gap or timing "
                         f"jitter, not camera loss): {pp['source_gaps']}")
        if n > 1:
            lines.append(f"  pulses with a complete frame from all {n} cameras: "
                         f"{pp['pulses_all_cameras']}")
            parts = [f"{c} camera(s): {pp['delivered_by_count'][str(c)]}"
                     for c in range(n - 1, -1, -1) if pp['delivered_by_count'][str(c)]]
            if parts:
                lines.append("  pulses delivered by fewer cameras - " + "; ".join(parts))
        for r, miss, torn in zip(results, pp["missing_by_camera"], pp["incomplete_by_camera"]):
            if miss or torn:
                lines.append(f"  {r['serial']}: missing pulses {miss or '-'}; "
                             f"incomplete at pulses {torn or '-'}")
        if pp["arrival_skew"]:
            s = pp["arrival_skew"]
            lines.append(f"  arrival spread between cameras per pulse: median {s['median_ms']:.1f} ms, "
                         f"95% {s['p95_ms']:.1f} ms, max {s['max_ms']:.1f} ms")
        if pp["camera_timestamp_spread"]:
            s = pp["camera_timestamp_spread"]
            note = (" - software triggers reach the cameras one after another, so this is the "
                    "trigger send order, not camera skew") if args.trigger == "software" else ""
            lines.append(f"  exposure timing spread between cameras per pulse (camera clocks, elapsed "
                         f"since pulse {pp['timing_reference_pulse']}): "
                         f"median {s['median_ms']:.3f} ms, max {s['max_ms']:.3f} ms "
                         f"(timestamp tick estimated at {pp['camera_tick_us_estimated']:.3f} us){note}")

    text = "\n".join(lines)
    print("\n" + text + "\n")

    # records
    for r in results:
        path = os.path.join(run_dir, f"frames_{r['serial']}.csv")
        with open(path, "w", newline="", encoding="utf-8") as fh:
            w = csv.writer(fh)
            w.writerow(["seq", "block_id", "status", "arrival_ms", "camera_timestamp"])
            for rec in r["records"]:
                w.writerow([rec[0], rec[1], rec[2], f"{rec[3]:.3f}", rec[4]])
    summary = {
        "run": run_no,
        "time": datetime.now().isoformat(timespec="seconds"),
        "settings": {k: v for k, v in vars(args).items()},
        "cameras": [{k: v for k, v in r.items() if k not in ("records", "frames")}
                    for r in results],
        "per_pulse": pp,
    }
    with open(os.path.join(run_dir, "summary.json"), "w", encoding="utf-8") as fh:
        json.dump(summary, fh, indent=2, sort_keys=True, default=str)
        fh.write("\n")
    with open(os.path.join(run_dir, "report.txt"), "w", encoding="utf-8") as fh:
        fh.write(text + "\n")

    if args.save:
        for r in results:
            if r["frames"] is None or r["received"] == 0:
                continue
            stem = os.path.join(run_dir, f"burst_{r['serial']}")
            np.save(stem + ".npy", r["frames"][:r["received"]])
            meta = {
                "serial": r["serial"], "model": r["model"],
                "width": r["width"], "height": r["height"],
                "frames": r["received"], "pixel_format": args.format,
                "exposure_us": r["exposure_us"], "gain": r["gain"],
                "trigger": args.trigger, "profile": r["profile"],
            }
            with open(stem + ".json", "w", encoding="utf-8") as fh:
                json.dump(meta, fh, indent=2, sort_keys=True)
                fh.write("\n")
            print(f"  wrote {stem}.npy  ({os.path.getsize(stem + '.npy') / 1e6:.0f} MB)")
    print(f"  records in {run_dir}")

    if total_ok == 0:
        return 2
    short = any(r["received"] < args.count for r in results)
    lost = pp is not None and any(pp["missing_by_camera"]) if pp else False
    return 3 if (short or lost) else 0


# --------------------------------------------------------------------------
def one_run(args: argparse.Namespace, selected: list, run_no: int, outdir: str) -> int:
    run_dir = os.path.join(outdir, f"run{run_no}_{datetime.now():%Y%m%d_%H%M%S}")
    os.makedirs(run_dir, exist_ok=True)

    # Open and configure one camera after another, so an error names its camera.
    cams, results = [], []
    try:
        for slot, (index, serial, model) in enumerate(selected):
            cam = u3v_cam.Camera(index=index, num_buffers=args.buffers,
                                 timeout_ms=args.timeout_ms)
            cams.append(cam)
            configure(cam, args)
            info = cam.info
            res = {
                "slot": slot, "serial": info["serial"], "model": info["model"],
                "width": cam.width, "height": cam.height,
                "payload_size": cam.payload_size,
                "exposure_us": cam.exposure_us, "gain": cam.gain,
                "profile": cam.get_profile(),
            }
            results.append(res)
            print(f"[{slot}:{serial}] {info['model']}  {res['width']}x{res['height']} {args.format}  "
                  f"exposure {res['exposure_us']} us  gain {res['gain']}  "
                  f"payload {res['payload_size']} bytes")
        if args.save:
            mb = sum(r["width"] * r["height"] for r in results) * args.count / 1e6
            print(f"  frame memory: {mb:.0f} MB for {args.count} frames x {len(results)} camera(s)")

        shared = Shared(len(cams), args.trigger not in ("software", "off"))
        threads = [threading.Thread(target=capture_one,
                                    args=(i, cam, results[i]["serial"], args, shared, results[i]),
                                    daemon=True)
                   for i, cam in enumerate(cams)]
        for t in threads:
            t.start()
        for t in threads:
            t.join()
    finally:
        for cam in cams:
            try:
                cam.close()
            except Exception:
                pass

    return report(args, results, run_dir, run_no)


def main() -> int:
    args = parse_args()
    if args.count <= 0:
        raise SystemExit("--count must be positive")
    selected = select_cameras(args)
    print("cameras: " + ", ".join(f"{s} ({m})" for _, s, m in selected))
    os.makedirs(args.outdir, exist_ok=True)

    worst = 0
    for run_no in range(1, args.runs + 1):
        status = one_run(args, selected, run_no, args.outdir)
        worst = max(worst, status)
        if run_no < args.runs:
            time.sleep(1.0)
    return worst


if __name__ == "__main__":
    sys.exit(main())
