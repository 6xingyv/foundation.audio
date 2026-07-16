//! getMetadata / getPlaybackStatus / extractMetadataFd JNI bindings.

use jni::JNIEnv;
use jni::objects::{JByteBuffer, JClass, JObject};
use jni::sys::{jboolean, jbyteArray, jint, jobject};
use std::collections::HashMap;
use types::PlayerState;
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

    let title = env
        .new_string(m.title.as_deref().unwrap_or(""))
        .unwrap_or_default();
    let artist = env
        .new_string(m.artist.as_deref().unwrap_or(""))
        .unwrap_or_default();
    let album = env
        .new_string(m.album.as_deref().unwrap_or(""))
        .unwrap_or_default();
    let genre = env
        .new_string(m.genre.as_deref().unwrap_or(""))
        .unwrap_or_default();
    let lyrics = env
        .new_string(m.lyrics.as_deref().unwrap_or(""))
        .unwrap_or_default();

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
pub extern "system" fn Java_com_mocharealm_foundation_audio_AudioEngine_getPlaybackStatus<
    'local,
>(
    mut env: JNIEnv<'local>,
    _class: JClass<'local>,
) -> jobject {
    if engine().state() == PlayerState::Stopped {
        return std::ptr::null_mut();
    }
    let state = engine().shared_state();
    let sr = state.sample_rate.load(std::sync::atomic::Ordering::Relaxed);
    let frame = state
        .current_frame
        .load(std::sync::atomic::Ordering::Relaxed);
    let is_paused = state.is_paused.load(std::sync::atomic::Ordering::Relaxed) != 0;
    let duration_ms = state.duration_ms.load(std::sync::atomic::Ordering::Relaxed);
    let playback_generation = state
        .playback_generation
        .load(std::sync::atomic::Ordering::Acquire);
    let pos_ms = if sr > 0 { frame * 1000 / sr as u64 } else { 0 };

    match env.new_object(
        "com/mocharealm/foundation/audio/PlaybackStatus",
        "(JJZFJ)V",
        &[
            jni::objects::JValue::Long(pos_ms as i64),
            jni::objects::JValue::Long(duration_ms as i64),
            jni::objects::JValue::Bool(is_paused as u8),
            jni::objects::JValue::Float(1.0f32),
            jni::objects::JValue::Long(playback_generation as i64),
        ],
    ) {
        Ok(o) => o.into_raw(),
        Err(_) => std::ptr::null_mut(),
    }
}

/// Writes the playback snapshot into a caller-owned 32-byte direct buffer:
/// current_ms:u64, duration_ms:u64, paused:u32, speed:f32,
/// playback_generation:u64 (little endian).
/// This avoids constructing a Java object from JNI on every controller poll.
#[unsafe(no_mangle)]
pub extern "system" fn Java_com_mocharealm_foundation_audio_AudioEngine_getPlaybackStatusDirect(
    env: JNIEnv,
    _class: JClass,
    buffer: JByteBuffer,
) -> jboolean {
    if engine().state() == PlayerState::Stopped {
        return 0;
    }
    let Ok(capacity) = env.get_direct_buffer_capacity(&buffer) else {
        return 0;
    };
    let Ok(address) = env.get_direct_buffer_address(&buffer) else {
        return 0;
    };
    if capacity < 32 {
        return 0;
    }
    let state = engine().shared_state();
    let sample_rate = state.sample_rate.load(std::sync::atomic::Ordering::Relaxed);
    let frame = state
        .current_frame
        .load(std::sync::atomic::Ordering::Relaxed);
    let duration_ms = state.duration_ms.load(std::sync::atomic::Ordering::Relaxed);
    let current_ms = if sample_rate > 0 {
        frame.saturating_mul(1000) / sample_rate as u64
    } else {
        0
    };
    let paused = state.is_paused.load(std::sync::atomic::Ordering::Relaxed) as u32;
    let playback_generation = state
        .playback_generation
        .load(std::sync::atomic::Ordering::Acquire);
    // SAFETY: capacity was checked above and the direct buffer remains pinned for
    // the duration of this JNI call.
    let output = unsafe { std::slice::from_raw_parts_mut(address, 32) };
    output[0..8].copy_from_slice(&current_ms.to_le_bytes());
    output[8..16].copy_from_slice(&duration_ms.to_le_bytes());
    output[16..20].copy_from_slice(&paused.to_le_bytes());
    output[20..24].copy_from_slice(&1.0f32.to_le_bytes());
    output[24..32].copy_from_slice(&playback_generation.to_le_bytes());
    1
}

