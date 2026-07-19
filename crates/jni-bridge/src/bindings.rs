use jni::JNIEnv;
use jni::objects::{JClass, JObject, JString};
use jni::sys::{jboolean, jfloat, jint, jlong};
use types::PlayMode;

use super::state::{ANDROID_CONTEXT, ENGINE_TAG, engine, jboolean as to_jboolean};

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
        return to_jboolean(false);
    };
    let path: String = path.into();
    to_jboolean(engine().play_path(path))
}

#[unsafe(no_mangle)]
pub extern "system" fn Java_com_mocharealm_foundation_audio_AudioEngine_playFd(
    _env: JNIEnv,
    _class: JClass,
    fd: jint,
) -> jboolean {
    to_jboolean(engine().play_fd(fd as i32))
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
        return to_jboolean(false);
    };
    to_jboolean(engine().add_to_queue_path(path.into()))
}

#[unsafe(no_mangle)]
pub extern "system" fn Java_com_mocharealm_foundation_audio_AudioEngine_addToQueueFd(
    _env: JNIEnv,
    _class: JClass,
    fd: jint,
) -> jboolean {
    to_jboolean(engine().add_to_queue_fd(fd as i32))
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
    to_jboolean(index >= 0 && engine().set_queue_index(index as usize))
}

#[unsafe(no_mangle)]
pub extern "system" fn Java_com_mocharealm_foundation_audio_AudioEngine_getQueueIndex(
    _env: JNIEnv,
    _class: JClass,
) -> jint {
    engine().queue_index().unwrap_or(-1)
}

#[unsafe(no_mangle)]
pub extern "system" fn Java_com_mocharealm_foundation_audio_AudioEngine_moveQueueItem(
    _env: JNIEnv,
    _class: JClass,
    from: jint,
    to: jint,
) -> jboolean {
    to_jboolean(from >= 0 && to >= 0 && engine().move_queue_item(from as usize, to as usize))
}

#[unsafe(no_mangle)]
pub extern "system" fn Java_com_mocharealm_foundation_audio_AudioEngine_seekTo(
    _env: JNIEnv,
    _class: JClass,
    position_ms: jlong,
) -> jboolean {
    to_jboolean(position_ms >= 0 && engine().seek(position_ms as u64))
}

#[unsafe(no_mangle)]
pub extern "system" fn Java_com_mocharealm_foundation_audio_AudioEngine_skipToNext(
    _env: JNIEnv,
    _class: JClass,
) -> jboolean {
    to_jboolean(engine().skip_next())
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
        to_jboolean(engine().seek(0))
    } else {
        to_jboolean(engine().skip_previous())
    }
}

#[unsafe(no_mangle)]
pub extern "system" fn Java_com_mocharealm_foundation_audio_AudioEngine_setCrossfadeDuration(
    _env: JNIEnv,
    _class: JClass,
    duration_ms: jint,
) -> jboolean {
    to_jboolean(duration_ms >= 0 && engine().set_crossfade_duration(duration_ms as u32))
}

#[unsafe(no_mangle)]
pub extern "system" fn Java_com_mocharealm_foundation_audio_AudioEngine_setEbuR128Enabled(
    _env: JNIEnv,
    _class: JClass,
    enabled: jboolean,
) {
    engine().set_replay_gain_enabled(enabled != 0);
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
pub extern "system" fn Java_com_mocharealm_foundation_audio_AudioEngine_setQueueEbuR128Gain(
    _env: JNIEnv,
    _class: JClass,
    index: jint,
    gain_db: jfloat,
) -> jboolean {
    let gain = gain_db.is_finite().then_some(gain_db);
    to_jboolean(index >= 0 && engine().set_queue_replay_gain(index as usize, gain))
}

#[unsafe(no_mangle)]
pub extern "system" fn Java_com_mocharealm_foundation_audio_AudioEngine_setQueueReplayGain(
    env: JNIEnv,
    class: JClass,
    index: jint,
    gain_db: jfloat,
) -> jboolean {
    Java_com_mocharealm_foundation_audio_AudioEngine_setQueueEbuR128Gain(env, class, index, gain_db)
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
            to_jboolean(true)
        }
        Err(()) => to_jboolean(false),
    }
}
