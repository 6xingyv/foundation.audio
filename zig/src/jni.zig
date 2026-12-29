const std = @import("std");
const guard = @import("engine_control.zig");
const j = @import("native");
const Engine = @import("engine.zig").Engine;
const Request = @import("engine.zig").Request;
const Decoder = @import("nodes/decoder.zig").Decoder;
const c = @import("nodes/decoder.zig").c;
const allocator = std.heap.c_allocator;
const Env = [*c]j.JNIEnv;
const Cast = @import("cast.zig").Cast;
var casts: @import("handles.zig").Registry(Cast) = .{ .allocator = allocator };
var instance: std.atomic.Value(?*Engine) = .init(null);
var initialize: std.atomic.Value(bool) = .init(false);
fn engine() ?*Engine {
    if (vm_unloading.load(.acquire)) return null;
    if (instance.load(.acquire)) |value| return value;
    while (initialize.cmpxchgWeak(false, true, .acquire, .monotonic) != null) c.fa_sleep_ms(1);
    defer initialize.store(false, .release);
    if (instance.load(.acquire)) |value| return value;
    const value = Engine.create(allocator, false) catch return null;
    instance.store(value, .release);
    return value;
}
fn submit(request: *Request) j.jboolean {
    return if (engine()) |e| @intFromBool(e.submit(request)) else 0;
}
fn direct(env: Env, object: j.jobject, minimum: usize) ?[]u8 {
    if (object == null) return null;
    const capacity = env.*.*.GetDirectBufferCapacity.?(env, object);
    if (capacity < 0 or capacity < minimum or capacity > std.math.maxInt(usize)) return null;
    const ptr = env.*.*.GetDirectBufferAddress.?(env, object) orelse return null;
    return @as([*]u8, @ptrCast(ptr))[0..@intCast(capacity)];
}
fn toString(env: Env, text: []const u8) j.jstring {
    const utf16 = std.unicode.utf8ToUtf16LeAlloc(allocator, text) catch return null;
    defer allocator.free(utf16);
    return env.*.*.NewString.?(env, utf16.ptr, @intCast(utf16.len));
}
fn fromString(env: Env, value: j.jstring) ![:0]u8 {
    if (value == null) return error.NullString;
    const len = env.*.*.GetStringLength.?(env, value);
    const chars = env.*.*.GetStringChars.?(env, value, null);
    if (chars == null) return error.InvalidString;
    defer env.*.*.ReleaseStringChars.?(env, value, chars);
    return std.unicode.utf16LeToUtf8AllocZ(allocator, chars[0..@intCast(len)]);
}
fn bufferView(env: Env, buffer: j.jobject, comptime name: [*:0]const u8) j.jobject {
    const class = env.*.*.GetObjectClass.?(env, buffer) orelse return null;
    defer env.*.*.DeleteLocalRef.?(env, class);
    const method = env.*.*.GetMethodID.?(env, class, name, "()Ljava/nio/ByteBuffer;") orelse return null;
    return env.*.*.CallObjectMethodA.?(env, buffer, method, null);
}
fn newManagedDirect(env: Env, len: usize) j.jobject {
    if (len > std.math.maxInt(j.jint)) return null;
    const class = env.*.*.FindClass.?(env, "java/nio/ByteBuffer") orelse return null;
    defer env.*.*.DeleteLocalRef.?(env, class);
    const allocate = env.*.*.GetStaticMethodID.?(env, class, "allocateDirect", "(I)Ljava/nio/ByteBuffer;") orelse return null;
    const args = [_]j.jvalue{.{ .i = @intCast(len) }};
    return env.*.*.CallStaticObjectMethodA.?(env, class, allocate, &args);
}
fn writableDirect(env: Env, buffer: j.jobject, minimum: usize) ?[]u8 {
    const bytes = direct(env, buffer, minimum) orelse return null;
    const class = env.*.*.GetObjectClass.?(env, buffer) orelse return null;
    defer env.*.*.DeleteLocalRef.?(env, class);
    const is_read_only = env.*.*.GetMethodID.?(env, class, "isReadOnly", "()Z") orelse return null;
    const read_only = env.*.*.CallBooleanMethodA.?(env, buffer, is_read_only, null);
    if (env.*.*.ExceptionCheck.?(env) != 0 or read_only != 0) return null;
    return bytes;
}
fn ownedBuffer(env: Env, bytes: []u8) j.jobject {
    // Java owns direct memory after this one copy. Duplicate/slice views keep
    // it alive even if the original wrapper is no longer referenced.
    defer allocator.free(bytes);
    const result = newManagedDirect(env, bytes.len) orelse return null;
    const destination = direct(env, result, bytes.len) orelse return null;
    @memcpy(destination[0..bytes.len], bytes);
    return bufferView(env, result, "asReadOnlyBuffer");
}

const ManagedScratch = struct {
    owner: j.jobject = null,
    length: usize = 0,

    fn get(self: *ManagedScratch, env: Env, len: usize) j.jobject {
        if (self.owner != null and self.length == len) return self.owner;
        const local = newManagedDirect(env, len) orelse return null;
        defer env.*.*.DeleteLocalRef.?(env, local);
        const global = env.*.*.NewGlobalRef.?(env, local) orelse return null;
        self.release(env);
        self.owner = global;
        self.length = len;
        return global;
    }
    fn release(self: *ManagedScratch, env: Env) void {
        if (self.owner != null) env.*.*.DeleteGlobalRef.?(env, self.owner);
        self.* = .{};
    }
};
fn castStreamOpen(_: Env, _: j.jobject, source: j.jint, sink: j.jint, milliseconds: j.jlong) callconv(.c) j.jlong {
    if (milliseconds < 0) return 0;
    var cast = Cast.open(allocator, source, sink, @intCast(milliseconds)) catch return 0;
    const id = casts.insert(cast) catch {
        cast.deinit();
        return 0;
    };
    const value = casts.acquire(id).?;
    defer casts.release(value);
    value.start() catch {
        const removed = casts.remove(id).?;
        casts.release(removed);
        return 0;
    };
    return @intCast(id);
}
fn castStreamAwait(_: Env, _: j.jobject, handle: j.jlong) callconv(.c) j.jboolean {
    if (handle <= 0) return 1;
    const value = casts.acquire(@intCast(handle)) orelse return 1;
    defer casts.release(value);
    return @intFromBool(value.awaitEnd());
}
fn castStreamSeek(_: Env, _: j.jobject, handle: j.jlong, ms: j.jlong) callconv(.c) j.jboolean {
    if (handle <= 0 or ms < 0) return 0;
    const value = casts.acquire(@intCast(handle)) orelse return 0;
    defer casts.release(value);
    return @intFromBool(value.seek(@intCast(ms)));
}
fn castStreamClose(_: Env, _: j.jobject, handle: j.jlong) callconv(.c) void {
    if (handle <= 0) return;
    const value = casts.remove(@intCast(handle)) orelse return;
    value.cancel();
    casts.release(value);
}
fn init(_: Env, _: j.jobject, _: j.jobject) callconv(.c) void {
    _ = engine();
}
fn play(env: Env, _: j.jobject, value: j.jstring) callconv(.c) j.jboolean {
    return playPath(env, null, value, 0);
}
fn playPath(env: Env, _: j.jobject, value: j.jstring, paused: j.jboolean) callconv(.c) j.jboolean {
    const path = fromString(env, value) catch return 0;
    defer allocator.free(path);
    var request: Request = .{ .kind = .play_path, .path = path, .b = paused };
    return submit(&request);
}
fn playFd(_: Env, _: j.jobject, fd: j.jint) callconv(.c) j.jboolean {
    var r: Request = .{ .kind = .play_fd, .a = fd };
    return submit(&r);
}
const Wake = @import("wake.zig").Wake;
const cleanup_limit = 16;
var cleanup_count: std.atomic.Value(u32) = .init(0);
// Preserve the existing eight-retained-source bound even after native
// decoder storage is retired and Java close is still executing.
var retained_cleanup_count: std.atomic.Value(u32) = .init(0);
const retained_cleanup_limit = 8;
var vm_unloading: std.atomic.Value(bool) = .init(false);

