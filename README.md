<h1>
    foundation.audio
</h1>

<a href="https://github.com/6xingyv/foundation.audio/stargazers">
    <img src="https://img.shields.io/github/stars/6xingyv/foundation.audio?style=social" alt="Stars">
</a>
<a href="https://github.com/6xingyv/foundation.audio/releases/latest">
    <img src="https://img.shields.io/badge/Releases-Github-white.svg" alt="Github Releases">
</a>
<a href="https://t.me/mocha_pot">
    <img src="https://img.shields.io/badge/Telegram-Community-blue?logo=telegram" alt="Telegram">
</a>

The Zig audio engine, built for Bell across Android, Desktop, and iOS.

## ✨ Highlights

- **Pull-based Audio Graph**: Written in Zig (`0.17.0`) with deterministic buffer pooling, presentation clock tracking, and real-time DSP (EQ, ReplayGain, loudness, time-stretch, pitch shift, stem-aware mixing).
- **Dynamic FFmpeg Decoding**: Separate dynamically linked LGPL FFmpeg (`release/8.1`) for lossless and compressed formats, progressive/seekable callback sources, and gapless playback.
- **Transitions & Spatial Audio**: Crossfade and AutoMix scheduling, multichannel speaker output, IAMF, TrueHD/OAMD, E-AC-3 JOC, and binaural HRTF rendering with head-tracking support.
- **Native Bridges**: Stable Android JNI (`libjni_bridge.so`), Desktop C ABI (`zig/include/foundation_audio.h`), and iOS static XCFramework.

## 📄 License

FFmpeg is built and distributed strictly as separate LGPLv2.1 dynamically linked shared libraries (with GPL, nonfree, version3, and static builds disabled). See [FFMPEG-NOTICE.txt](./zig/FFMPEG-NOTICE.txt) for build provenance, source archive, and redistribution requirements.

Third-party component notices are included under `zig/vendor/MINIAUDIO-LICENSE`, `zig/src/decode/truehd/`, `zig/src/decode/eac3_joc/`, and `third_party/sadie-ii-model/`. Optional JOC evaluation assets are never bundled by default; see [JOC build modes](./zig/src/decode/eac3_joc/README.md#bundle-in-a-build).

## 🤝 Contributing

Contributions are welcome! Before making changes, review the design and integration notes:

- [Architecture](./docs/architecture.md)
- [Spatial Graph](./docs/spatial-graph.md) & [HRTF Model](./docs/spatial-hrtf-model.md)
- [Output Route Integration](./docs/output-route-integration.md) & [Head Pose Integration](./docs/head-pose-integration.md)
- [Spatial Validation](./docs/spatial-validation.md)

## 🧑‍💻 Dev, Build

Clone the repository with the pinned FFmpeg submodule and install Zig `0.17.0` (matching `.zig-version`):

```sh
git clone https://github.com/6xingyv/foundation.audio.git
cd foundation.audio
git submodule update --init third_party/ffmpeg
```

On Windows, you can install the SHA-256 verified Zig toolchain with:

```powershell
pwsh tools/setup-zig.ps1
```

### Android (JNI + Shared FFmpeg)

Configure `local.properties` (untracked) for your Android SDK and WSL FFmpeg build environment:

```properties
sdk.dir=C\:\\Environments\\Android\\SDK
ffmpeg.wsl.sdkDir=/home/simon/Android/Sdk
ffmpeg.wsl.distro=Ubuntu
ffmpeg.wsl.workRoot=~/.cache/foundation-audio
```

Build the LGPL FFmpeg shared libraries (first time or when FFmpeg changes) and the three Android ABIs (`arm64-v8a`, `armeabi-v7a`, `x86_64`):

```powershell
.\gradlew.bat buildAndroidNative -PrebuildFfmpeg
```

For ordinary Zig changes (reusing cached FFmpeg builds):

```powershell
.\gradlew.bat buildAndroidNative
```

To package and verify a release distribution (libraries, notices, and matching FFmpeg source tarball):

```powershell
.\gradlew.bat packageAudioDistribution
python tools/verify-native.py --ndk C:/Environments/Android/SDK/ndk/29.0.14206865 --release off --artifact build/distributions/foundation-audio-zig-android.zip
```

> Pass `-Pjoc.mode=evaluation` only for private local testing; evaluation builds cannot be packaged for distribution.

### Desktop (Windows / C ABI)

```powershell
.\tools\build-ffmpeg-windows.ps1
$env:PATH = "$PWD\ffmpeg-windows-shared\bin;" + $env:PATH
.\tools\zig.ps1 build test integration -Dffmpeg=ffmpeg-windows-shared -Doptimize=ReleaseSafe
```

The desktop C ABI is declared in [zig/include/foundation_audio.h](./zig/include/foundation_audio.h).

### iOS

Build the static device library and XCFramework on macOS with Xcode:

```sh
./tools/build-ios-device.sh
python3 tools/package-ios-xcframework.py
```
