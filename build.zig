const std = @import("std");

pub fn build(b: *std.Build) void {
    if (!std.mem.eql(u8, @import("builtin").zig_version_string, std.mem.trim(u8, @embedFile(".zig-version"), "\r\n ")))
        @panic("Use the compiler pinned in .zig-version");
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const android = target.result.abi.isAndroid();
    const ios = target.result.os.tag == .ios;
    if (ios and (target.result.cpu.arch != .aarch64 or target.result.abi != .none))
        @panic("Foundation's iOS output target requires an arm64 device, not a simulator");
    const apple_sdk_arg = b.option([]const u8, "apple-sdk", "Path to an authorized Apple SDK");
    const ios_sdk = if (ios)
        apple_sdk_arg orelse b.graph.environ_map.get("SDKROOT") orelse @panic("An iPhoneOS SDK is required: -Dapple-sdk=<path>")
    else
        null;
    const ios_clang = if (ios)
        b.option([]const u8, "ios-clang", "Clang executable with arm64 iPhoneOS support") orelse "clang"
    else
        null;
    const android_ndk = if (android) b.option([]const u8, "ndk", "Android NDK directory") orelse @panic("Android builds require -Dndk=<path>") else null;
    const tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("zig/src/tests.zig"),
        .link_libc = target.result.os.tag == .windows,
        .target = target,
        .optimize = optimize,
    }) });
    b.step("test", "Run portable audio behavior tests").dependOn(&b.addRunArtifact(tests).step);
    const benchmark = b.addExecutable(.{ .name = "audio-graph-benchmark", .root_module = b.createModule(.{
        .root_source_file = b.path("zig/src/benchmark.zig"),
        .target = target,
        .optimize = .ReleaseFast,
    }) });
    b.step("benchmark", "Measure block execution for the playback graph").dependOn(&b.addRunArtifact(benchmark).step);
    const ffmpeg = b.option([]const u8, "ffmpeg", "FFmpeg prefix containing include and lib") orelse
        b.graph.environ_map.get("FFMPEG_DIR") orelse
        (if (ios) @panic("iOS requires matching device FFmpeg headers: -Dffmpeg=<prefix>") else if (b.graph.host.result.os.tag == .windows) "ffmpeg-windows-shared" else "/usr");
    const root = b.addModule("foundation_audio", .{
        .root_source_file = b.path("zig/src/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .strip = b.option(bool, "strip", "Strip debug information") orelse android,
    });
    const native_header = if (android)
        androidNativeHeader(b, target, ffmpeg, android_ndk.?)
    else if (ios)
        iosNativeHeader(b, target, ffmpeg, ios_sdk.?, ios_clang.?)
    else
        b.path("zig/include/native.h");
    const native = b.addTranslateC(.{ .root_source_file = native_header, .target = target, .optimize = optimize, .link_libc = !android and !ios });
    native.addIncludePath(.{ .cwd_relative = b.pathJoin(&.{ ffmpeg, "include" }) });
    native.addIncludePath(b.path("zig/include"));
    root.addImport("native", native.createModule());
    root.addIncludePath(.{ .cwd_relative = b.pathJoin(&.{ ffmpeg, "include" }) });
    if (!ios) root.addLibraryPath(.{ .cwd_relative = b.pathJoin(&.{ ffmpeg, "lib" }) });
    root.addIncludePath(b.path("zig/vendor"));
    root.addIncludePath(b.path("zig/include"));
    // A Mach-O .a cannot contain nested FFmpeg .a files. The app links the
    // four matching archives explicitly, after the Foundation archive.
    if (!ios) for ([_][]const u8{ "avformat", "avcodec", "swresample", "avutil" }) |name| {
        if (android) {
            // Explicit shared object: never silently fall back to a .a archive.
            root.addObjectFile(.{ .cwd_relative = b.pathJoin(&.{ ffmpeg, "lib", b.fmt("lib{s}.so", .{name}) }) });
        } else if (target.result.os.tag == .windows) {
            // Import archive contains DLL thunks, not FFmpeg implementation.
            root.addObjectFile(.{ .cwd_relative = b.pathJoin(&.{ ffmpeg, "lib", b.fmt("lib{s}.dll.a", .{name}) }) });
        } else {
            root.linkSystemLibrary(name, .{ .preferred_link_mode = .dynamic, .search_strategy = .no_fallback });
        }
    };
    const apple_head_motion = b.option(bool, "apple-head-motion", "Build the Core Motion headset bridge (Apple SDK and host motion purpose string required)") orelse ios;
    const explicit_joc = b.option([]const u8, "joc-asset", "Prepared, authorized ETSI JOC asset to embed in the native library");
    const JocMode = enum { off, evaluation, distribution };
    const joc_mode = b.option(JocMode, "joc-mode", "Embedding authorization: off (default), evaluation, or distribution") orelse .off;
    // Never infer redistribution permission from a file left in the checkout.
    const joc_asset: ?std.Build.LazyPath = switch (joc_mode) {
        .off => if (explicit_joc != null) @panic("Specify -Djoc-mode=evaluation or distribution with -Djoc-asset") else null,
        .evaluation => if (explicit_joc) |path| .{ .cwd_relative = path } else b.path(".local-assets/joc/etsi.bin"),
        .distribution => .{ .cwd_relative = explicit_joc orelse @panic("Distribution requires an explicit, authorized -Djoc-asset") },
    };
    if (joc_asset) |path| root.addAnonymousImport("joc_asset", .{ .root_source_file = path });
    const build_options = b.addOptions();
    build_options.addOption(bool, "bundled_joc", joc_asset != null);
    build_options.addOption(bool, "apple_head_motion", apple_head_motion);
    root.addOptions("build_options", build_options);
    if (apple_head_motion) {
        if (target.result.os.tag != .macos and target.result.os.tag != .ios)
            @panic("-Dapple-head-motion requires a macOS or iOS target");
        const apple_sdk = apple_sdk_arg orelse b.graph.environ_map.get("SDKROOT") orelse
            @panic("Set -Dapple-sdk to the Xcode SDK path or export SDKROOT");
        if (ios) {
            root.addObjectFile(iosObject(b, target, optimize, apple_sdk, ios_clang.?, "zig/apple_head_motion.m", "ios-motion.o", &.{}));
        } else {
            root.addSystemFrameworkPath(.{ .cwd_relative = b.pathJoin(&.{ apple_sdk, "System", "Library", "Frameworks" }) });
            root.addLibraryPath(.{ .cwd_relative = b.pathJoin(&.{ apple_sdk, "usr", "lib" }) });
            root.addCSourceFile(.{ .file = b.path("zig/apple_head_motion.m"), .flags = &.{ "-isysroot", apple_sdk, "-fobjc-arc", "-fblocks" } });
            root.linkSystemLibrary("objc", .{});
            root.linkFramework("Foundation", .{});
            root.linkFramework("CoreMotion", .{});
        }
    }
    const ios_litert = b.option([]const u8, "ios-litert-include", "Optional authorized iPhoneOS LiteRT C include directory");
    if (ios_litert != null and !ios) @panic("-Dios-litert-include requires iPhoneOS");
    if (ios) {
        const lite_flags: []const []const u8 = if (ios_litert) |headers|
            &.{ "-DFA_IOS_WITH_LITERT=1", "-I", headers }
        else
            &.{};
        root.addObjectFile(iosObject(b, target, optimize, ios_sdk.?, ios_clang.?, "zig/ios/separator_litert.c", "ios-lite.o", lite_flags));
        root.addObjectFile(iosObject(b, target, optimize, ios_sdk.?, ios_clang.?, "zig/device.c", "ios-device.o", &.{}));
        root.addObjectFile(iosObject(b, target, optimize, ios_sdk.?, ios_clang.?, "zig/ios/http_range.m", "ios-http.o", &.{}));
        root.addObjectFile(iosObject(b, target, optimize, ios_sdk.?, ios_clang.?, "zig/ios/output_route.m", "ios-route.o", &.{}));
    } else {
        root.addCSourceFile(.{ .file = b.path("zig/device.c"), .flags = &.{"-std=c11"} });
    }
    if (target.result.os.tag == .windows) {
        for ([_][]const u8{ "ole32", "winmm", "uuid" }) |name| root.linkSystemLibrary(name, .{});
    } else if (!android and !ios) {
        root.linkSystemLibrary("m", .{});
        root.linkSystemLibrary("dl", .{});
        if (!android) root.linkSystemLibrary("pthread", .{});
    }
    const lib = b.addLibrary(.{
        .name = if (android) "jni_bridge" else "foundation_audio",
        .linkage = if (ios) .static else .dynamic,
        .root_module = root,
    });
    if (android) {
        lib.link_z_max_page_size = 16384;
        lib.link_z_common_page_size = 16384;
        lib.version_script = b.path("zig/exports.map");
        // NDK nullability is a Clang diagnostic annotation, not part of ABI.
        // Strip it for Zig's C translator, which cannot translate array forms.
        root.addCMacro("_Nonnull", "");
        root.addCMacro("_Nullable", "");
        root.addCMacro("_Null_unspecified", "");
        native.defineCMacro("_Nonnull", "");
        native.defineCMacro("_Nullable", "");
        native.defineCMacro("_Null_unspecified", "");
        const ndk = android_ndk.?;
        const triple = switch (target.result.cpu.arch) {
            .aarch64 => "aarch64-linux-android",
            .arm => "arm-linux-androideabi",
            .x86_64 => "x86_64-linux-android",
            else => @panic("Unsupported Android ABI"),
        };
        const host = switch (b.graph.host.result.os.tag) {
            .windows => "windows-x86_64",
            .macos => "darwin-x86_64",
            else => "linux-x86_64",
        };
        const sysroot = b.pathJoin(&.{ ndk, "toolchains/llvm/prebuilt", host, "sysroot" });
        const include = b.pathJoin(&.{ sysroot, "usr/include" });
        const system_include = b.pathJoin(&.{ include, triple });
        const library = b.pathJoin(&.{ sysroot, "usr/lib", triple, "26" });
        const config = b.addWriteFiles().add("android-libc.conf", b.fmt("include_dir={s}\nsys_include_dir={s}\ncrt_dir={s}\nmsvc_lib_dir=\nkernel32_lib_dir=\ncc_dir={s}\ndarwin_sdk_dir=\n", .{ include, system_include, library, library }));
        lib.setLibCFile(config);
        root.addLibraryPath(.{ .cwd_relative = library });
        // Pass NDK import libraries as files; Zig 0.17's Windows-host library
        // resolver otherwise emits invalid ELF -l:C:\... names.
        for ([_][]const u8{ "m", "dl", "log", "android", "z" }) |name|
            root.addObjectFile(.{ .cwd_relative = b.pathJoin(&.{ library, b.fmt("lib{s}.so", .{name}) }) });
    }
    b.installArtifact(lib);
    lib.installHeader(b.path("zig/include/foundation_audio.h"), "foundation_audio.h");
    if (ios) {
        b.installFile("zig/ios/module.modulemap", "include/module.modulemap");
        lib.installHeader(b.path("zig/ios/foundation_audio_ios.h"), "foundation_audio_ios.h");
    }
    inline for (.{ "LICENSE", "NOTICE" }) |name|
        b.installFile("third_party/sadie-ii-model/" ++ name, "share/licenses/foundation-audio/sadie-ii-model/" ++ name);
    const integration = b.addTest(.{ .root_module = root });
    const integration_run = b.addRunArtifact(integration);
    // Reference fixtures are selected via FA_*_CONFORMANCE_DIR and are not
    // embedded in the binary. Never mistake a cached skipped test for a pass.
    integration_run.has_side_effects = true;
    b.step("integration", "Decode and render integration tests (requires FFmpeg)").dependOn(&integration_run.step);
}

