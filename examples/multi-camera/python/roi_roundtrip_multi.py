"""roi_roundtrip_multi.py - ROI change round trips on several cameras at once, under a common trigger.

Runs this sequence on every camera, each in its own thread:
    u3v_camera_stop -> u3v_stream_destroy -> change ROI -> u3v_stream_create -> u3v_camera_start -> grab N frames
through the ROI sequence (default 1456x1088 -> 464x1088 -> 1456x1088), several rounds, and reports per camera and
phase: the payload size the camera announces, frames grabbed, incomplete frames, timeouts, every -11
(buffer too small) and any other error code, and gaps in the block ids.

    python roi_roundtrip_multi.py --all --trigger line1 --rounds 5 --count 20
    python roi_roundtrip_multi.py --serials SERIAL1,SERIAL2,SERIAL3,SERIAL4 --sequence 1456x1088,464x1088,1456x1088
    python roi_roundtrip_multi.py --all --trigger off --rounds 2 --count 10          (free run, no pulse source)

Options:
    --dll PATH            u3v_cam.dll to test (sets U3V_CAM_DLL; libusb-1.0.dll must sit next to it)
    --all | --serials     cameras (serial order = thread order T0..T3)
    --sequence W1xH1,...  ROI phases of one round (default 1456x1088,464x1088,1456x1088,
                          sized for the U3V-CAM-IMX296; use your camera's full size)
    --rounds N            rounds (default 5)          --count N   frames grabbed per phase (default 20)
    --trigger line1|line0..line3|software|off (default line1)   --activation rising|falling   --rate HZ (software, 20)
    --exposure US (10000) --buffers N (32)  --timeout-ms MS (2000)  --max-timeouts N (3, per phase)
    --buffer fixed|realloc   fixed  = one grab buffer allocated once for the largest ROI (allocated once)
                             realloc = free + allocate from u3v_camera_get_payload_size() after every stream_create
    --offset-x-centre     centre the narrow ROI (OffsetX = (1456 - W) / 2) instead of OffsetX = 0
    --no-sync             let the threads run their phases independently (default: all cameras change ROI together)
    --outdir DIR          report file roi_roundtrip_<time>.txt (default .)
Exit code: 0 = no -11 and no other error, 3 = -11 or another error seen, 2 = nothing grabbed at all.
"""
from __future__ import annotations
import argparse, ctypes, os, sys, threading, time
from datetime import datetime

p = argparse.ArgumentParser(description=__doc__.splitlines()[0], formatter_class=argparse.RawDescriptionHelpFormatter)
p.add_argument("--dll", default=None)
p.add_argument("--all", action="store_true"); p.add_argument("--serials", default="")
p.add_argument("--sequence", default="1456x1088,464x1088,1456x1088")
p.add_argument("--rounds", type=int, default=5); p.add_argument("--count", type=int, default=20)
p.add_argument("--trigger", default="line1", choices=["line0", "line1", "line2", "line3", "software", "off"])
p.add_argument("--activation", default="rising", choices=["rising", "falling"]); p.add_argument("--rate", type=float, default=20.0)
p.add_argument("--exposure", type=int, default=10000); p.add_argument("--buffers", type=int, default=32)
p.add_argument("--timeout-ms", type=int, default=2000); p.add_argument("--max-timeouts", type=int, default=3)
p.add_argument("--buffer", default="fixed", choices=["fixed", "realloc"])
p.add_argument("--offset-x-centre", action="store_true"); p.add_argument("--no-sync", action="store_true")
p.add_argument("--outdir", default=".")
args = p.parse_args()
if args.dll: os.environ["U3V_CAM_DLL"] = args.dll
sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
from u3v_cam import _raw as r   # the u3v_cam package folder next to examples\, or an installed one

seq = []
for s in args.sequence.split(","):
    w, h = s.lower().split("x"); seq.append((int(w), int(h)))
FULL_W = max(w for w, h in seq); MAX_PAYLOAD = max(w * h for w, h in seq)
os.makedirs(args.outdir, exist_ok=True)
report_path = os.path.join(args.outdir, f"roi_roundtrip_{datetime.now():%Y%m%d_%H%M%S}.txt")
rep = open(report_path, "w", encoding="utf-8"); lock = threading.Lock()
def out(s=""):
    with lock: print(s, flush=True); rep.write(s + "\n"); rep.flush()