/// Each accepted Java owner has a dedicated, already attached daemon cleanup
/// lane. No new thread attachment is needed when a playback worker retires.
/// Admission is independent of Worker.retirement: once close is posted, the
/// native decoder can release its permit, while this bounded lane owns only
/// the Java context and its global references until close returns.
const JavaCleanup = struct {
    const Startup = enum(u8) { starting, ready, failed };
    const cancel_bit: u8 = 1;
    const close_bit: u8 = 2;
    const abandon_bit: u8 = 4;
    vm: [*c]j.JavaVM,
    retained: bool,
    startup_wake: Wake,
    work_wake: Wake,
    startup: std.atomic.Value(Startup) = .init(.starting),
    commands: std.atomic.Value(u8) = .init(0),
    refs: std.atomic.Value(u8) = .init(2), // submitter + cleanup thread
    context: ?*anyopaque = null,
    cancel_fn: ?*const fn (*anyopaque, Env) void = null,
    close_fn: ?*const fn (*anyopaque, Env) void = null,

    fn acquireCounter(counter: *std.atomic.Value(u32), limit: u32) bool {
        var count = counter.load(.monotonic);
        while (count < limit) {
            count = counter.cmpxchgWeak(count, count + 1, .acq_rel, .monotonic) orelse return true;
        }
        return false;
    }

    fn create(vm: [*c]j.JavaVM, retained: bool) !*JavaCleanup {
        if (vm == null or vm_unloading.load(.acquire)) return error.JavaVmUnavailable;
        if (!acquireCounter(&cleanup_count, cleanup_limit)) return error.JavaCleanupLimit;
        errdefer _ = cleanup_count.fetchSub(1, .release);
        if (retained and !acquireCounter(&retained_cleanup_count, retained_cleanup_limit))
            return error.JavaCleanupLimit;
        errdefer if (retained) {
            _ = retained_cleanup_count.fetchSub(1, .release);
        };
        const self = try allocator.create(JavaCleanup);
        errdefer allocator.destroy(self);
        var startup_wake = try Wake.init();
        errdefer startup_wake.deinit();
        var work_wake = try Wake.init();
        errdefer work_wake.deinit();
        self.* = .{ .vm = vm, .retained = retained, .startup_wake = startup_wake, .work_wake = work_wake };
        const thread = try std.Thread.spawn(.{}, run, .{self});
        thread.detach();
        // Spawn succeeded: the shared refs now own both wake objects. A
        // timeout abandons admission before creating any source/model refs.
        const start = c.fa_monotonic_ns();
        while (true) {
            const ticket = self.startup_wake.ticket();
            switch (self.startup.load(.acquire)) {
                .ready => return self,
                .failed => break,
                .starting => {},
            }
            const elapsed = c.fa_monotonic_ns() -| start;
            if (elapsed >= 1 * std.time.ns_per_s) break;
            self.startup_wake.waitFor(ticket, 1 * std.time.ns_per_s - elapsed);
        }
        self.abandon();
        // Do not run the allocation errdefers: ownership was transferred
        // on spawn. Return a nullable result via the outer wrapper instead.
        return self; // caller checks readiness, see prepareCleanup()
    }

    fn drop(self: *JavaCleanup) void {
        if (self.refs.fetchSub(1, .acq_rel) != 1) return;
        self.startup_wake.deinit();
        self.work_wake.deinit();
        if (self.retained) _ = retained_cleanup_count.fetchSub(1, .release);
        allocator.destroy(self);
        _ = cleanup_count.fetchSub(1, .release);
    }

    fn abandon(self: *JavaCleanup) void {
        _ = self.commands.fetchOr(abandon_bit, .release);
        self.work_wake.notify();
    }

    fn cancel(self: *JavaCleanup) void {
        _ = self.commands.fetchOr(cancel_bit, .release);
        self.work_wake.notify();
    }

    fn close(self: *JavaCleanup) void {
        _ = self.commands.fetchOr(close_bit, .release);
        self.work_wake.notify();
        self.drop();
    }

    fn reject(self: *JavaCleanup) void {
        self.abandon();
        self.drop();
    }

    fn run(self: *JavaCleanup) void {
        defer self.drop();
        var output: ?*anyopaque = null;
        var attached = false;
        // Only the preflight phase retries, with a finite budget. No native
        // decoder, GlobalRef or retained-source permit has been admitted yet.
        for (0..5) |attempt| {
            if (vm_unloading.load(.acquire) or self.commands.load(.acquire) & abandon_bit != 0) break;
            output = null;
            const result = self.vm.*.*.AttachCurrentThreadAsDaemon.?(self.vm, @ptrCast(&output), null);
            if (result == j.JNI_OK) {
                if (output != null) attached = true else if (!vm_unloading.load(.acquire)) {
                    _ = self.vm.*.*.DetachCurrentThread.?(self.vm);
                }
                break;
            }
            if (result == j.JNI_EVERSION) break;
            if (attempt != 4) c.fa_sleep_ms(@as(u32, 10) << @intCast(attempt));
        }
        if (!attached) {
            self.startup.store(.failed, .release);
            self.startup_wake.notify();
            return;
        }
        const env: Env = @ptrCast(@alignCast(output));
        defer if (!vm_unloading.load(.acquire)) {
            _ = self.vm.*.*.DetachCurrentThread.?(self.vm);
        };
        self.startup.store(.ready, .release);
        self.startup_wake.notify();
        var cancelled = false;
        while (true) {
            const ticket = self.work_wake.ticket();
            const commands = self.commands.load(.acquire);
            if (commands & abandon_bit != 0) return;
            // A normal class-loader unload cannot race accepted owners:
            // each context also holds its submitting AudioEngine global ref.
            // Never enter Java after the VM declares this library unavailable.
            if (vm_unloading.load(.acquire)) return;
            if (!cancelled and commands & cancel_bit != 0) {
                cancelled = true;
                if (self.cancel_fn) |callback| {
                    guard.enterCallback();
                    defer guard.leaveCallback();
                    callback(self.context.?, env);
                }
            }
            if (commands & close_bit != 0) {
                guard.enterCallback();
                defer guard.leaveCallback();
                self.close_fn.?(self.context.?, env);
                return;
            }
            self.work_wake.wait(ticket);
        }
    }
};

fn prepareCleanup(vm: [*c]j.JavaVM, retained: bool) ?*JavaCleanup {
    const cleanup = JavaCleanup.create(vm, retained) catch return null;
    if (cleanup.startup.load(.acquire) != .ready or cleanup.commands.load(.acquire) & JavaCleanup.abandon_bit != 0) {
        cleanup.reject();
        return null;
    }
    return cleanup;
}

