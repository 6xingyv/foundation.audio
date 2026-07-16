//! JNI thin-wrapper around `engine::PlaybackEngine`.
//!
//! Every Java_… here converts arguments, calls a single engine method,
//! and returns. No orchestration, no threads, no fd lifetime tricks.

use engine::PlaybackEngine;
use jni::JNIEnv;
use jni::objects::{GlobalRef, JClass, JObject, JString};
use jni::sys::{jboolean, jint, jlong, jstring};
use std::sync::atomic::{AtomicU32, AtomicU64, Ordering};
use std::sync::{Arc, OnceLock};
use types::PlayMode;

const ENGINE_TAG: &str = "mf-jni";

static ENGINE: OnceLock<Arc<PlaybackEngine>> = OnceLock::new();
static ANDROID_CONTEXT: OnceLock<GlobalRef> = OnceLock::new();
static CLOCK_READ_CALLS: AtomicU64 = AtomicU64::new(0);
static CLOCK_READ_SUCCESSES: AtomicU64 = AtomicU64::new(0);
static CLOCK_LAST_POSITION_MS: AtomicU64 = AtomicU64::new(0);
static CLOCK_LAST_PAUSED: AtomicU32 = AtomicU32::new(1);

fn engine() -> &'static Arc<PlaybackEngine> {
    ENGINE.get_or_init(|| PlaybackEngine::new())
}

fn jboolean(value: bool) -> jboolean {
    value as jboolean
}

/// Lock-free playback snapshot for other in-process native renderers.
///
/// This deliberately has a plain C ABI rather than a JNI entry point: a renderer
/// such as lyrics-ui can read the audio clock on its render thread without a
/// Kotlin poll or a Java object allocation. `duration_ms == 0` means no active
/// track and is reported as `false` by [mf_get_playback_clock].
#[repr(C)]
pub struct MfPlaybackClock {
    pub position_ms: u64,
    pub is_paused: u8,
}

#[unsafe(no_mangle)]
pub extern "C" fn mf_get_playback_clock(out: *mut MfPlaybackClock) -> bool {
    CLOCK_READ_CALLS.fetch_add(1, Ordering::Relaxed);
    if out.is_null() {
        return false;
    }
    let state = engine().shared_state();
    let duration_ms = state.duration_ms.load(Ordering::Relaxed);
    if duration_ms == 0 {
        return false;
    }
    let sample_rate = state.sample_rate.load(Ordering::Relaxed);
    let current_frame = state.current_frame.load(Ordering::Relaxed);
    let position_ms = if sample_rate > 0 {
        current_frame.saturating_mul(1000) / sample_rate as u64
    } else {
        0
    };
    // SAFETY: the caller owns a valid pointer to a C-compatible MfPlaybackClock.
    unsafe {
        *out = MfPlaybackClock {
            position_ms,
            is_paused: state.is_paused.load(Ordering::Relaxed) as u8,
        };
    }
    CLOCK_READ_SUCCESSES.fetch_add(1, Ordering::Relaxed);
    CLOCK_LAST_POSITION_MS.store(position_ms, Ordering::Relaxed);
    CLOCK_LAST_PAUSED.store(state.is_paused.load(Ordering::Relaxed), Ordering::Relaxed);
    true
}