// Keep Android's header preprocessing inside the NDK. Zig translate-c on a
// Linux host can otherwise follow bionic <limits.h>'s include_next into
// glibc; mixing layouts or compiler macros across the two targets is invalid.
fn androidNativeHeader(b: *std.Build, target: std.Build.ResolvedTarget, ffmpeg: []const u8, ndk: []const u8) std.Build.LazyPath {
    const host = switch (b.graph.host.result.os.tag) {
        .windows => "windows-x86_64",
        .macos => "darwin-x86_64",
        else => "linux-x86_64",
    };
    const clang = b.pathJoin(&.{ ndk, "toolchains/llvm/prebuilt", host, "bin", if (b.graph.host.result.os.tag == .windows) "clang.exe" else "clang" });
    const triple = switch (target.result.cpu.arch) {
        .aarch64 => "aarch64-linux-android26",
        .arm => "armv7a-linux-androideabi26",
        .x86_64 => "x86_64-linux-android26",
        else => @panic("Unsupported Android ABI"),
    };
    const preprocess = b.addSystemCommand(&.{ clang, b.fmt("--target={s}", .{triple}), "-E", "-dD", "-D_Nonnull=", "-D_Nullable=", "-D_Null_unspecified=", "-I", b.pathJoin(&.{ ffmpeg, "include" }), "-I", "zig/include" });
    preprocess.addFileArg(b.path("zig/include/native.h"));
    preprocess.addArgs(&.{ "-MD", "-MF" });
    _ = preprocess.addDepFileOutputArg2("android-native.d", .{});
    preprocess.addArg("-o");
    return preprocess.addOutputFileArg("android-native.c");
}

