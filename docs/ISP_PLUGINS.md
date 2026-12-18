# openu3v ISP plugins

Colour processing for openu3v: turns the raw Bayer image of a colour camera
into an RGB image. The package contains three plugins:

| Plugin | What it does |
|---|---|
| `u3v_isp_color` | Bayer to RGB conversion, white balance (manual or one-shot auto), RGB gains and offsets, levels |
| `u3v_gamma` | Gamma correction |
| `u3v_ccm` | 3x3 colour correction matrix |

The plugins need openu3v 3.0.2 or later (the SDK package or the Python
package for the same platform). Mono cameras are not affected: the plugins
pass mono images through unchanged.

## Supported platforms

| Package | Platform | Plugin files |
|---|---|---|
| `windows-x64` | Windows 10/11, 64-bit | `*.dll` |
| `linux-x64` | Linux x86_64 | `*.so` |
| `linux-arm64` | Linux aarch64 (Raspberry Pi 5, Jetson) | `*.so` |
| `macos-arm64` | macOS, Apple silicon | `*.dylib` |
| `macos-x64` | macOS, Intel | `*.dylib` |

Use the package that matches the openu3v package you already have.

## Directory layout

```
openu3v-isp-plugins-<version>-<platform>/
  plugins/      the three plugin libraries
  README.md     this file
  LICENSE       openu3v ISP Plugins Binary License
  NOTICE
```

## Viewer

Copy the `plugins` folder next to the viewer executable:

| Platform | Copy `plugins/` to |
|---|---|
| Windows | `openu3v-<version>-windows-x64/bin/plugins/` |
| Linux | `openu3v-<version>-linux-<arch>/bin/plugins/` |
| macOS | `openu3v-<version>-macos-<arch>/bin/u3v_viewer.app/Contents/MacOS/plugins/` |

Or set the environment variable `U3V_PLUGIN_DIR` to the `plugins` folder
before starting the viewer.

Connect a colour camera and start the preview. The image is shown in colour,
and the parameter panel has a **Processing plugins** group with the controls
of each plugin. Click **White Balance** with a neutral (white or grey) area
in view to set the white balance once.

To go back to the raw image, remove or rename the `plugins` folder.

## Python

Copy the `plugins` folder to `u3v_cam/_libs/<platform>/plugins/` in the
openu3v Python package, or pass its path to `enable_color()`:

```python
import u3v_cam

with u3v_cam.Camera() as cam:
    cam.enable_color()                 # or cam.enable_color("/path/to/plugins")
    cam.start()
    frame = cam.read_frame()           # (H, W, 3) RGB8 for a colour camera
    cam.auto_white_balance()           # one-shot white balance on the next frame
    frame = cam.read_frame()
    frame = cam.read_frame()
    cam.stop()
```

Other settings:

```python
cam.set_white_balance(1.5, 1.0, 1.6)        # fixed red / green / blue gains
cam.set_color_param("gamma.enabled", True)
cam.set_color_param("gamma.value", 2.2)       # higher = brighter
```

Raw images saved earlier can be converted offline with `u3v_cam.Processor`:

```python
import numpy as np
import u3v_cam

raw = np.load("frame.npy")                  # (H, W) uint8 Bayer image
with u3v_cam.Processor("/path/to/plugins") as isp:
    rgb = isp.process(raw, u3v_cam.PFNC_BAYERRG8)
```

## C / C++

```c
#include <u3v/u3v_sdk.h>

u3v_pipeline_t *pipe = NULL;
u3v_pipeline_create(&pipe);
u3v_pipeline_load_dir(pipe, "path/to/plugins");   /* loads all three */
u3v_stream_set_pipeline(stream, pipe);            /* stream from u3v_stream_create */

u3v_buffer_t frame;
u3v_stream_grab_view(stream, &frame);             /* RGB8 for a colour camera */
/* frame.data stays valid until the next grab; do not free it */

/* Settings, for example one-shot white balance (plugin 0 = u3v_isp_color): */
uint8_t on = 1;
u3v_pipeline_plugin_param_set(pipe, 0, "rgb.enabled", &on);
u3v_pipeline_plugin_param_set(pipe, 0, "rgb.white_balance", NULL);

/* At the end: detach before destroying the pipeline. */
u3v_stream_set_pipeline(stream, NULL);
u3v_pipeline_destroy(pipe);
```

`u3v_pipeline_plugin_param_count()` and `u3v_pipeline_plugin_param_get()`
list every setting a plugin offers, with its type, range and default.

## Settings

| Plugin | Setting | Type | Default |
|---|---|---|---|
| `u3v_isp_color` | `demosaic.algorithm` | enum: 0 Simple (2x2), 1 Interpolation (3x3) | 0 |
| | `demosaic.pattern` | enum: 0 BayerGR, 1 BayerRG, 2 BayerGB, 3 BayerBG, 4 Auto (from the camera) | 4 |
| | `rgb.enabled` | bool | off |
| | `rgb.red_gain`, `rgb.green_gain`, `rgb.blue_gain` | float 0.0 to 4.0 | 1.0 |
| | `rgb.red_offset`, `rgb.green_offset`, `rgb.blue_offset` | int -255 to 255 | 0 |
| | `rgb.white_balance` | button: one-shot auto white balance | |
| | `rgb.reset` | button: gains 1.0, offsets 0 | |
| | `histogram.enabled` | bool | off |
| | `histogram.dark_point`, `histogram.light_point` | 0 to 255 | 0, 255 |
| | `histogram.auto_configure` | button | |
| `u3v_gamma` | `gamma.enabled` | bool | off |
| | `gamma.value` | float 0.1 to 4.0 (higher = brighter) | 2.2 |
| `u3v_ccm` | `ccm.enabled` | bool | off |
| | `ccm.matrix` | 3x3 float, row-major | identity |
| | `ccm.reset` | button: back to identity | |

## Troubleshooting

| Symptom | Check |
|---|---|
| The image is still grey and patterned | The `plugins` folder is in the wrong place, or the package is for another platform. Use `U3V_PLUGIN_DIR` to point at it directly. |
| No **Processing plugins** group in the viewer | Same as above; the group appears only when the plugins load. |
| Colours have a cast | Run the one-shot white balance with a neutral area in view, under the light you will use. |
| Linux/macOS: the plugins do not load | The files must keep their `.so` / `.dylib` extension. On macOS, if the files were downloaded with a browser, run `xattr -dr com.apple.quarantine plugins`. |