fn detachVm(context: *anyopaque) void {
    if (vm_unloading.load(.acquire)) return;
    const vm: [*c]j.JavaVM = @ptrCast(@alignCast(context));
    _ = vm.*.*.DetachCurrentThread.?(vm);
}
const JavaSource = struct {
    vm: [*c]j.JavaVM,
    object: j.jobject,
    read_id: j.jmethodID,
    size_id: j.jmethodID,
    cancel_id: j.jmethodID,
    close_id: j.jmethodID,
    owner: j.jobject,
    cleanup: *JavaCleanup,
    scratch: ManagedScratch = .{},

    const ThreadEnv = struct {
        env: Env,
        attached: bool,
    };
    fn attach(self: *JavaSource) ?ThreadEnv {
        return attachVm(self.vm);
    }
    fn attachVm(vm: [*c]j.JavaVM) ?ThreadEnv {
        if (vm_unloading.load(.acquire)) return null;
        var output: ?*anyopaque = null;
        switch (vm.*.*.GetEnv.?(vm, &output, j.JNI_VERSION_1_6)) {
            j.JNI_OK => return .{ .env = @ptrCast(@alignCast(output orelse return null)), .attached = false },
            j.JNI_EDETACHED => {
                if (vm.*.*.AttachCurrentThreadAsDaemon.?(vm, @ptrCast(&output), null) != j.JNI_OK) return null;
                const attached_env = output orelse {
                    _ = vm.*.*.DetachCurrentThread.?(vm);
                    return null;
                };
                const persistent = guard.keepAttachment(@ptrCast(vm), detachVm);
                return .{ .env = @ptrCast(@alignCast(attached_env)), .attached = !persistent };
            },
            else => return null,
        }
    }
    fn detach(self: *JavaSource, thread: ThreadEnv) void {
        if (thread.attached and !vm_unloading.load(.acquire)) _ = self.vm.*.*.DetachCurrentThread.?(self.vm);
    }
    fn clearException(env: Env) bool {
        if (env.*.*.ExceptionCheck.?(env) == 0) return false;
        env.*.*.ExceptionClear.?(env);
        return true;
    }
    fn read(context: ?*anyopaque, offset: i64, bytes: [*]u8, count: c_int) callconv(.c) c_int {
        const self: *JavaSource = @ptrCast(@alignCast(context.?));
        const thread = self.attach() orelse return -1;
        defer self.detach(thread);
        const env = thread.env;
        if (count <= 0) return 0;
        const len: usize = @intCast(count);
        const owner = self.scratch.get(env, len);
        if (clearException(env) or owner == null) return -1;
        const buffer = bufferView(env, owner, "duplicate");
        if (clearException(env) or buffer == null) return -1;
        defer env.*.*.DeleteLocalRef.?(env, buffer);
        const values = [_]j.jvalue{ .{ .j = offset }, .{ .l = buffer } };
        const n = env.*.*.CallIntMethodA.?(env, self.object, self.read_id, &values);
        if (clearException(env) or n > count) return -1;
        if (n > 0) {
            const source = direct(env, owner, len) orelse return -1;
            const read_len: usize = @intCast(n);
            @memcpy(bytes[0..read_len], source[0..read_len]);
        }
        return n;
    }
    fn size(context: ?*anyopaque) callconv(.c) i64 {
        const self: *JavaSource = @ptrCast(@alignCast(context.?));
        const thread = self.attach() orelse return -1;
        defer self.detach(thread);
        const n = thread.env.*.*.CallLongMethodA.?(thread.env, self.object, self.size_id, null);
        return if (clearException(thread.env)) -1 else n;
    }
    fn cancel(context: ?*anyopaque) callconv(.c) void {
        const self: *JavaSource = @ptrCast(@alignCast(context.?));
        self.cleanup.cancel();
    }
    fn finishCancel(context: *anyopaque, env: Env) void {
        const self: *JavaSource = @ptrCast(@alignCast(context));
        env.*.*.CallVoidMethodA.?(env, self.object, self.cancel_id, null);
        _ = clearException(env);
    }
    fn close(context: ?*anyopaque) callconv(.c) void {
        const self: *JavaSource = @ptrCast(@alignCast(context.?));
        self.cleanup.close(); // final source access; cleanup owns the context
    }
    fn finishClose(context: *anyopaque, env: Env) void {
        const self: *JavaSource = @ptrCast(@alignCast(context));
        defer allocator.destroy(self);
        env.*.*.CallVoidMethodA.?(env, self.object, self.close_id, null);
        _ = clearException(env);
        self.scratch.release(env);
        env.*.*.DeleteGlobalRef.?(env, self.object);
        env.*.*.DeleteGlobalRef.?(env, self.owner);
    }
};
const stem_separator = @import("nodes/separation.zig");
const JavaSeparator = struct {
    vm: [*c]j.JavaVM,
    object: j.jobject,
    infer_id: j.jmethodID,
    close_id: j.jmethodID,
    in_memory: ManagedScratch = .{},
    out_memory: ManagedScratch = .{},
    owner: j.jobject,
    cleanup: *JavaCleanup,

    fn infer(context: ?*anyopaque, input: *const [stem_separator.input_size]f32, output: *[stem_separator.output_size]f32, reset: bool) callconv(.c) bool {
        const self: *JavaSeparator = @ptrCast(@alignCast(context.?));
        const thread = JavaSource.attachVm(self.vm) orelse return false;
        defer if (thread.attached and !vm_unloading.load(.acquire)) {
            _ = self.vm.*.*.DetachCurrentThread.?(self.vm);
        };
        const env = thread.env;
        const in_len = @sizeOf(@TypeOf(input.*));
        const out_len = @sizeOf(@TypeOf(output.*));
        const in_owner = self.in_memory.get(env, in_len);
        if (JavaSource.clearException(env) or in_owner == null) return false;
        const out_owner = self.out_memory.get(env, out_len);
        if (JavaSource.clearException(env) or out_owner == null) return false;
        const src = direct(env, in_owner, in_len) orelse return false;
        @memcpy(src[0..in_len], std.mem.asBytes(input));
        const x = bufferView(env, in_owner, "asReadOnlyBuffer");
        if (JavaSource.clearException(env) or x == null) return false;
        defer env.*.*.DeleteLocalRef.?(env, x);
        const y = bufferView(env, out_owner, "duplicate");
        if (JavaSource.clearException(env) or y == null) return false;
        defer env.*.*.DeleteLocalRef.?(env, y);
        const values = [_]j.jvalue{ .{ .l = x }, .{ .l = y }, .{ .z = @intFromBool(reset) } };
        const ok = env.*.*.CallBooleanMethodA.?(env, self.object, self.infer_id, &values);
        if (JavaSource.clearException(env) or ok == 0) return false;
        const dst = direct(env, out_owner, out_len) orelse return false;
        @memcpy(std.mem.asBytes(output), dst[0..out_len]);
        return true;
    }
    fn close(context: ?*anyopaque) callconv(.c) void {
        const self: *JavaSeparator = @ptrCast(@alignCast(context.?));
        self.cleanup.close();
    }
    fn finishClose(context: *anyopaque, env: Env) void {
        const self: *JavaSeparator = @ptrCast(@alignCast(context));
        defer allocator.destroy(self);
        env.*.*.CallVoidMethodA.?(env, self.object, self.close_id, null);
        _ = JavaSource.clearException(env);
        self.in_memory.release(env);
        self.out_memory.release(env);
        env.*.*.DeleteGlobalRef.?(env, self.object);
        env.*.*.DeleteGlobalRef.?(env, self.owner);
    }
};
fn setStemSeparator(env: Env, owner: j.jobject, object: j.jobject) callconv(.c) j.jboolean {
    return bindStemSeparator(env, owner, object, 0, 0);
}
fn setAutoMixSeparator(env: Env, owner: j.jobject, lane: j.jint, object: j.jobject) callconv(.c) j.jboolean {
    if (lane < 0 or lane > 1) return 0;
    return bindStemSeparator(env, owner, object, lane, 1);
}
fn bindStemSeparator(env: Env, owner: j.jobject, object: j.jobject, lane: i64, paired: i64) j.jboolean {
    var r: Request = .{ .kind = .separator, .a = lane, .b = paired };
    if (object == null) return submit(&r);
    const class = env.*.*.GetObjectClass.?(env, object);
    defer env.*.*.DeleteLocalRef.?(env, class);
    const infer_id = env.*.*.GetMethodID.?(env, class, "infer", "(Ljava/nio/ByteBuffer;Ljava/nio/ByteBuffer;Z)Z") orelse return 0;
    const close_id = env.*.*.GetMethodID.?(env, class, "close", "()V") orelse return 0;
    var vm: [*c]j.JavaVM = null;
    if (env.*.*.GetJavaVM.?(env, &vm) != j.JNI_OK) return 0;
    const cleanup = prepareCleanup(vm, false) orelse return 0;
    const context = allocator.create(JavaSeparator) catch {
        cleanup.reject();
        return 0;
    };
    const ref = env.*.*.NewGlobalRef.?(env, object) orelse {
        allocator.destroy(context);
        cleanup.reject();
        return 0;
    };
    const owner_ref = env.*.*.NewGlobalRef.?(env, owner) orelse {
        env.*.*.DeleteGlobalRef.?(env, ref);
        allocator.destroy(context);
        cleanup.reject();
        return 0;
    };
    context.* = .{ .vm = vm, .object = ref, .infer_id = infer_id, .close_id = close_id, .owner = owner_ref, .cleanup = cleanup };
    cleanup.context = context;
    cleanup.close_fn = JavaSeparator.finishClose;
    r.separator_model = .{ .context = context, .infer = JavaSeparator.infer, .close = JavaSeparator.close };
    const ok = submit(&r);
    if (ok == 0) {
        env.*.*.DeleteGlobalRef.?(env, ref);
        env.*.*.DeleteGlobalRef.?(env, owner_ref);
        allocator.destroy(context);
        cleanup.reject();
    }
    return ok;
}
fn setSingPitch(_: Env, _: j.jobject, semitones: j.jint) callconv(.c) j.jboolean {
    const e = engine() orelse return 0;
    return @intFromBool(e.setSingPitch(semitones));
}
fn setStemGain(_: Env, _: j.jobject, stem: j.jint, gain: j.jfloat) callconv(.c) j.jboolean {
    const e = engine() orelse return 0;
    if (stem < 0) return 0;
    return @intFromBool(e.setStemGain(@intCast(stem), gain));
}
fn mixHints(env: Env, object: j.jintArray) !?[10]i32 {
    if (object == null) return null;
    const length = env.*.*.GetArrayLength.?(env, object);
    if (length < 8 or length > 10) return error.InvalidMixHints;
    var wire: [10]i32 = @splat(0);
    env.*.*.GetIntArrayRegion.?(env, object, 0, length, &wire);
    if (JavaSource.clearException(env)) return error.InvalidMixHints;
    return wire;
}
fn setMixHints(env: Env, _: j.jobject, object: j.jintArray) callconv(.c) j.jboolean {
    var request: Request = .{ .kind = .mix_hints, .mix_hints = mixHints(env, object) catch return 0 };
    return submit(&request);
}
fn getPresentationClock(env: Env, _: j.jobject, object: j.jobject) callconv(.c) j.jboolean {
    const e = engine() orelse return 0;
    const point = e.presentationClock() orelse return 0;
    const bytes = writableDirect(env, object, 48) orelse return 0;
    std.mem.writeInt(u64, bytes[0..8], point.media_time_us, .little);
    std.mem.writeInt(u64, bytes[8..16], point.graph_frame, .little);
    std.mem.writeInt(u64, bytes[16..24], point.render_time_ns, .little);
    std.mem.writeInt(u64, bytes[24..32], point.generation, .little);
    std.mem.writeInt(u32, bytes[32..36], point.sample_rate, .little);
    std.mem.writeInt(u32, bytes[36..40], point.latency_frames, .little);
    std.mem.writeInt(u64, bytes[40..48], point.presentation_time_ns, .little);
    return 1;
}
fn getPresentedOverlapV1(env: Env, _: j.jobject, object: j.jobject) callconv(.c) j.jboolean {
    const e = engine() orelse return 0;
    const point = e.presentedOverlap() orelse return 0;
    const bytes = writableDirect(env, object, 72) orelse return 0;
    std.mem.writeInt(u64, bytes[0..8], point.outgoing_us, .little);
    std.mem.writeInt(u64, bytes[8..16], point.incoming_us, .little);
    std.mem.writeInt(u64, bytes[16..24], point.render_time_ns, .little);
    std.mem.writeInt(u64, bytes[24..32], point.presentation_time_ns, .little);
    std.mem.writeInt(u64, bytes[32..40], point.observed_time_ns, .little);
    std.mem.writeInt(u64, bytes[40..48], point.generation, .little);
    std.mem.writeInt(u64, bytes[48..56], point.next_transition_id, .little);
    std.mem.writeInt(u32, bytes[56..60], @bitCast(point.progress), .little);
    std.mem.writeInt(u32, bytes[60..64], point.mode, .little);
    std.mem.writeInt(u32, bytes[64..68], point.device_clock, .little);
    std.mem.writeInt(u32, bytes[68..72], 0, .little);
    return 1;
}
fn playSource(env: Env, owner: j.jobject, object: j.jobject, seekable: j.jboolean, start_ms: j.jlong, seek_ms: j.jlong, duration_ms: j.jlong, paused: j.jboolean) callconv(.c) j.jboolean {
    if (start_ms < 0 or seek_ms < 0 or duration_ms < 0) return 0;
    return submitSource(env, owner, object, .{ .kind = .play_source, .a = seekable, .b = paused, .start_ms = @intCast(start_ms), .seek_ms = @intCast(seek_ms), .duration_ms = @intCast(duration_ms) });
}
fn playRetainedSource(env: Env, owner: j.jobject, object: j.jobject, seekable: j.jboolean, start_ms: j.jlong, seek_ms: j.jlong, duration_ms: j.jlong, paused: j.jboolean) callconv(.c) j.jboolean {
    if (start_ms < 0 or seek_ms < 0 or duration_ms < 0) return 0;
    return submitSource(env, owner, object, .{
        .kind = .play_source, .retained_source = true, .a = seekable, .b = paused,
        .start_ms = @intCast(start_ms), .seek_ms = @intCast(seek_ms), .duration_ms = @intCast(duration_ms),
    });
}
fn prepareSource(env: Env, owner: j.jobject, object: j.jobject, seekable: j.jboolean, duration_ms: j.jlong) callconv(.c) j.jboolean {
    if (duration_ms < 0) return 0;
    return submitSource(env, owner, object, .{ .kind = .prepare_source, .a = seekable, .duration_ms = @intCast(duration_ms) });
}
fn prepareTransitionSource(env: Env, owner: j.jobject, object: j.jobject, seekable: j.jboolean, duration_ms: j.jlong, id: j.jlong, hints: j.jintArray) callconv(.c) j.jboolean {
    if (duration_ms < 0 or id <= 0) return 0;
    return submitSource(env, owner, object, .{
        .kind = .prepare_source,
        .a = seekable,
        .duration_ms = @intCast(duration_ms),
        .transition_id = @intCast(id),
        .mix_hints = mixHints(env, hints) catch return 0,
    });
}
fn prepareRetainedTransitionSource(env: Env, owner: j.jobject, object: j.jobject, seekable: j.jboolean, duration_ms: j.jlong, id: j.jlong, hints: j.jintArray) callconv(.c) j.jboolean {
    if (duration_ms < 0 or id <= 0) return 0;
    return submitSource(env, owner, object, .{
        .kind = .prepare_source, .retained_source = true, .a = seekable,
        .duration_ms = @intCast(duration_ms), .transition_id = @intCast(id),
        .mix_hints = mixHints(env, hints) catch return 0,
    });
}
fn submitSource(env: Env, owner: j.jobject, object: j.jobject, request: Request) j.jboolean {
    if (object == null) return 0;
    const class = env.*.*.GetObjectClass.?(env, object);
    defer env.*.*.DeleteLocalRef.?(env, class);
    const read_id = env.*.*.GetMethodID.?(env, class, "readAt", "(JLjava/nio/ByteBuffer;)I") orelse return 0;
    const size_id = env.*.*.GetMethodID.?(env, class, "getSize", "()J") orelse return 0;
    const cancel_id = env.*.*.GetMethodID.?(env, class, "cancel", "()V") orelse return 0;
    const close_id = env.*.*.GetMethodID.?(env, class, "close", "()V") orelse return 0;
    var vm: [*c]j.JavaVM = null;
    if (env.*.*.GetJavaVM.?(env, &vm) != j.JNI_OK) return 0;
    const cleanup = prepareCleanup(vm, request.retained_source) orelse return 0;
    const context = allocator.create(JavaSource) catch {
        cleanup.reject();
        return 0;
    };
    const reference = env.*.*.NewGlobalRef.?(env, object) orelse {
        allocator.destroy(context);
        cleanup.reject();
        return 0;
    };
    const owner_ref = env.*.*.NewGlobalRef.?(env, owner) orelse {
        env.*.*.DeleteGlobalRef.?(env, reference);
        allocator.destroy(context);
        cleanup.reject();
        return 0;
    };
    context.* = .{
        .vm = vm, .object = reference, .read_id = read_id, .size_id = size_id,
        .cancel_id = cancel_id, .close_id = close_id, .owner = owner_ref, .cleanup = cleanup,
    };
    cleanup.context = context;
    cleanup.cancel_fn = JavaSource.finishCancel;
    cleanup.close_fn = JavaSource.finishClose;
    var r = request;
    r.source = .{ .context = context, .read_at = JavaSource.read, .get_size = JavaSource.size, .cancel = JavaSource.cancel, .close = JavaSource.close };
    const accepted = submit(&r);
    if (accepted == 0) {
        env.*.*.DeleteGlobalRef.?(env, reference);
        env.*.*.DeleteGlobalRef.?(env, owner_ref);
        allocator.destroy(context);
        cleanup.reject();
    }
    return accepted;
}
fn sourceFailed(_: Env, _: j.jobject) callconv(.c) j.jboolean {
    return if (engine()) |e| @intFromBool(e.source_failed.load(.acquire)) else 0;
}
fn pause(_: Env, _: j.jobject) callconv(.c) void {
    if (engine()) |e| e.setPaused(true);
}
fn @"resume"(_: Env, _: j.jobject) callconv(.c) void {
    if (engine()) |e| e.setPaused(false);
}
fn stop(_: Env, _: j.jobject) callconv(.c) void {
    var r: Request = .{ .kind = .stop };
    _ = submit(&r);
}
fn addToQueue(env: Env, _: j.jobject, value: j.jstring) callconv(.c) j.jboolean {
    const path = fromString(env, value) catch return 0;
    defer allocator.free(path);
    var r: Request = .{ .kind = .add_path, .path = path };
    return submit(&r);
}
fn prepareTransitionPath(env: Env, _: j.jobject, value: j.jstring, id: j.jlong, hints: j.jintArray) callconv(.c) j.jboolean {
    if (id <= 0) return 0;
    const path = fromString(env, value) catch return 0;
    defer allocator.free(path);
    var request: Request = .{ .kind = .prepare_path, .path = path, .transition_id = @intCast(id), .mix_hints = mixHints(env, hints) catch return 0 };
    return submit(&request);
}
fn cancelPreparedTransition(_: Env, _: j.jobject, id: j.jlong) callconv(.c) j.jboolean {
    if (id <= 0) return 0;
    var request: Request = .{ .kind = .cancel_prepared, .transition_id = @intCast(id) };
    return @intFromBool(submit(&request) != 0 and request.b != 0);
}
fn getPresentedTransition(_: Env, _: j.jobject) callconv(.c) j.jlong {
    return if (engine()) |e| @intCast(e.presented_transition.load(.acquire)) else 0;
}
fn addToQueueFd(_: Env, _: j.jobject, fd: j.jint) callconv(.c) j.jboolean {
    var r: Request = .{ .kind = .add_fd, .a = fd };
    return submit(&r);
}
fn clearQueue(_: Env, _: j.jobject) callconv(.c) void {
    var r: Request = .{ .kind = .clear };
    _ = submit(&r);
}
fn setQueueIndex(_: Env, _: j.jobject, index: j.jint) callconv(.c) j.jboolean {
    var r: Request = .{ .kind = .select, .a = index };
    return submit(&r);
}
fn getQueueIndex(_: Env, _: j.jobject) callconv(.c) j.jint {
    return if (engine()) |e| e.index.load(.acquire) else -1;
}
fn moveQueueItem(_: Env, _: j.jobject, from: j.jint, to: j.jint) callconv(.c) j.jboolean {
    var r: Request = .{ .kind = .move, .a = from, .b = to };
    return submit(&r);
}
fn seekTo(_: Env, _: j.jobject, ms: j.jlong) callconv(.c) j.jboolean {
    var r: Request = .{ .kind = .seek, .a = ms };
    return submit(&r);
}
fn skipToNext(_: Env, _: j.jobject) callconv(.c) j.jboolean {
    var r: Request = .{ .kind = .next };
    return submit(&r);
}
fn skipToPrevious(_: Env, _: j.jobject) callconv(.c) j.jboolean {
    var r: Request = .{ .kind = .previous };
    return submit(&r);
}
fn setCrossfadeDuration(_: Env, _: j.jobject, ms: j.jint) callconv(.c) j.jboolean {
    var r: Request = .{ .kind = .crossfade, .a = ms };
    return submit(&r);
}
fn setEqualizer(_: Env, _: j.jobject, settings: j.jint) callconv(.c) void {
    if (engine()) |e| e.setEqualizer(@bitCast(settings));
}
fn setAlbumReplayGain(_: Env, _: j.jobject, album: j.jboolean) callconv(.c) void {
    var r: Request = .{ .kind = .gain_mode, .a = album };
    _ = submit(&r);
}
fn setEbuR128Enabled(_: Env, _: j.jobject, value: j.jboolean) callconv(.c) void {
    var r: Request = .{ .kind = .gain_enabled, .a = value };
    _ = submit(&r);
}
fn setQueueEbuR128Gain(_: Env, _: j.jobject, index: j.jint, value: j.jfloat) callconv(.c) j.jboolean {
    var r: Request = .{ .kind = .gain, .a = index, .value = value };
    return submit(&r);
}
fn setPlayMode(_: Env, _: j.jobject, mode: j.jint) callconv(.c) j.jboolean {
    var r: Request = .{ .kind = .mode, .a = mode };
    return submit(&r);
}
fn setSilenceRemoval(_: Env, _: j.jobject, value: j.jboolean, threshold: j.jfloat, milliseconds: j.jint) callconv(.c) void {
    var r: Request = .{ .kind = .silence, .a = value, .b = milliseconds, .value = threshold };
    _ = submit(&r);
}
fn setSoundstageCrossfade(_: Env, _: j.jobject, value: j.jboolean) callconv(.c) void {
    var r: Request = .{ .kind = .soundstage, .a = value };
    _ = submit(&r);
}
fn getPlaybackStatusDirect(env: Env, _: j.jobject, object: j.jobject) callconv(.c) j.jboolean {
    const e = engine() orelse return 0;
    if (e.state.load(.acquire) == 0) return 0;
    const bytes = writableDirect(env, object, 32) orelse return 0;
    const status = e.status();
    std.mem.writeInt(u64, bytes[0..8], status.position_ms, .little);
    std.mem.writeInt(u64, bytes[8..16], status.duration_ms, .little);
    std.mem.writeInt(u32, bytes[16..20], status.paused, .little);
    std.mem.writeInt(u32, bytes[20..24], @bitCast(status.speed), .little);
    std.mem.writeInt(u64, bytes[24..32], status.generation, .little);
    return 1;
}
fn getSpectrumPowerDirect(env: Env, _: j.jobject, object: j.jobject) callconv(.c) j.jboolean {
    const e = engine() orelse return 0;
    const bytes = writableDirect(env, object, 16) orelse return 0;
    return writeSpectrum(bytes, e.presentedSpectrum());
}
fn getVisualSpectrumDirect(env: Env, _: j.jobject, object: j.jobject) callconv(.c) j.jboolean {
    const e = engine() orelse return 0;
    const bytes = writableDirect(env, object, 16) orelse return 0;
    return writeSpectrum(bytes, e.visualSpectrum());
}
const OutputWire = @import("output/wire.zig");
const OutputBackend = @import("output/backend.zig");
fn outputInfoDirect(env: Env, _: j.jobject, object: j.jobject) callconv(.c) j.jboolean {
    const e = instance.load(.acquire) orelse return 0;
    const output = writableDirect(env, object, @sizeOf(OutputWire.Info)) orelse return 0;
    var formats: OutputBackend.Formats = undefined;
    var delay_ns: i64 = undefined;
    var generation: u32 = undefined;
    if (!e.outputFormatsSnapshot(&formats, &delay_ns, &generation)) return 0;
    const snapshot = OutputWire.Info.from(&formats, delay_ns, generation);
    @memcpy(output[0..@sizeOf(OutputWire.Info)], std.mem.asBytes(&snapshot));
    return 1;
}
fn setOutputLayoutDirect(_: Env, _: j.jobject, layout: j.jint, rate: j.jint) callconv(.c) j.jboolean {
    const e = instance.load(.acquire) orelse return 0;
    if (rate < 0) return 0;
    const choice = std.enums.fromInt(OutputWire.Choice, layout) orelse return 0;
    return @intFromBool(e.requestOutputRoute(OutputWire.namedRequest(choice, @intCast(rate)) catch return 0));
}
fn setOutputChannelsDirect(env: Env, _: j.jobject, channels: j.jbyteArray, rate: j.jint) callconv(.c) j.jboolean {
    const e = instance.load(.acquire) orelse return 0;
    if (channels == null or rate < 0) return 0;
    const len = env.*.*.GetArrayLength.?(env, channels);
    if (len <= 0 or len > OutputBackend.max_output_channels) return 0;
    const count: usize = @intCast(len);
    var bytes: [OutputBackend.max_output_channels]u8 = undefined;
    env.*.*.GetByteArrayRegion.?(env, channels, 0, len, @ptrCast(&bytes));
    if (env.*.*.ExceptionCheck.?(env) != 0) return 0;
    var map: [OutputBackend.max_output_channels]OutputBackend.Channel = undefined;
    for (bytes[0..count], map[0..count]) |id, *channel|
        channel.* = std.enums.fromInt(OutputBackend.Channel, id) orelse return 0;
    return @intFromBool(e.requestOutputRoute(.{ .sample_rate = @intCast(rate), .channel_map = map[0..count] }));
}
fn setHeadphoneHrirDirect(env: Env, _: j.jobject, bank: j.jobject) callconv(.c) j.jboolean {
    const e = instance.load(.acquire) orelse return 0;
    if (bank == null) return @intFromBool(e.setHeadphoneHrir(null));
    const bytes = direct(env, bank, 20) orelse return 0;
    if (bytes.len > 68 * 1024 * 1024) return 0;
    return @intFromBool(e.setHeadphoneHrir(bytes));
}
fn setRoomTailStrength(_: Env, _: j.jobject, strength: j.jfloat) callconv(.c) void {
    const e = instance.load(.acquire) orelse return;
    e.setRoomTailStrength(strength);
}
fn useBuiltinHeadphoneHrir(_: Env, _: j.jobject) callconv(.c) j.jboolean {
    const e = instance.load(.acquire) orelse return 0;
    return @intFromBool(e.useBuiltinHeadphoneHrir());
}
fn prewarmAndroidHeadphoneHrir(_: Env, _: j.jobject) callconv(.c) j.jboolean {
    const e = instance.load(.acquire) orelse return 0;
    return @intFromBool(e.prewarmAndroidHeadphoneHrir());
}
fn prepareJocAssetDirect(env: Env, _: j.jobject, asset: j.jobject) callconv(.c) j.jboolean {
    const e = instance.load(.acquire) orelse return 0;
    if (asset == null) return @intFromBool(e.prepareJocAsset(null));
    const size = @import("decode/eac3_joc/tables.zig").packed_size;
    const bytes = direct(env, asset, size) orelse return 0;
    return @intFromBool(bytes.len == size and e.prepareJocAsset(bytes));
}
fn prepareAndroidSoftwareSpatialRoute(_: Env, _: j.jobject, enabled: j.jboolean) callconv(.c) j.jboolean {
    const e = instance.load(.acquire) orelse return 0;
    // Legacy compatibility: the stream policy is selected when opening any
    // AAudio playback stream. Never reopen a route for this preference.
    return @intFromBool(enabled == 0 or e.unspatializedAndroidRoute() != 0);
}
fn unspatializedAndroidRouteId(_: Env, _: j.jobject) callconv(.c) j.jint {
    const e = instance.load(.acquire) orelse return 0;
    return e.unspatializedAndroidRoute();
}
const HeadPose = @import("spatial/pose_session.zig");
fn headPoseMonotonicNs(_: Env, _: j.jobject) callconv(.c) j.jlong {
    return @bitCast(c.fa_monotonic_ns());
}
fn headPoseCapabilities(_: Env, _: j.jobject) callconv(.c) j.jint {
    const e = instance.load(.acquire) orelse return 0;
    return @bitCast(e.head_pose.capabilities(c.fa_monotonic_ns(), null));
}
fn configureHeadPoseDirect(_: Env, _: j.jobject, route: j.jint, external: j.jboolean) callconv(.c) j.jboolean {
    const e = instance.load(.acquire) orelse return 0;
    const choice = std.enums.fromInt(HeadPose.Route, route) orelse return 0;
    if (comptime @import("builtin").target.abi.isAndroid()) {
        if (choice == .software_headphones)
            return @intFromBool(e.authorizeAndroidHeadphones(e.unspatializedAndroidRoute(), external != 0));
    }
    return @intFromBool(e.head_pose.configure(choice, if (external != 0) .external else .fixed, null, null));
}
fn configureAndroidHeadphoneRoute(_: Env, _: j.jobject, expected_id: j.jint, external: j.jboolean) callconv(.c) j.jboolean {
    const e = instance.load(.acquire) orelse return 0;
    return @intFromBool(e.authorizeAndroidHeadphones(expected_id, external != 0));
}
fn pushHeadPose(_: Env, _: j.jobject, timestamp_ns: j.jlong, w: j.jfloat, x: j.jfloat, y: j.jfloat, z: j.jfloat) callconv(.c) j.jboolean {
    const e = instance.load(.acquire) orelse return 0;
    if (timestamp_ns < 0) return 0;
    return @intFromBool(e.head_pose.pushExternal(c.fa_monotonic_ns(), @intCast(timestamp_ns), .{ .w = w, .x = x, .y = y, .z = z }));
}
fn recenterHeadPose(_: Env, _: j.jobject) callconv(.c) j.jboolean {
    const e = instance.load(.acquire) orelse return 0;
    return @intFromBool(e.head_pose.recenter(c.fa_monotonic_ns()));
}
fn clearHeadPose(_: Env, _: j.jobject) callconv(.c) void {
    if (instance.load(.acquire)) |e| e.head_pose.clear();
}
fn writeSpectrum(bytes: []u8, power: @import("nodes/spectrum.zig").Power) j.jboolean {
    std.mem.writeInt(u32, bytes[0..4], @bitCast(power.low), .little);
    std.mem.writeInt(u32, bytes[4..8], @bitCast(power.mid), .little);
    std.mem.writeInt(u32, bytes[8..12], @bitCast(power.high), .little);
    std.mem.writeInt(u32, bytes[12..16], power.sequence, .little);
    return @intFromBool(power.sequence != 0);
}
fn getPlaybackStatus(env: Env, _: j.jobject) callconv(.c) j.jobject {
    const e = engine() orelse return null;
    if (e.state.load(.acquire) == 0) return null;
    const class = env.*.*.FindClass.?(env, "com/mocharealm/foundation/audio/PlaybackStatus");
    if (class == null) return null;
    defer env.*.*.DeleteLocalRef.?(env, class);
    const constructor = env.*.*.GetMethodID.?(env, class, "<init>", "(JJZFJ)V");
    if (constructor == null) return null;
    const s = e.status();
    const values = [_]j.jvalue{ .{ .j = @bitCast(s.position_ms) }, .{ .j = @bitCast(s.duration_ms) }, .{ .z = @intCast(s.paused) }, .{ .f = s.speed }, .{ .j = @bitCast(s.generation) } };
    return env.*.*.NewObjectA.?(env, class, constructor, &values);
}
fn extractMetadataFdDirect(env: Env, _: j.jobject, fd: j.jint) callconv(.c) j.jobject {
    var source = Decoder.openFd(allocator, fd, 48000, 2) catch return null;
    defer source.deinit();
    const bytes = @import("metadata.zig").wire(allocator, &source) catch return null;
    return ownedBuffer(env, bytes);
}
// Retained for the existing JNI ABI. View lifetime is now JVM managed.
fn releaseMetadataBuffer(_: Env, _: j.jobject, _: j.jobject) callconv(.c) void {}
const Wire = struct {
    bytes: []const u8,
    offset: usize = 0,
    fn int(self: *Wire) !u32 {
        if (self.offset > self.bytes.len or self.bytes.len - self.offset < 4) return error.Truncated;
        const value = std.mem.readInt(u32, self.bytes[self.offset..][0..4], .little);
        self.offset += 4;
        return value;
    }
    fn string(self: *Wire) ![]const u8 {
        const count = try self.int();
        if (count > self.bytes.len - self.offset) return error.Truncated;
        const value = self.bytes[self.offset..][0..count];
        self.offset += count;
        return value;
    }
};
fn getMetadata(env: Env, _: j.jobject) callconv(.c) j.jobject {
    var request: Request = .{ .kind = .metadata };
    if (submit(&request) == 0) return null;
    const bytes = request.bytes orelse return null;
    defer allocator.free(bytes);
    var wire: Wire = .{ .bytes = bytes };
    if ((wire.int() catch return null) != @import("metadata.zig").magic) return null;
    const count = wire.int() catch return null;
    var texts: [5][]const u8 = @splat("");
    var numbers: [3]i32 = @splat(0);
    var duration: i64 = 0;
    for (0..count) |_| {
        const key = wire.string() catch return null;
        const value = wire.string() catch return null;
        for ([_][]const u8{ "title", "artist", "album", "genre", "lyrics" }, 0..) |name, i| if (std.mem.eql(u8, key, name)) {
            texts[i] = value;
        };
        for ([_][]const u8{ "date", "track", "disc" }, 0..) |name, i| if (std.mem.eql(u8, key, name)) {
            const end = std.mem.indexOfAny(u8, value, "/- ") orelse value.len;
            numbers[i] = std.fmt.parseInt(i32, value[0..end], 10) catch 0;
        };
        if (std.mem.eql(u8, key, "duration")) {
            const seconds = std.fmt.parseFloat(f64, value) catch 0;
            if (std.math.isFinite(seconds) and seconds > 0 and seconds < 1.0e12) duration = @intFromFloat(seconds * 1000);
        }
    }
    const class = env.*.*.FindClass.?(env, "com/mocharealm/foundation/audio/TrackMetadata");
    if (class == null) return null;
    defer env.*.*.DeleteLocalRef.?(env, class);
    const constructor = env.*.*.GetMethodID.?(env, class, "<init>", "(Ljava/lang/String;Ljava/lang/String;Ljava/lang/String;Ljava/lang/String;Ljava/lang/String;IIIJ)V");
    if (constructor == null) return null;
    var values: [9]j.jvalue = undefined;
    for (texts, 0..) |text, i| values[i] = .{ .l = toString(env, text) };
    defer for (values[0..5]) |value| env.*.*.DeleteLocalRef.?(env, value.l);
    for (numbers, 0..) |value, i| values[i + 5] = .{ .i = value };
    values[8] = .{ .j = duration };
    return env.*.*.NewObjectA.?(env, class, constructor, &values);
}
fn extractMetadataFd(env: Env, _: j.jobject, fd: j.jint, tags: j.jobject) callconv(.c) j.jbyteArray {
    var source = Decoder.openFd(allocator, fd, 48000, 2) catch return null;
    defer source.deinit();
    const bytes = @import("metadata.zig").wire(allocator, &source) catch return null;
    defer allocator.free(bytes);
    const class = env.*.*.GetObjectClass.?(env, tags);
    if (class == null) return null;
    defer env.*.*.DeleteLocalRef.?(env, class);
    const put = env.*.*.GetMethodID.?(env, class, "put", "(Ljava/lang/Object;Ljava/lang/Object;)Ljava/lang/Object;");
    if (put == null) return null;
    var wire: Wire = .{ .bytes = bytes };
    _ = wire.int() catch return null;
    const count = wire.int() catch return null;
    for (0..count) |_| {
        const key = toString(env, wire.string() catch return null);
        defer env.*.*.DeleteLocalRef.?(env, key);
        const value = toString(env, wire.string() catch return null);
        defer env.*.*.DeleteLocalRef.?(env, value);
        const args = [_]j.jvalue{ .{ .l = key }, .{ .l = value } };
        const old = env.*.*.CallObjectMethodA.?(env, tags, put, &args);
        env.*.*.DeleteLocalRef.?(env, old);
        if (env.*.*.ExceptionCheck.?(env) != 0) return null;
    }
    const cover_length = wire.int() catch return null;
    if (cover_length == 0 or cover_length > bytes.len - wire.offset) return null;
    const result = env.*.*.NewByteArray.?(env, @intCast(cover_length));
    if (result != null) env.*.*.SetByteArrayRegion.?(env, result, 0, @intCast(cover_length), @ptrCast(bytes[wire.offset..].ptr));
    return result;
}
fn getDiagnosticLog(env: Env, _: j.jobject) callconv(.c) j.jstring {
    const e = engine() orelse return toString(env, "Zig audio: device unavailable");
    var buffer: [512]u8 = undefined;
    const error_code = e.last_error.load(.acquire);
    const last_error = if (error_code == 0) "none" else @errorName(@errorFromInt(@as(u16, @intCast(error_code))));
    const text = std.fmt.bufPrint(&buffer, "backend=zig\nrender_route={s}\nscene_signal={s}\nscene_buffered_slots={d}\nposition_ms={d}\nbuffered_frames={d}\nunderruns={d}\nlast_error={s}\nmix_style={s}\nmix_span_ms={d}\nmix_fallback={s}\nmix_stems_unready_frames_total={d}", .{
        @tagName(e.render_route.load(.monotonic)),   @tagName(e.scene_signal.load(.monotonic)), e.scene_buffered_slots.load(.monotonic),   e.position.load(.acquire),                                  e.output.available(), e.underruns.load(.acquire), last_error,
        @tagName(e.executed_style.load(.monotonic)), e.executed_span_ms.load(.monotonic),       @tagName(e.mix_fallback.load(.monotonic)), e.render_nodes.separated_mixer.dry_frames.load(.monotonic),
    }) catch return null;
    return toString(env, text);
}
const Clock = extern struct { position_ms: u64, is_paused: u8, duration_ms: u64 };
fn clock(out: ?*Clock) callconv(.c) bool {
    const target = out orelse return false;
    const e = instance.load(.acquire) orelse return false;
    const status = e.status();
    if (status.duration_ms == 0) return false;
    target.* = .{ .position_ms = status.position_ms, .is_paused = @intCast(status.paused), .duration_ms = status.duration_ms };
    return true;
}
fn rms() callconv(.c) f32 {
    return if (instance.load(.acquire)) |e| e.outputRms() else 0;
}
fn calculateEbuR128Album(env: Env, _: j.jobject, descriptors: j.jintArray) callconv(.c) j.jfloatArray {
    const count = env.*.*.GetArrayLength.?(env, descriptors);
    if (count <= 0 or count > 100000) return null;
    const fds = allocator.alloc(j.jint, @intCast(count)) catch return null;
    defer allocator.free(fds);
    env.*.*.GetIntArrayRegion.?(env, descriptors, 0, count, fds.ptr);
    if (env.*.*.ExceptionCheck.?(env) != 0) return null;
    const gains = allocator.alloc(f32, @as(usize, @intCast(count)) + 1) catch return null;
    defer allocator.free(gains);
    var album: std.ArrayList(f64) = .empty;
    defer album.deinit(allocator);
    const Analyzer = @import("loudness.zig").Analyzer;
    for (fds, 0..) |fd, i| {
        gains[i] = std.math.nan(f32);
        var source = Decoder.openFd(allocator, fd, 48000, 2) catch continue;
        defer source.deinit();
        var analyzer = Analyzer.init(allocator);
        defer analyzer.deinit();
        var valid = true;
        while (true) {
            const pcm = source.read() catch {
                valid = false;
                break;
            };
            if (pcm.len == 0) break;
            analyzer.add(pcm) catch {
                valid = false;
                break;
            };
        }
        if (valid) {
            gains[i] = Analyzer.gain(analyzer.blocks.items);
            album.appendSlice(allocator, analyzer.blocks.items) catch return null;
        }
    }
    gains[gains.len - 1] = Analyzer.gain(album.items);
    const result = env.*.*.NewFloatArray.?(env, count + 1);
    if (result != null) env.*.*.SetFloatArrayRegion.?(env, result, 0, count + 1, gains.ptr);
    return result;
}
// AI features are deliberately disabled for this migration. These compatibility
// entry points report Off and never load a model or claim successful inference.
fn setKaraokeEnabled(_: Env, _: j.jobject, _: j.jboolean) callconv(.c) void {}
fn setKaraokeFadeMs(_: Env, _: j.jobject, _: j.jint) callconv(.c) void {}
fn getKaraokeStatusDirect(env: Env, _: j.jobject, object: j.jobject) callconv(.c) j.jboolean {
    const bytes = writableDirect(env, object, 8) orelse return 0;
    @memset(bytes[0..8], 0);
    return 1;
}
fn decodeMusicAnalysisPcm(_: Env, _: j.jobject, _: j.jint) callconv(.c) j.jobject {
    return null;
}
pub export fn JNI_OnLoad(_: [*c]j.JavaVM, _: ?*anyopaque) callconv(.c) j.jint {
    vm_unloading.store(false, .release);
    return j.JNI_VERSION_1_6;
}

