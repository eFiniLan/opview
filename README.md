<p align="center">
  <img src="assets/logo.png" width="128" alt="opview">
</p>

# opview

[繁體中文](README_zh-TW.md) | **English**

opview shows [openpilot](https://github.com/commaai/openpilot)'s driving view live on your phone: road video, predicted path, lane lines, lead car and alerts, plus a dashboard, driving alerts and a voice assistant. It runs on Android, in English and Traditional Chinese.

> The display and alerts are for reference only. The driver is always responsible. opview is not an official comma.ai product.

## Features

- **Driving view:** dashboard, stock openpilot, or dashboard with an info box, in portrait and landscape.
- **Landscape HUD:** Jimmy, Style 1, Style 2 and Style 3.
- **3D road view:** detects nearby vehicles on the phone and draws them on a three-lane 3D road (Android).
- **Driving alerts:** lead car moving, green light, stop timer, close-range warning and cruise disengaged, with Google voice or a tone.
- **AI voice assistant:** take screenshots, record, ask for speed, weather or the current road, or find nearby places in Google Maps. Gemini answers other questions with your own free API key.
- **Outside the app:** keeps the connection and alert sounds in the background, with an optional floating window.
- **More:** find my car, car model selection, color themes and in-app updates.

## Language

opview follows the phone's system language: Traditional Chinese on Chinese systems, English on all others. To choose one yourself, tap the globe on the home screen, or go to Display settings → Language & tools → Display language.

## Install

1. Download the APK from [Releases](https://github.com/eFiniLan/opview/releases) (Android 5.0 or later).
2. Put the phone and the comma on the same Wi-Fi, or connect the comma to the phone's hotspot.
3. Turn on opview on the comma: `OpviewEnabled` on sunnypilot-based branches, `dp_dev_opview` on dragonpilot-based ones.
4. Open opview and tap "Enter opview" once it finds the comma.

To add opview support to another openpilot branch, see the [porting guide](OPVIEW_PORTING_zh-TW.md) (in Chinese) and the reference code in `docs/comma_reference/`.

## Requirements on the comma

The comma's `webrtcd` must be reachable from the local network on port 5001. Car model selection also uses port 5088.

**Enabling webrtcd on stock openpilot:**

In `selfdrive/manager/process_config.py`, find the `webrtcd` and `stream_encoderd` entries and change their condition from `notcar` to `or_(notcar, only_onroad)`:
```python
PythonProcess("webrtcd", "system.webrtc.webrtcd", or_(notcar, only_onroad)),
NativeProcess("stream_encoderd", "system/loggerd", ["./encoderd", "--stream"], or_(notcar, only_onroad)),
```

**Fixing audio device error (ALSA "Device unavailable"):**

If you see a `500` error when connecting with a traceback mentioning `pa_linux_alsa.c` and `OSError: [Errno -9985] Device unavailable`, webrtcd is failing to open an audio input device. To fix this, in `system/webrtc/webrtcd.py`, wrap the audio stream initialization in a try/except:
```python
# around line 144, change:
builder.add_audio_stream(AudioInputStreamTrack() if not debug_mode else AudioStreamTrack())

# to:
try:
    builder.add_audio_stream(AudioInputStreamTrack() if not debug_mode else AudioStreamTrack())
except OSError:
    pass
```

## Build

Requires Flutter 3.38.x.

```bash
flutter pub get
flutter analyze --no-fatal-infos
flutter test --exclude-tags golden
flutter build apk --release
```

### Release signing

Set these repository secrets so that new versions install over the old one and in-app updates work. Without them every build uses a different temporary key.

| Secret | Content |
|---|---|
| `ANDROID_KEYSTORE_BASE64` | keystore file, base64 |
| `ANDROID_KEYSTORE_PASSWORD` | keystore password |
| `ANDROID_KEY_ALIAS` | key alias |
| `ANDROID_KEY_PASSWORD` | key password; optional if it equals the keystore password |

### Release

```bash
scripts/release.sh          # bump patch; also: minor, major or X.Y.Z
```

This updates the version, tags and pushes. GitHub Actions then builds the APK and creates the release.

## License

Copyright (c) 2026, Rick Lan ([eFiniLan/opview](https://github.com/eFiniLan/opview)). **Non-commercial use only**; keep the copyright notice when you modify or share it. See [LICENSE](LICENSE), [THIRD_PARTY_LICENSES](THIRD_PARTY_LICENSES) and `assets/licenses/`.
