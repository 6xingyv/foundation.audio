$NDK_PATH = "C:\Environments\Android\SDK\ndk\29.0.14206865"
$LLVM_BIN = "$NDK_PATH\toolchains\llvm\prebuilt\windows-x86_64\bin"
$env:PATH = "$LLVM_BIN;$env:PATH"
$env:LIBCLANG_PATH = "$LLVM_BIN"
$targets = @(
     @{target="aarch64-linux-android"; abi="arm64-v8a"},
     @{target="armv7-linux-androideabi"; abi="armeabi-v7a"},
     @{target="x86_64-linux-android"; abi="x86_64"}
)
foreach ($t in $targets) {
     $current_abi = $t.abi
     $current_target = $t.target
     Write-Host ">>> 正在编译 ABI: $current_abi ($current_target)..." -ForegroundColor Cyan

     # 设置当前 ABI 对应的 FFmpeg 路径
     $env:FFMPEG_DIR = "E:\mocha\accompanist\music-foundation\ffmpeg-android-build\$current_abi"

     # 执行编译 (去掉了过滤，以便看到错误原因)
     cargo ndk -t $current_target --platform 26 build --release --package jni-bridge

     # 检查上一步 Cargo 命令是否成功执行
     if ($?) {
         $src = "E:\mocha\accompanist\music-foundation\target\$current_target\release\libjni_bridge.so"
         $dst = "E:\mocha\accompanist\music-foundation\jniLibs\$current_abi"

         # 确保目标目录存在
         if (!(Test-Path $dst)) { New-Item -ItemType Directory -Path $dst -Force | Out-Null }

         Copy-Item $src $dst -Force
         Write-Host "OK: $current_abi 编译并拷贝完成`n" -ForegroundColor Green
     } else {
         Write-Host "ERROR: $current_abi 编译失败，请检查上方日志！`n" -ForegroundColor Red
         break
     }
}