fn iosTriple(b: *std.Build, target: std.Build.ResolvedTarget) []const u8 {
    const min = target.result.os.version_range.semver.min;
    return b.fmt("arm64-apple-ios{d}.{d}.{d}", .{ min.major, min.minor, min.patch });
}

// Preprocess with the same target and SDK as the FFmpeg headers. A Linux
// host header must not take part in the Apple-target C layout calculation.
fn iosNativeHeader(b: *std.Build, target: std.Build.ResolvedTarget, ffmpeg: []const u8, sdk: []const u8, clang: []const u8) std.Build.LazyPath {
    const preprocess = b.addSystemCommand(&.{
        clang, "-target", iosTriple(b, target), "-isysroot", sdk,
        "-fno-blocks", "-E", "-dD", "-D_Nonnull=", "-D_Nullable=", "-D_Null_unspecified=",
        "-I", b.pathJoin(&.{ ffmpeg, "include" }), "-I", "zig/include",
    });
    preprocess.addFileArg(b.path("zig/include/native.h"));
    preprocess.addArgs(&.{ "-MD", "-MF" });
    _ = preprocess.addDepFileOutputArg2("ios-native.d", .{});
    preprocess.addArg("-o");
    return preprocess.addOutputFileArg("ios-native.c");
}

fn iosObject(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, sdk: []const u8, clang: []const u8, source: []const u8, output: []const u8, extra: []const []const u8) std.Build.LazyPath {
    const optimization = switch (optimize) {
        .Debug => "-O0",
        .ReleaseSafe, .ReleaseFast => "-O2",
        .ReleaseSmall => "-Os",
    };
    const compile = b.addSystemCommand(&.{
        clang, "-target", iosTriple(b, target), "-isysroot", sdk,
        "-x", "objective-c", "-std=c11", "-fobjc-arc", "-fblocks", optimization,
        "-DFA_MINIAUDIO_APPLE_HOST_SESSION=1", "-I", "zig/include", "-c",
    });
    compile.addArgs(extra);
    compile.addFileArg(b.path(source));
    compile.addArgs(&.{ "-MD", "-MF" });
    _ = compile.addDepFileOutputArg2(b.fmt("{s}.d", .{output}), .{});
    compile.addArg("-o");
    return compile.addOutputFileArg(output);
}
