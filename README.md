# foundation.audio

Rust workspace 音频引擎（解码/重采样走 FFmpeg，Android 侧经 `jni-bridge` 供
clef 使用）。本仓库是公开 HTTPS 仓库，clone 无需 foundation 部署密钥；密钥
只用于私有的 `clef` / `accompanist-lyrics-ui`。

## 签出

```sh
git clone https://github.com/6xingyv/foundation.audio audio
cd audio
# ffmpeg-src 是子模块（FFmpeg release/8.1，公开仓库），必须初始化，
# 否则 build-android.sh 直接失败
git submodule update --init ffmpeg-src
```

## 构建

宿主机（用 brew/系统 FFmpeg）：

```sh
cargo test --workspace
cargo clippy -p source -p jni-bridge -p engine
```

Android 交叉编译（先 `export ANDROID_NDK_HOME=…`）：

```sh
./build-android.sh    # 交叉编译 FFmpeg 到 ffmpeg-android-build/<abi>/ 并构建 JNI
```

Windows 用 `build.ps1` / `env-desktop.ps1`。

## 已知问题

- **Windows Git + WSL 的 CRLF**：Git for Windows（autocrlf）签出的
  `ffmpeg-src` 里 shell 脚本带 CRLF，WSL/MSYS 下 `configure` 报
  `required file not found`（shebang 带 `\r`）或 `bad variable name`。
  `build-android.sh` 会在 WSL/MSYS 构建时临时归一化 FFmpeg 的 `configure`
  和已知 `ffbuild/*.sh` 辅助脚本，并在退出时还原；若错误来自其他脚本，
  在 WSL 侧执行 `git config core.autocrlf false` 后重新签出子模块。
- clef 的 `:app:compileRustAndroid` 依赖本仓库位于
  `6xingyv/foundation/audio`，且 `ffmpeg-android-build/<abi>/` 已产出；
  缺失时 clef 报 `FFmpeg Android build missing at …`。
