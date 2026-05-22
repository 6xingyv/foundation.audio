//! getMetadata / getPlaybackStatus / extractMetadataFd JNI bindings.

use jni::objects::{JClass, JObject};
use jni::sys::{jbyteArray, jint, jobject};
use jni::JNIEnv;
use util::fd_io::FdFormatHandle;

use crate::engine;

#[unsafe(no_mangle)]
pub extern "system" fn Java_com_mocharealm_foundation_audio_AudioEngine_getMetadata<'local>(
    mut env: JNIEnv<'local>,
    _class: JClass<'local>,
) -> jobject {
    let Some(m) = engine().current_metadata() else {
        return std::ptr::null_mut();
    };

    let class = "com/mocharealm/foundation/audio/TrackMetadata";
    let sig = "(Ljava/lang/String;Ljava/lang/String;Ljava/lang/String;Ljava/lang/String;Ljava/lang/String;IIIJ)V";

    let title = env.new_string(m.title.as_deref().unwrap_or("")).unwrap_or_default();
    let artist = env.new_string(m.artist.as_deref().unwrap_or("")).unwrap_or_default();
    let album = env.new_string(m.album.as_deref().unwrap_or("")).unwrap_or_default();
    let genre = env.new_string(m.genre.as_deref().unwrap_or("")).unwrap_or_default();
    let lyrics = env.new_string(m.lyrics.as_deref().unwrap_or("")).unwrap_or_default();

    match env.new_object(
        class,
        sig,
        &[
            (&title).into(),
            (&artist).into(),
            (&album).into(),
            (&genre).into(),
            (&lyrics).into(),
            jni::objects::JValue::Int(m.year.unwrap_or(0)),
            jni::objects::JValue::Int(m.track_number.unwrap_or(0)),
            jni::objects::JValue::Int(m.disc_number.unwrap_or(0)),
            jni::objects::JValue::Long(m.duration_ms as i64),
        ],
    ) {
        Ok(o) => o.into_raw(),
        Err(_) => std::ptr::null_mut(),
    }
}

#[unsafe(no_mangle)]
pub extern "system" fn Java_com_mocharealm_foundation_audio_AudioEngine_getPlaybackStatus<'local>(
    mut env: JNIEnv<'local>,
    _class: JClass<'local>,
) -> jobject {
    let state = engine().shared_state();
    let sr = state.sample_rate.load(std::sync::atomic::Ordering::Relaxed);
    let frame = state.current_frame.load(std::sync::atomic::Ordering::Relaxed);
    let is_paused = state.is_paused.load(std::sync::atomic::Ordering::Relaxed) != 0;
    let duration_ms = state.duration_ms.load(std::sync::atomic::Ordering::Relaxed);
    let pos_ms = if sr > 0 { frame * 1000 / sr as u64 } else { 0 };

    match env.new_object(
        "com/mocharealm/foundation/audio/PlaybackStatus",
        "(JJZF)V",
        &[
            jni::objects::JValue::Long(pos_ms as i64),
            jni::objects::JValue::Long(duration_ms as i64),
            jni::objects::JValue::Bool(is_paused as u8),
            jni::objects::JValue::Float(1.0f32),
        ],
    ) {
        Ok(o) => o.into_raw(),
        Err(_) => std::ptr::null_mut(),
    }
}

/// Extracts all tags + cover art from an fd without starting playback.
/// Fills `tags_map` (a Java HashMap<String,String>) and returns cover bytes.
#[unsafe(no_mangle)]
pub extern "system" fn Java_com_mocharealm_foundation_audio_AudioEngine_extractMetadataFd<'local>(
    mut env: JNIEnv<'local>,
    _class: JClass<'local>,
    fd: jint,
    tags_map: JObject<'local>,
) -> jbyteArray {
    let fd = fd as i32;
    let handle = match FdFormatHandle::open(fd) {
        Ok(h) => h,
        Err(_) => return std::ptr::null_mut(),
    };
    let format_ctx = handle.input();

    let duration_sec = format_ctx.duration() as f64 / ffmpeg_next::ffi::AV_TIME_BASE as f64;
    if duration_sec > 0.0 {
        put_tag(&mut env, &tags_map, "duration", &format!("{:.3}", duration_sec));
    }

    for (k, v) in format_ctx.metadata().iter() {
        if k.eq_ignore_ascii_case("duration") { continue; }
        put_tag(&mut env, &tags_map, k, v);
    }

    for stream in format_ctx.streams() {
        for (k, v) in stream.metadata().iter() {
            if k.eq_ignore_ascii_case("duration") { continue; }
            put_tag(&mut env, &tags_map, k, v);
        }
    }

    let cover = extract_cover(format_ctx);
    drop(handle);

    match cover {
        Some(data) => match env.byte_array_from_slice(&data) {
            Ok(arr) => arr.into_raw(),
            Err(_) => std::ptr::null_mut(),
        },
        None => std::ptr::null_mut(),
    }
}

fn put_tag(env: &mut JNIEnv, map: &JObject, k: &str, v: &str) {
    let Ok(jk) = env.new_string(k) else { return; };
    let Ok(jv) = env.new_string(v) else { return; };
    if let Ok(ret) = env.call_method(
        map,
        "put",
        "(Ljava/lang/Object;Ljava/lang/Object;)Ljava/lang/Object;",
        &[(&jk).into(), (&jv).into()],
    ) {
        if let Ok(obj) = ret.l() {
            if !obj.is_null() { let _ = env.delete_local_ref(obj); }
        }
    }
    let _ = env.delete_local_ref(jk);
    let _ = env.delete_local_ref(jv);
}

fn extract_cover(format_ctx: &ffmpeg_next::format::context::Input) -> Option<Vec<u8>> {
    for stream in format_ctx.streams() {
        unsafe {
            let av_stream = stream.as_ptr();
            let disposition = (*av_stream).disposition;
            if (disposition & ffmpeg_next::ffi::AV_DISPOSITION_ATTACHED_PIC) != 0 {
                let packet = &(*av_stream).attached_pic;
                if !packet.data.is_null() && packet.size > 0 {
                    let slice = std::slice::from_raw_parts(packet.data, packet.size as usize);
                    return Some(slice.to_vec());
                }
            }
        }
    }
    None
}