/// Extracts all tags + cover art from an fd without starting playback.
/// Fills `tags_map` (a Java HashMap<String,String>) and returns cover bytes.
#[unsafe(no_mangle)]
pub extern "system" fn Java_com_mocharealm_foundation_audio_AudioEngine_extractMetadataFd<
    'local,
>(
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
    let Some(format_ctx) = handle.input() else {
        return std::ptr::null_mut();
    };

    for (key, value) in collect_track_tags(format_ctx) {
        put_tag(&mut env, &tags_map, &key, &value);
    }

    // The tags were already copied into the Java map above. Building a complete
    // TrackMetadata here would duplicate every string (including embedded lyrics)
    // and copy the artwork into a Rust Vec before copying it again to Java. Copy
    // the attached packet straight into the result array instead.
    let cover = attached_cover(format_ctx).and_then(|bytes| {
        // SAFETY: the packet belongs to format_ctx and remains valid until handle
        // is dropped below. byte_array_from_slice completes the Java-side copy now.
        env.byte_array_from_slice(bytes)
            .ok()
            .map(|array| array.into_raw())
    });
    drop(handle);

    cover.unwrap_or(std::ptr::null_mut())
}

fn put_tag(env: &mut JNIEnv, map: &JObject, k: &str, v: &str) {
    let Ok(jk) = env.new_string(k) else {
        return;
    };
    let Ok(jv) = env.new_string(v) else {
        return;
    };
    if let Ok(ret) = env.call_method(
        map,
        "put",
        "(Ljava/lang/Object;Ljava/lang/Object;)Ljava/lang/Object;",
        &[(&jk).into(), (&jv).into()],
    ) {
        if let Ok(obj) = ret.l() {
            if !obj.is_null() {
                let _ = env.delete_local_ref(obj);
            }
        }
    }
    let _ = env.delete_local_ref(jk);
    let _ = env.delete_local_ref(jv);
}

/// One native-owned direct buffer containing all tags and the attached picture.
/// Wire format: `MFD1`, tag_count:i32, repeated UTF-8 key/value strings, then
/// cover_length:i32 and raw cover bytes. All integers are little endian.
#[unsafe(no_mangle)]
pub extern "system" fn Java_com_mocharealm_foundation_audio_AudioEngine_extractMetadataFdDirect(
    mut env: JNIEnv,
    _class: JClass,
    fd: jint,
) -> jobject {
    let handle = match FdFormatHandle::open(fd as i32) {
        Ok(handle) => handle,
        Err(_) => return std::ptr::null_mut(),
    };
    let Some(format_ctx) = handle.input() else {
        return std::ptr::null_mut();
    };

    let cover = attached_cover(format_ctx);
    // Reserve the artwork up front so appending a multi-megabyte cover does not
    // repeatedly move the already encoded metadata wire.
    let mut output = Vec::with_capacity(16 * 1024 + cover.map_or(0, |bytes| bytes.len()));
    output.extend_from_slice(b"MFD1");
    let count_offset = output.len();
    put_i32(&mut output, 0);
    let mut tag_count = 0i32;

    for (key, value) in collect_track_tags(format_ctx) {
        put_wire_tag(&mut output, &key, &value);
        tag_count += 1;
    }
    output[count_offset..count_offset + 4].copy_from_slice(&tag_count.to_le_bytes());

    match cover {
        Some(bytes) => {
            put_i32(&mut output, i32::try_from(bytes.len()).unwrap_or(i32::MAX));
            output.extend_from_slice(&bytes[..bytes.len().min(i32::MAX as usize)]);
        }
        None => put_i32(&mut output, 0),
    }
    drop(handle);
    direct_buffer(&mut env, output)
}

