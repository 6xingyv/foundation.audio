use ebur128::{EbuR128, Mode};
use jni::JNIEnv;
use jni::objects::{JClass, JIntArray};
use jni::sys::jfloatArray;
use source::AudioSource;
use std::sync::Arc;
use std::sync::atomic::AtomicBool;

const ANALYSIS_SAMPLE_RATE: u32 = 48_000;
const ANALYSIS_CHANNELS: u16 = 2;
/// EBU R128 programme loudness target.
const EBU_R128_TARGET_LUFS: f64 = -23.0;

/// Analyze one album in a single JNI call.
///
/// The returned array contains one EBU R128 gain per input fd, followed by the
/// Album Gain calculated from all successfully decoded tracks using the joint
/// EBU R128 gate. Failed/silent tracks are represented by NaN and are excluded
/// from the album measurement. The JNI name is retained for source and binary
/// compatibility with the previous ReplayGain API.
#[unsafe(no_mangle)]
pub extern "system" fn Java_com_mocharealm_foundation_audio_AudioEngine_calculateReplayGainAlbum(
    env: JNIEnv,
    _class: JClass,
    fds: JIntArray,
) -> jfloatArray {
    calculate_ebu_r128_album(env, fds)
}

#[unsafe(no_mangle)]
pub extern "system" fn Java_com_mocharealm_foundation_audio_AudioEngine_calculateEbuR128Album(
    env: JNIEnv,
    _class: JClass,
    fds: JIntArray,
) -> jfloatArray {
    calculate_ebu_r128_album(env, fds)
}

fn calculate_ebu_r128_album(env: JNIEnv, fds: JIntArray) -> jfloatArray {
    let Ok(length) = env.get_array_length(&fds) else {
        return std::ptr::null_mut();
    };
    if length <= 0 {
        return std::ptr::null_mut();
    }

    let mut raw_fds = vec![0i32; length as usize];
    if env.get_int_array_region(&fds, 0, &mut raw_fds).is_err() {
        return std::ptr::null_mut();
    }

    let analyzers = raw_fds.into_iter().map(analyze_fd).collect::<Vec<_>>();
    let mut gains = analyzers
        .iter()
        .map(|analyzer| {
            analyzer
                .as_ref()
                .and_then(|analyzer| analyzer.loudness_global().ok())
                .and_then(gain_from_loudness)
                .unwrap_or(f32::NAN)
        })
        .collect::<Vec<_>>();

    let album_gain = EbuR128::loudness_global_multiple(analyzers.iter().filter_map(Option::as_ref))
        .ok()
        .and_then(gain_from_loudness)
        .unwrap_or(f32::NAN);
    gains.push(album_gain);

    let Ok(result) = env.new_float_array(gains.len() as i32) else {
        return std::ptr::null_mut();
    };
    if env.set_float_array_region(&result, 0, &gains).is_err() {
        return std::ptr::null_mut();
    }
    result.into_raw()
}

fn analyze_fd(fd: i32) -> Option<EbuR128> {
    let (mut source, _) = AudioSource::open_fd(fd).ok()?;
    // A fixed stereo analysis format makes states compatible for the joint
    // album gate and lets FFmpeg apply its channel-layout-aware downmix first.
    source.set_targets(ANALYSIS_SAMPLE_RATE, ANALYSIS_CHANNELS);
    let mut analyzer =
        EbuR128::new(u32::from(ANALYSIS_CHANNELS), ANALYSIS_SAMPLE_RATE, Mode::I).ok()?;
    let mut failed = false;
    source
        .decode_interleaved(Arc::new(AtomicBool::new(false)), |samples| {
            if analyzer.add_frames_f32(samples).is_err() {
                failed = true;
                false
            } else {
                true
            }
        })
        .ok()?;
    (!failed).then_some(analyzer)
}

fn gain_from_loudness(loudness_lufs: f64) -> Option<f32> {
    loudness_lufs
        .is_finite()
        .then(|| (EBU_R128_TARGET_LUFS - loudness_lufs).clamp(-60.0, 24.0) as f32)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn gain_targets_minus_twenty_three_lufs() {
        assert_eq!(gain_from_loudness(-23.0), Some(0.0));
        assert_eq!(gain_from_loudness(-18.0), Some(-5.0));
        assert_eq!(gain_from_loudness(-28.0), Some(5.0));
        assert_eq!(gain_from_loudness(f64::NEG_INFINITY), None);
    }
}