r.sdk_init()
devs = (r.u3v_device_info_t * 16)(); n = r.discover(devs, 16)
visible = {devs[i].serial.decode(): devs[i].device_index for i in range(n)}
out(f"library sees {n} camera(s): {', '.join(sorted(visible))}")
if args.all: order = sorted(visible)[:4]
else: order = [s for s in args.serials.replace(";", ",").split(",") if s]
missing = [s for s in order if s not in visible]
if not order or missing: out(f"camera(s) not found: {missing or 'none given'}"); sys.exit(2)
out(f"cameras {order}  sequence {args.sequence}  rounds {args.rounds}  frames/phase {args.count}  trigger {args.trigger}  "
    f"buffer {args.buffer}  exposure {args.exposure} us  buffers {args.buffers}  dll {os.environ.get('U3V_CAM_DLL', '(package)')}")

SRC = {"line0": r.IMX296_TRIGGER_SRC_LINE0, "line1": r.IMX296_TRIGGER_SRC_LINE1, "line2": r.IMX296_TRIGGER_SRC_LINE2,
       "line3": r.IMX296_TRIGGER_SRC_LINE3, "software": r.IMX296_TRIGGER_SRC_SOFTWARE}
ACT = {"rising": r.IMX296_TRIGGER_ACT_RISING_EDGE, "falling": r.IMX296_TRIGGER_ACT_FALLING_EDGE}
barrier = threading.Barrier(len(order)) if not args.no_sync else None
def sync():
    if barrier is not None:
        try: barrier.wait(timeout=120)
        except threading.BrokenBarrierError: pass