#[unsafe(no_mangle)]
pub extern "system" fn Java_com_mocharealm_foundation_audio_AudioEngine_getDiagnosticLog(
    env: JNIEnv,
    _class: JClass,
) -> jstring {
    let engine = engine();
    let state = engine.shared_state();
    let sample_rate = state.sample_rate.load(Ordering::Relaxed);
    let current_frame = state.current_frame.load(Ordering::Relaxed);
    let position_ms = if sample_rate == 0 {
        0
    } else {
        current_frame.saturating_mul(1_000) / u64::from(sample_rate)
    };
    let summary = format!(
        "state={:?}\nqueue_index={:?}\nposition_ms={}\ncurrent_frame={}\nsample_rate={}\nduration_ms={}\nis_paused={}\nplayback_generation={}\nrms={}\nclock_read_calls={}\nclock_read_successes={}\nclock_last_position_ms={}\nclock_last_paused={}\n\n-- buffered music-foundation logs --\n{}",
        engine.state(),
        engine.queue_index(),
        position_ms,
        current_frame,
        sample_rate,
        state.duration_ms.load(Ordering::Relaxed),
        state.is_paused.load(Ordering::Relaxed),
        state.playback_generation.load(Ordering::Relaxed),
        f32::from_bits(state.rms_level.load(Ordering::Relaxed)),
        CLOCK_READ_CALLS.load(Ordering::Relaxed),
        CLOCK_READ_SUCCESSES.load(Ordering::Relaxed),
        CLOCK_LAST_POSITION_MS.load(Ordering::Relaxed),
        CLOCK_LAST_PAUSED.load(Ordering::Relaxed),
        util::diagnostics::snapshot(),
    );
    env.new_string(summary)
        .map(|value| value.into_raw())
        .unwrap_or(std::ptr::null_mut())
}

/// Latest perceptual 0..1 output envelope for in-process visualizers. The symbol
/// name is retained as ABI, but the audio callback maps raw RMS/peak from dBFS so
/// normal music does not spend its entire visual range near zero.
#[unsafe(no_mangle)]
pub extern "C" fn mf_get_audio_rms() -> f32 {
    let state = engine().shared_state();
    f32::from_bits(state.rms_level.load(Ordering::Relaxed))
}

#[unsafe(no_mangle)]
pub extern "system" fn Java_com_mocharealm_foundation_audio_AudioEngine_init(
    env: JNIEnv,
    _class: JClass,
    context: JObject,
) {
    std::panic::set_hook(Box::new(|info| {
        util::log_e!(ENGINE_TAG, "rust panic: {}", info);
    }));

    if let Ok(vm) = env.get_java_vm() {
        if let Ok(global_ctx) = env.new_global_ref(context) {
            let context_ptr = global_ctx.as_obj().as_raw() as *mut std::ffi::c_void;
            if ANDROID_CONTEXT.set(global_ctx).is_ok() {
                // SAFETY: the VM is process-scoped and ANDROID_CONTEXT retains
                // the Java context for the remainder of the process.
                unsafe {
                    ndk_context::initialize_android_context(
                        vm.get_java_vm_pointer() as *mut std::ffi::c_void,
                        context_ptr,
                    );
                }
            }
        }
    }
    let _ = engine();
}

#[unsafe(no_mangle)]
pub extern "system" fn Java_com_mocharealm_foundation_audio_AudioEngine_play(
    mut env: JNIEnv,
    _class: JClass,
    path_jstr: JString,
) -> jboolean {
    let Ok(path) = env.get_string(&path_jstr) else {
        return jboolean(false);
    };
    let path: String = path.into();
    jboolean(engine().play_path(path))
}

#[unsafe(no_mangle)]
pub extern "system" fn Java_com_mocharealm_foundation_audio_AudioEngine_playFd(
    _env: JNIEnv,
    _class: JClass,
    fd: jint,
) -> jboolean {
    jboolean(engine().play_fd(fd as i32))
}

#[unsafe(no_mangle)]
pub extern "system" fn Java_com_mocharealm_foundation_audio_AudioEngine_pause(
    _env: JNIEnv,
    _class: JClass,
) {
    engine().pause();
}

#[unsafe(no_mangle)]
pub extern "system" fn Java_com_mocharealm_foundation_audio_AudioEngine_resume(
    _env: JNIEnv,
    _class: JClass,
) {
    engine().resume();
}

#[unsafe(no_mangle)]
pub extern "system" fn Java_com_mocharealm_foundation_audio_AudioEngine_stop(
    _env: JNIEnv,
    _class: JClass,
) {
    engine().stop();
}

