# foundation.audio

Rust workspace 音频引擎（解码/重采样走 FFmpeg，Android 侧经 `jni-bridge` 供
clef 使用）。本仓库是公开 HTTPS 仓库，clone 无需 foundation 部署密钥；密钥
只用于私有的 `clef` / `accompanist-lyrics-ui`。

## 签出

```sh
git clone https://github.com/6xingyv/foundation.audio audio
cd audio
# third_party/ffmpeg 是 FFmpeg release/8.1 子模块，必须初始化
git submodule update --init third_party/ffmpeg
```

## 构建

Android 构建由 Gradle 统一驱动。Windows 主机上的 Gradle/Cargo 负责 JNI，
FFmpeg 则在 WSL 的 ext4 工作区内使用 Linux NDK 编译，避免从 `/mnt/*`
直接构建时的性能和 CRLF 问题。

`local.properties`（不提交）：

```properties
sdk.dir=C\:\\Environments\\Android\\SDK
ffmpeg.wsl.sdkDir=/home/simon/Android/Sdk
ffmpeg.wsl.distro=Ubuntu
ffmpeg.wsl.workRoot=~/.cache/foundation-audio
```

构建全部三个 ABI 的 FFmpeg 和 JNI：

```powershell
.\gradlew.bat buildAndroidNative
```

Linux 主机使用 `./gradlew buildAndroidNative`。产物位于
`ffmpeg-android-build/<abi>/` 和 `jniLibs/<abi>/`。

桌面 Windows 开发仍可加载 `env-desktop.ps1`，它与 Android 构建无关。

## 已知问题

- Gradle 会把固定的 FFmpeg commit 签出到 WSL 原生文件系统后再编译，
  Windows 工作树中的 CRLF 不会进入构建。
- clef 的 `:app:compileRustAndroid` 依赖本仓库位于
  `6xingyv/foundation/audio`，且 `ffmpeg-android-build/<abi>/` 已产出；
  缺失时 clef 报 `FFmpeg Android build missing at …`。