pub export fn JNI_OnUnload(_: [*c]j.JavaVM, _: ?*anyopaque) callconv(.c) void {
    // Invocation spec: unknown Java context. Never call arbitrary Java
    // cancel/close here. Normal unload requires all owner pins to be gone.
    vm_unloading.store(true, .release);
    if (cleanup_count.load(.acquire) == 0) {
        if (instance.swap(null, .acq_rel)) |value| value.destroy();
    }
}

comptime {
    const prefix = "Java_com_mocharealm_foundation_audio_AudioEngine_";
    for (.{ "init", "play", "playFd", "pause", "resume", "stop", "addToQueue", "addToQueueFd", "clearQueue", "setQueueIndex", "getQueueIndex", "moveQueueItem", "seekTo", "skipToNext", "skipToPrevious", "setCrossfadeDuration", "setEbuR128Enabled", "setAlbumReplayGain", "setEqualizer", "setQueueEbuR128Gain", "setPlayMode", "setSilenceRemoval", "getPlaybackStatusDirect", "getSpectrumPowerDirect", "getVisualSpectrumDirect", "extractMetadataFdDirect", "releaseMetadataBuffer", "getDiagnosticLog", "calculateEbuR128Album", "setKaraokeEnabled", "setKaraokeFadeMs", "getKaraokeStatusDirect", "decodeMusicAnalysisPcm" }) |name| {
        @export(&@field(@This(), name), .{ .name = prefix ++ name });
    }
    @export(&releaseMetadataBuffer, .{ .name = prefix ++ "releaseMusicAnalysisPcm" });
    @export(&calculateEbuR128Album, .{ .name = prefix ++ "calculateReplayGainAlbum" });
    @export(&setEbuR128Enabled, .{ .name = prefix ++ "setReplayGainEnabled" });
    @export(&setQueueEbuR128Gain, .{ .name = prefix ++ "setQueueReplayGain" });
    @export(&clock, .{ .name = "mf_get_playback_clock" });
    @export(&rms, .{ .name = "mf_get_audio_rms" });
    @export(&getMetadata, .{ .name = prefix ++ "getMetadata" });
    @export(&extractMetadataFd, .{ .name = prefix ++ "extractMetadataFd" });
    @export(&setSoundstageCrossfade, .{ .name = prefix ++ "setSoundstageCrossfade" });
    @export(&setRoomTailStrength, .{ .name = prefix ++ "setRoomTailStrength" });
    @export(&getPlaybackStatus, .{ .name = prefix ++ "getPlaybackStatus" });
    for (.{ "outputInfoDirect", "setOutputLayoutDirect", "setOutputChannelsDirect", "setHeadphoneHrirDirect", "useBuiltinHeadphoneHrir", "prepareJocAssetDirect" }) |name|
        @export(&@field(@This(), name), .{ .name = prefix ++ name });
    @export(&prepareAndroidSoftwareSpatialRoute, .{ .name = prefix ++ "prepareAndroidSoftwareSpatialRoute" });
    @export(&prewarmAndroidHeadphoneHrir, .{ .name = prefix ++ "prewarmAndroidHeadphoneHrir" });
    @export(&unspatializedAndroidRouteId, .{ .name = prefix ++ "unspatializedAndroidRouteId" });
    @export(&configureAndroidHeadphoneRoute, .{ .name = prefix ++ "configureAndroidHeadphoneRoute" });
    for (.{ "headPoseMonotonicNs", "headPoseCapabilities", "configureHeadPoseDirect", "pushHeadPose", "recenterHeadPose", "clearHeadPose" }) |name|
        @export(&@field(@This(), name), .{ .name = prefix ++ name });
    @export(&playSource, .{ .name = prefix ++ "playSource" });
    @export(&playRetainedSource, .{ .name = prefix ++ "playRetainedSource" });
    @export(&playPath, .{ .name = prefix ++ "playPath" });
    @export(&prepareSource, .{ .name = prefix ++ "prepareSource" });
    @export(&prepareTransitionSource, .{ .name = prefix ++ "prepareTransitionSource" });
    @export(&prepareRetainedTransitionSource, .{ .name = prefix ++ "prepareRetainedTransitionSource" });
    @export(&prepareTransitionPath, .{ .name = prefix ++ "prepareTransitionPath" });
    @export(&cancelPreparedTransition, .{ .name = prefix ++ "cancelPreparedTransition" });
    @export(&getPresentedTransition, .{ .name = prefix ++ "getPresentedTransition" });
    @export(&setStemSeparator, .{ .name = prefix ++ "setStemSeparator" });
    @export(&setAutoMixSeparator, .{ .name = prefix ++ "setAutoMixSeparator" });
    @export(&setSingPitch, .{ .name = prefix ++ "setSingPitch" });
    @export(&setStemGain, .{ .name = prefix ++ "setStemGain" });
    @export(&setMixHints, .{ .name = prefix ++ "setMixHints" });
    @export(&getPresentationClock, .{ .name = prefix ++ "getPresentationClock" });
    @export(&getPresentedOverlapV1, .{ .name = prefix ++ "getPresentedOverlapV1" });
    @export(&sourceFailed, .{ .name = prefix ++ "sourceFailed" });
    for (.{ "castStreamOpen", "castStreamAwait", "castStreamSeek", "castStreamClose" }) |name| @export(&@field(@This(), name), .{ .name = prefix ++ name });
}
