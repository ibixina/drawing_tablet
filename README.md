# drawing_tablet

Turns an Android tablet with a stylus into a low-latency USB drawing tablet for macOS.

Built and tested with a MacBook Air (Apple M5) and a Samsung Galaxy Tab S6 Lite (SM-P613).

## How it works

- Connects over USB using `adb reverse` on two local TCP sockets (one for video, one for input) with `TCP_NODELAY`.
- Mirrors a 1:1 physical-scale section of your Mac screen using each display's real dimensions/DPI, so things look the same size on both screens.
- Mac captures with ScreenCaptureKit, crops with Metal, and encodes H.264 Constrained Baseline with VideoToolbox.
- Tablet decodes directly to a `SurfaceView` using hardware `MediaCodec` (28 KB APK, no third-party dependencies).
- Only stylus input draws (with pressure, tilt, and hover). Fingers pan the viewport.

## Controls

- **S Pen / Stylus**: draw, hover, and erase.
- **Finger drag**: pan the visible section of your Mac screen.
- **Finger double-tap in any corner**: snap the view to that corner (top-left, top-right, bottom-left, bottom-right).
- **Two-finger tap**: lock or unlock the current view position (disables panning and corner snaps while locked).

## Requirements

- macOS 13+ with Command Line Tools (`clang`)
- Android tablet with USB debugging enabled (on Samsung One UI, turn off Auto Blocker if USB debugging is grayed out)
- `adb`, Android SDK command-line tools (API 35 platform, build-tools 34.0.0), and JDK 17

Override tool paths in the `Makefile` or environment with `JDK_HOME`, `SDK_ROOT`, `BUILD_TOOLS`, `ANDROID_JAR`, and `ADB` if yours are installed somewhere else.

## Build and run

```sh
make all
make test
make install
make run
```

On the first run, grant **DrawingTablet** permission under **System Settings -> Privacy & Security** for:

1. **Screen Recording**
2. **Accessibility**

You can run the Mac host with `--test-pattern --stats-log` to test streaming and input without granting Screen Recording.
