# openu3v

A C library and Python package for USB3 Vision industrial cameras, with a Qt
viewer. It discovers cameras, configures the image and trigger settings, and
receives frames at full bus speed, on Windows, Linux and macOS.

This repository hosts the openu3v binary packages and user guides.

- Plain C API with a single header (`u3v_sdk.h`) and a Python package
  (`u3v_cam`) on top of the same library
- Free-run, software trigger and hardware trigger (Line inputs)
- Several cameras at once, each streaming independently
- Frame completeness checks: torn or short frames are reported, never
  returned as good images
- Automatic recovery when a free-running camera stops sending
- Processing plugins (demosaic, colour, custom processing) loaded at run time
  through a small, stable plugin interface

## Download

Get the latest packages from the
[releases page](https://github.com/anonymouselojz/openu3v-releases/releases/latest).

| Package | Platform |
|---|---|
| `openu3v-<version>-windows-x64.zip` | Windows 10 / 11, x64 |
| `openu3v-<version>-linux-x64.tar.gz` | Linux x64 (glibc 2.35 or later, e.g. Ubuntu 22.04+, Debian 12+) |
| `openu3v-<version>-linux-arm64.tar.gz` | Linux arm64: Raspberry Pi 5 (64-bit OS), NVIDIA Jetson (JetPack 6) |
| `openu3v-<version>-macos-arm64.zip` | macOS 12 or later on Apple silicon |
| `openu3v-<version>-macos-x64.zip` | macOS 12 or later on Intel |
| `openu3v-<version>-python.zip` | Python 3.8+ package with the native library for all five platforms |

`SHA256SUMS.txt` on each release lists the checksum of every package.

Each native package contains:

- `bin/`: the camera viewer `u3v_viewer`, the example programs and, on
  Windows, the library
- `lib/`: the library
- `include/`: the public headers
- `examples/`: the example sources
- `docs/`: the library and trigger guides
- the license files

## Supported cameras

| Camera | Status |
|---|---|
| [InnoMaker U3V-CAM-IMX296-M](https://www.inno-maker.com/product/u3v-imx296-gs/) (Sony IMX296 global shutter, mono) | Verified, tested on every release |
| [InnoMaker U3V-CAM-IMX296-C](https://www.inno-maker.com/product/u3v-cam-imx296-c/) (Sony IMX296 global shutter, colour) | Verified, tested on every release |
| [InnoMaker U3V-CAM-GMAX4002-M](https://www.inno-maker.com/product/u3v-cam-gmax4002-m/) (Gpixel GMAX4002 global shutter, mono) | Verified |
| [InnoMaker U3V-CAM-GMAX4002-C](https://www.inno-maker.com/product/u3v-cam-gmax4002-c/) (Gpixel GMAX4002 global shutter, colour) | Verified |

Using a camera that is not listed? Open an
[issue](https://github.com/anonymouselojz/openu3v-releases/issues) with the
camera model.

## Platforms

| OS | Architectures |
|---|---|
| Windows 10 / 11 | x64 |
| Linux (glibc) | x64, arm64 (Raspberry Pi 5, Jetson) |
| macOS | arm64, x64 |

## Getting started

**Windows:** install the WinUSB driver for the camera once with
[Zadig](https://zadig.akeo.ie/) (see
[docs/WINUSB_DRIVER_INSTALL.md](docs/WINUSB_DRIVER_INSTALL.md)), then run
`bin\u3v_viewer.exe`.

**Linux:** install libusb and the Qt 6 runtime, and the udev rule included in
the package, then run `bin/u3v_viewer`:

```
sudo apt install libusb-1.0-0 libqt6widgets6 libqt6openglwidgets6
sudo cp 99-u3v.rules /etc/udev/rules.d/ && sudo udevadm control --reload-rules
```

**macOS:** nothing to install; open `bin/u3v_viewer.app`. On first launch,
right-click the app and choose Open.

**Python:** unzip the Python package, run `pip install numpy`, add the folder
to `PYTHONPATH`, and run `python examples/basic_capture.py`.

## Quick start

### C

```c
#include <u3v/u3v_sdk.h>

u3v_sdk_init();

u3v_camera_t *cam = NULL;
u3v_camera_open(&cam, 0);                       /* first camera */
u3v_camera_set_pixel_format(cam, PFNC_MONO8);
u3v_camera_set_exposure(cam, 10000);            /* microseconds */
u3v_camera_set_acq_mode(cam, U3V_ACQ_MODE_CONTINUOUS);

uint32_t payload = 0;
u3v_camera_get_payload_size(cam, &payload);

u3v_stream_t *stream = NULL;
u3v_stream_config_t cfg = { .num_buffers = 4, .timeout_ms = 5000, .transfer_size = 0 };
u3v_stream_create(&stream, cam, &cfg);

u3v_buffer_t buf;
u3v_buffer_alloc(&buf, payload);

u3v_camera_start(cam);
if (u3v_stream_grab(stream, &buf) == U3V_OK)
    u3v_buffer_save(&buf, "frame.pgm");
u3v_camera_stop(cam);

u3v_buffer_free(&buf);
u3v_stream_destroy(stream);
u3v_camera_close(cam);
u3v_sdk_shutdown();
```

Every call returns a `u3v_status_t`; check it in real code, as
`examples/basic_capture.c` in the package does. Link with `u3v_cam.lib`
(Windows) or `-lu3v_cam` (Linux, macOS).

### Python

```python
import u3v_cam

print(u3v_cam.list_cameras())

with u3v_cam.Camera(index=0) as cam:
    cam.exposure_us = 10000
    cam.start()
    frame = cam.read_frame()        # numpy array
    cam.stop()
```

## Documentation

- [docs/DLL_USAGE.md](docs/DLL_USAGE.md): library integration guide (C and Python)
- [docs/TRIGGER_USAGE.md](docs/TRIGGER_USAGE.md): software and hardware trigger
  ([中文](docs/TRIGGER_USAGE.zh-CN.md))
- [docs/PYTHON_USAGE.md](docs/PYTHON_USAGE.md): Python package
- [docs/FRAME_LOSS_TESTING.md](docs/FRAME_LOSS_TESTING.md): frame-loss and throughput tests
- [docs/WINUSB_DRIVER_INSTALL.md](docs/WINUSB_DRIVER_INSTALL.md): Windows driver installation
- [examples/multi-camera](examples/multi-camera): multi-camera free-run and trigger test scripts (Python and PowerShell)

## Processing plugins

Plugins are shared libraries that the library loads at run time and runs on
every frame. They are written against the public interface in
`include/u3v/u3v_plugin.h` and may be distributed under any license.

Colour processing for colour cameras is provided by plugins that are
distributed separately. Without them, colour cameras deliver the raw Bayer
image, which you can convert with your own code.

## Support

Questions and bug reports:
[issues](https://github.com/anonymouselojz/openu3v-releases/issues). Please
include the output of `u3v_get_version()` (Python: `u3v_cam.sdk_version()`).

## License

- Packages from 3.0.3 onward: free to use, including commercially, and to
  redistribute unmodified; see [LICENSE](LICENSE)
- Packages 3.0.0 to 3.0.2: the license files included in each package
- Example programs: MIT
- Third-party components: see [NOTICE](NOTICE)

USB3 Vision is a trademark of the Association for Advancing Automation (A3).
GenICam is a trademark of the European Machine Vision Association (EMVA).
openu3v is an independent project and is not certified by or affiliated with
either organisation.