#[unsafe(no_mangle)]
pub extern "system" fn Java_com_mocharealm_foundation_audio_AudioEngine_addToQueue(
    mut env: JNIEnv,
    _class: JClass,
    path_jstr: JString,
) -> jboolean {
    let Ok(path) = env.get_string(&path_jstr) else {
        return jboolean(false);
    };
    jboolean(engine().add_to_queue_path(path.into()))
}

#[unsafe(no_mangle)]
pub extern "system" fn Java_com_mocharealm_foundation_audio_AudioEngine_addToQueueFd(
    _env: JNIEnv,
    _class: JClass,
    fd: jint,
) -> jboolean {
    jboolean(engine().add_to_queue_fd(fd as i32))
}

#[unsafe(no_mangle)]
pub extern "system" fn Java_com_mocharealm_foundation_audio_AudioEngine_clearQueue(
    _env: JNIEnv,
    _class: JClass,
) {
    engine().clear_queue();
}

#[unsafe(no_mangle)]
pub extern "system" fn Java_com_mocharealm_foundation_audio_AudioEngine_setQueueIndex(
    _env: JNIEnv,
    _class: JClass,
    index: jint,
) -> jboolean {
    jboolean(index >= 0 && engine().set_queue_index(index as usize))
}

#[unsafe(no_mangle)]
pub extern "system" fn Java_com_mocharealm_foundation_audio_AudioEngine_getQueueIndex(
    _env: JNIEnv,
    _class: JClass,
) -> jint {
    engine().queue_index().unwrap_or(-1)
}

#[unsafe(no_mangle)]
pub extern "system" fn Java_com_mocharealm_foundation_audio_AudioEngine_seekTo(
    _env: JNIEnv,
    _class: JClass,
    position_ms: jlong,
) -> jboolean {
    jboolean(position_ms >= 0 && engine().seek(position_ms as u64))
}

#[unsafe(no_mangle)]
pub extern "system" fn Java_com_mocharealm_foundation_audio_AudioEngine_skipToNext(
    _env: JNIEnv,
    _class: JClass,
) -> jboolean {
    jboolean(engine().skip_next())
}

#[unsafe(no_mangle)]
pub extern "system" fn Java_com_mocharealm_foundation_audio_AudioEngine_skipToPrevious(
    _env: JNIEnv,
    _class: JClass,
) -> jboolean {
    let state = engine().shared_state();
    let sr = state.sample_rate.load(std::sync::atomic::Ordering::Relaxed);
    let frame = state
        .current_frame
        .load(std::sync::atomic::Ordering::Relaxed);
    let pos_ms = if sr > 0 { frame * 1000 / sr as u64 } else { 0 };
    if pos_ms > 3000 {
        jboolean(engine().seek(0))
    } else {
        jboolean(engine().skip_previous())
    }
}

#[unsafe(no_mangle)]
pub extern "system" fn Java_com_mocharealm_foundation_audio_AudioEngine_setCrossfadeDuration(
    _env: JNIEnv,
    _class: JClass,
    duration_ms: jint,
) -> jboolean {
    jboolean(duration_ms >= 0 && engine().set_crossfade_duration(duration_ms as u32))
}

#[unsafe(no_mangle)]
pub extern "system" fn Java_com_mocharealm_foundation_audio_AudioEngine_setReplayGainEnabled(
    _env: JNIEnv,
    _class: JClass,
    enabled: jboolean,
) {
    engine().set_replay_gain_enabled(enabled != 0);
}

#[unsafe(no_mangle)]
pub extern "system" fn Java_com_mocharealm_foundation_audio_AudioEngine_setPlayMode(
    _env: JNIEnv,
    _class: JClass,
    mode: jint,
) -> jboolean {
    match PlayMode::try_from(mode as i32) {
        Ok(mode) => {
            engine().set_play_mode(mode);
            jboolean(true)
        }
        Err(()) => jboolean(false),
    }
}

mod metadata_bindings;