#[unsafe(no_mangle)]
pub extern "system" fn Java_com_mocharealm_foundation_audio_AudioEngine_releaseMetadataBuffer(
    env: JNIEnv,
    _class: JClass,
    buffer: JByteBuffer,
) {
    let Ok(address) = env.get_direct_buffer_address(&buffer) else {
        return;
    };
    let Ok(length) = env.get_direct_buffer_capacity(&buffer) else {
        return;
    };
    if address.is_null() || length == 0 {
        return;
    }
    // SAFETY: buffers returned by extractMetadataFdDirect are created from this
    // exact boxed slice and released exactly once by the Kotlin finally block.
    unsafe {
        let slice = std::ptr::slice_from_raw_parts_mut(address, length);
        drop(Box::from_raw(slice));
    }
}

fn put_i32(output: &mut Vec<u8>, value: i32) {
    output.extend_from_slice(&value.to_le_bytes());
}

fn put_string(output: &mut Vec<u8>, value: &str) {
    let bytes = value.as_bytes();
    put_i32(output, i32::try_from(bytes.len()).unwrap_or(i32::MAX));
    output.extend_from_slice(&bytes[..bytes.len().min(i32::MAX as usize)]);
}

fn put_wire_tag(output: &mut Vec<u8>, key: &str, value: &str) {
    put_string(output, key);
    put_string(output, value);
}

/// Merge only metadata that describes the audio track. FFmpeg exposes embedded
/// artwork as an ATTACHED_PIC stream whose metadata commonly contains
/// `title=Cover`; merging every stream used to overwrite the real song title and
/// could also collapse unrelated tracks onto the same album/cover cache key.
/// The best audio stream supplies a fallback, while container tags win when both
/// levels contain the same case-insensitive key.
fn collect_track_tags(format_ctx: &ffmpeg_next::format::context::Input) -> Vec<(String, String)> {
    let mut tags = Vec::<(String, String)>::new();
    let mut indices = HashMap::<String, usize>::new();

    let mut upsert = |key: &str, value: &str| {
        if key.eq_ignore_ascii_case("duration") {
            return;
        }
        let normalized = key.to_ascii_lowercase();
        if let Some(&index) = indices.get(&normalized) {
            tags[index] = (key.to_owned(), value.to_owned());
        } else {
            indices.insert(normalized, tags.len());
            tags.push((key.to_owned(), value.to_owned()));
        }
    };

    if let Some(audio_stream) = format_ctx.streams().best(ffmpeg_next::media::Type::Audio) {
        for (key, value) in audio_stream.metadata().iter() {
            upsert(key, value);
        }
    }
    for (key, value) in format_ctx.metadata().iter() {
        upsert(key, value);
    }
    drop(upsert);

    let duration_sec = format_ctx.duration() as f64 / ffmpeg_next::ffi::AV_TIME_BASE as f64;
    if duration_sec > 0.0 {
        tags.push(("duration".to_owned(), format!("{duration_sec:.3}")));
    }
    tags
}

fn attached_cover(format_ctx: &ffmpeg_next::format::context::Input) -> Option<&[u8]> {
    format_ctx.streams().find_map(|stream| {
        if !stream
            .disposition()
            .contains(ffmpeg_next::format::stream::Disposition::ATTACHED_PIC)
        {
            return None;
        }
        // SAFETY: AVStream and its attached packet stay owned by format_ctx for
        // the returned slice's lifetime. Callers consume/copy it before dropping
        // the FdFormatHandle.
        unsafe {
            let packet = &(*stream.as_ptr()).attached_pic;
            (!packet.data.is_null() && packet.size > 0)
                .then(|| std::slice::from_raw_parts(packet.data, packet.size as usize))
        }
    })
}

fn direct_buffer(env: &mut JNIEnv, bytes: Vec<u8>) -> jobject {
    if bytes.is_empty() {
        return std::ptr::null_mut();
    }
    let boxed = bytes.into_boxed_slice();
    let length = boxed.len();
    let address = Box::into_raw(boxed) as *mut u8;
    match unsafe { env.new_direct_byte_buffer(address, length) } {
        Ok(buffer) => buffer.into_raw(),
        Err(_) => {
            // SAFETY: JNI did not take ownership, so reconstruct and drop it.
            unsafe {
                let slice = std::ptr::slice_from_raw_parts_mut(address, length);
                drop(Box::from_raw(slice));
            }
            std::ptr::null_mut()
        }
    }
}