class Cam:
    def __init__(self, no, serial):
        self.no, self.serial = no, serial; self.cam = r.u3v_camera_p(); self.buf = r.u3v_buffer_t(); self.buf_size = 0
        self.err11 = 0; self.other = 0; self.inc = 0; self.to = 0; self.ok = 0; self.lost = 0; self.phases = 0; self.code = 0
    def say(self, s): out(f"[T{self.no} {self.serial}] {s}")
    def u32(self, fn):
        v = ctypes.c_uint32(); c = fn(self.cam, ctypes.byref(v)); return v.value if c == 0 else f"ERR{c}"
    def chk(self, code, what):
        if code != 0: raise RuntimeError(f"{what} -> {code} ({r.status_str(code)})")
    def alloc(self, size):
        if self.buf_size: r.buffer_free(ctypes.byref(self.buf))
        self.chk(r.buffer_alloc(ctypes.byref(self.buf), size), f"buffer_alloc({size})"); self.buf_size = size
    def run(self):
        try:
            self.chk(r.camera_open(ctypes.byref(self.cam), visible[self.serial]), "camera_open")
            self.chk(r.camera_set_pixel_format(self.cam, r.PFNC_BAYERRG8), "set_pixel_format")
            self.chk(r.camera_set_exposure(self.cam, args.exposure), "set_exposure")
            try: r.camera_set_acq_mode(self.cam, r.IMX296_ACQ_MODE_CONTINUOUS)
            except Exception: pass
            if args.trigger == "off":
                self.chk(r.camera_set_trigger_mode(self.cam, 0), "set_trigger_mode")
            else:
                r.camera_set_trigger_selector(self.cam, r.IMX296_TRIGGER_SEL_FRAME_START)
                self.chk(r.camera_set_trigger_mode(self.cam, 1), "set_trigger_mode")
                self.chk(r.camera_set_trigger_source(self.cam, SRC[args.trigger]), "set_trigger_source")
                if args.trigger != "software": self.chk(r.camera_set_trigger_activation(self.cam, ACT[args.activation]), "set_trigger_activation")
            if args.buffer == "fixed": self.alloc(MAX_PAYLOAD)
            self.say(f"opened, trigger {args.trigger}, grab buffer {'fixed ' + str(MAX_PAYLOAD) if args.buffer == 'fixed' else 'realloc per phase'}")
            sync()
            for rnd in range(1, args.rounds + 1):
                for (w, h) in seq:
                    self.phase(rnd, w, h); sync()
        except Exception as e:
            self.say(f"ERROR {e}"); self.other += 1
            if barrier is not None: barrier.abort()
        finally:
            try: r.camera_stop(self.cam)
            except Exception: pass
            if self.buf_size: r.buffer_free(ctypes.byref(self.buf))
            if self.cam: r.camera_close(self.cam)
    def phase(self, rnd, w, h):
        # one phase: (stopped) -> change ROI -> stream_create -> start -> grab -> stop -> stream_destroy
        ox = (FULL_W - w) // 2 if args.offset_x_centre else 0
        r.camera_set_offset_x(self.cam, 0); r.camera_set_offset_y(self.cam, 0)
        c1 = r.camera_set_width(self.cam, w); c2 = r.camera_set_height(self.cam, h)
        c3 = r.camera_set_offset_x(self.cam, ox) if ox else 0
        pay = [self.u32(r.camera_get_payload_size) for _ in range(3)]
        rw, rh, rox = self.u32(r.camera_get_width), self.u32(r.camera_get_height), self.u32(r.camera_get_offset_x)
        cfg = r.u3v_stream_config_t(args.buffers, args.timeout_ms, 0); st = r.u3v_stream_p()
        self.chk(r.stream_create(ctypes.byref(st), self.cam, ctypes.byref(cfg)), "stream_create")
        pay_after = self.u32(r.camera_get_payload_size)
        if args.buffer == "realloc": self.alloc(int(pay_after) if isinstance(pay_after, int) else MAX_PAYLOAD)
        t0 = time.monotonic(); codes = {}; ok = inc = to = e11 = 0; prev = None; gaps = 0; first = last = None; consecutive_to = 0
        try:
            self.chk(r.camera_start(self.cam), "camera_start")
            next_sw = time.monotonic()
            while ok < args.count:
                if args.trigger == "software":
                    now = time.monotonic()
                    if now < next_sw: time.sleep(next_sw - now)
                    r.camera_send_software_trigger(self.cam); next_sw = time.monotonic() + 1.0 / args.rate
                c = r.stream_grab(st, ctypes.byref(self.buf))
                if c == 0:
                    ok += 1; consecutive_to = 0; bid = self.buf.block_id
                    if first is None: first = bid
                    if prev is not None and bid - prev > 1: gaps += bid - prev - 1
                    prev = last = bid
                elif c == r.U3V_ERR_INCOMPLETE: inc += 1; consecutive_to = 0
                elif c == r.U3V_ERR_TIMEOUT:
                    to += 1; consecutive_to += 1
                    if consecutive_to >= args.max_timeouts: break
                elif c == r.U3V_ERR_BUFFER_TOO_SMALL:
                    e11 += 1
                    self.say(f"  *** -11 BUFFER TOO SMALL  round {rnd} {w}x{h}: buffer.size={self.buf.size} payload announced={pay_after} "
                             f"(before create {pay}) W={rw} H={rh} OX={rox}  at grab #{ok + inc + to + e11}")
                    if e11 >= 3: break
                else:
                    codes[c] = codes.get(c, 0) + 1
                    if sum(codes.values()) >= 5: break
        finally:
            r.camera_stop(self.cam); r.stream_destroy(st)
        dt = time.monotonic() - t0
        self.ok += ok; self.inc += inc; self.to += to; self.err11 += e11; self.lost += gaps; self.phases += 1
        self.other += sum(codes.values())
        flag = ""
        if e11: flag += "  <<< -11"
        if codes: flag += "  <<< errors " + ", ".join(f"{k}:{r.status_str(k)} x{v}" for k, v in codes.items())
        if to and ok < args.count: flag += "  (timeouts: no pulses?)"
        setmsg = "" if (c1 == 0 and c2 == 0 and c3 == 0) else f" set W/H/OX -> {c1}/{c2}/{c3}"
        self.say(f"r{rnd} {w}x{h}: payload {pay[0]} (x3 {'same' if len(set(pay)) == 1 else pay}) after create {pay_after}, "
                 f"W={rw} H={rh} OX={rox}{setmsg} | ok {ok}/{args.count} inc {inc} to {to} blk {first}..{last} gaps {gaps}  {dt:.1f}s{flag}")

cams = [Cam(i, s) for i, s in enumerate(order)]
threads = [threading.Thread(target=c.run, name=f"T{c.no}", daemon=True) for c in cams]
for t in threads: t.start()
for t in threads: t.join()
out("")
out("summary (all rounds):")
code = 0; any_ok = False
for c in cams:
    out(f"  T{c.no} {c.serial}: phases {c.phases}  frames ok {c.ok}  incomplete {c.inc}  timeouts {c.to}  block-id gaps {c.lost}  "
        f"-11: {c.err11}  other errors: {c.other}")
    if c.err11 or c.other: code = 3
    if c.ok: any_ok = True
if not any_ok: code = 2
out(f"report: {report_path}   exit code {code}")
r.sdk_shutdown(); rep.close(); sys.exit(code)
