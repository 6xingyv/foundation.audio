#[cfg(not(target_os = "android"))]
use cpal::traits::{DeviceTrait, HostTrait, StreamTrait};
#[cfg(not(target_os = "android"))]
use cpal::{SampleFormat, Stream, StreamConfig};
#[cfg(target_os = "android")]
use oboe::{
    AudioOutputCallback, AudioOutputStreamSafe, AudioStream, AudioStreamAsync, AudioStreamBase,
    AudioStreamBuilder, ContentType, DataCallbackResult, Error as OboeError, Output,
    PerformanceMode, SampleRateConversionQuality, SharingMode, Stereo, Usage,
};
use ringbuf::HeapCons;
use ringbuf::traits::{Consumer, Observer};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use types::SharedEngineState;

trait AudioRecipe: Send {
    /// Processes a hardware buffer and returns how many samples the recipe
    /// supplied independently of the lead track.
    fn process(&mut self, buffer: &mut [f32], current_frame: u64, channels: u16) -> usize;
    fn take_follow_consumer(&mut self) -> Option<HeapCons<f32>> {
        None
    }
    fn is_crossfade(&self) -> bool {
        false
    }
    fn follow_frames_consumed(&self) -> u64 {
        0
    }
}

struct ReplayGainRecipe {
    scale: f32,
}

impl ReplayGainRecipe {
    fn new(gain_db: f32) -> Self {
        let gain_db = if gain_db.is_finite() {
            gain_db.clamp(-60.0, 24.0)
        } else {
            0.0
        };
        Self {
            scale: 10.0_f32.powf(gain_db / 20.0),
        }
    }
}

impl AudioRecipe for ReplayGainRecipe {
    fn process(&mut self, buffer: &mut [f32], _current_frame: u64, _channels: u16) -> usize {
        for sample in buffer.iter_mut() {
            *sample *= self.scale;
        }
        0
    }
}

struct CrossfadeRecipe {
    start_frame: u64,
    duration_frames: u64,
    follow_consumer: Option<HeapCons<f32>>,
    scratch_buffer: Vec<f32>,
    follow_scale: f32,
    follow_frames_consumed: u64,
}

impl CrossfadeRecipe {
    #[cfg(test)]
    fn new(start_frame: u64, duration_frames: u64, follow_consumer: HeapCons<f32>) -> Self {
        Self::with_follow_gain(start_frame, duration_frames, follow_consumer, None)
    }

    fn with_follow_gain(
        start_frame: u64,
        duration_frames: u64,
        follow_consumer: HeapCons<f32>,
        follow_gain_db: Option<f32>,
    ) -> Self {
        let follow_scale = ReplayGainRecipe::new(follow_gain_db.unwrap_or(0.0)).scale;
        Self {
            start_frame,
            duration_frames: duration_frames.max(1),
            follow_consumer: Some(follow_consumer),
            scratch_buffer: Vec::with_capacity(4096),
            follow_scale,
            follow_frames_consumed: 0,
        }
    }
}

impl AudioRecipe for CrossfadeRecipe {
    fn process(&mut self, buffer: &mut [f32], current_frame: u64, channels: u16) -> usize {
        let channels = channels.max(1) as usize;
        let len = buffer.len();
        if self.scratch_buffer.len() < len {
            self.scratch_buffer.resize(len, 0.0);
        }

        self.scratch_buffer.fill(0.0);
        let start_sample = self
            .start_frame
            .saturating_sub(current_frame)
            .saturating_mul(channels as u64)
            .min(len as u64) as usize;
        let follow_read = if let Some(cons) = &mut self.follow_consumer {
            cons.pop_slice(&mut self.scratch_buffer[start_sample..len])
        } else {
            0
        };

        self.follow_frames_consumed += (follow_read / channels) as u64;

        for (i, sample) in buffer.iter_mut().enumerate() {
            let frame_idx = current_frame + (i / channels) as u64;

            let fade_factor = if frame_idx < self.start_frame {
                0.0
            } else if frame_idx >= self.start_frame + self.duration_frames {
                1.0
            } else {
                (frame_idx - self.start_frame) as f32 / self.duration_frames as f32
            };

            let lead_gain = (1.0 - fade_factor).sqrt();
            let follow_gain = fade_factor.sqrt();

            // Apply gains. If follow_read < i, follow_buffer[i] is 0.0 (from fill)
            let lead_part = *sample * lead_gain;
            let follow_part = if i >= start_sample && i < start_sample + follow_read {
                self.scratch_buffer[i] * self.follow_scale * follow_gain
            } else {
                0.0
            };

            *sample = lead_part + follow_part;
        }

        if follow_read == 0 {
            0
        } else {
            start_sample + follow_read
        }
    }

    fn take_follow_consumer(&mut self) -> Option<HeapCons<f32>> {
        self.follow_consumer.take()
    }

    fn is_crossfade(&self) -> bool {
        true
    }

    fn follow_frames_consumed(&self) -> u64 {
        self.follow_frames_consumed
    }
}

pub struct Renderer {
    lead_consumer: Option<HeapCons<f32>>,
    recipe_chain: Vec<Box<dyn AudioRecipe>>,
    current_frame: u64,
    channels: u16,
    is_paused: bool,
}

impl Renderer {
    pub fn new(channels: u16) -> Self {
        Self {
            lead_consumer: None,
            recipe_chain: Vec::new(),
            current_frame: 0,
            channels: channels.max(1),
            is_paused: false,
        }
    }

    pub fn begin_track(
        &mut self,
        consumer: HeapCons<f32>,
        start_frame: u64,
        replay_gain_db: Option<f32>,
    ) {
        self.lead_consumer = Some(consumer);
        self.recipe_chain.clear();
        if let Some(gain) = replay_gain_db {
            self.recipe_chain
                .push(Box::new(ReplayGainRecipe::new(gain)));
        }
        self.current_frame = start_frame;
        self.is_paused = false;
    }

    pub fn begin_crossfade(
        &mut self,
        start_frame: u64,
        duration_frames: u64,
        follow_consumer: HeapCons<f32>,
        follow_gain_db: Option<f32>,
    ) {
        self.recipe_chain.retain(|recipe| !recipe.is_crossfade());
        self.recipe_chain
            .push(Box::new(CrossfadeRecipe::with_follow_gain(
                start_frame,
                duration_frames,
                follow_consumer,
                follow_gain_db,
            )));
    }

    pub fn finish_crossfade(&mut self, replay_gain_db: Option<f32>) -> Option<u64> {
        let recipe = self
            .recipe_chain
            .iter_mut()
            .find(|recipe| recipe.is_crossfade())?;
        let follow_frames = recipe.follow_frames_consumed();
        let consumer = recipe.take_follow_consumer()?;

        self.recipe_chain.clear();
        if let Some(gain) = replay_gain_db {
            self.recipe_chain
                .push(Box::new(ReplayGainRecipe::new(gain)));
        }
        self.lead_consumer = Some(consumer);
        self.current_frame = follow_frames;
        Some(follow_frames)
    }

    pub fn stop(&mut self) {
        self.is_paused = true;
        self.lead_consumer = None;
        self.recipe_chain.clear();
        self.current_frame = 0;
    }

    pub fn set_paused(&mut self, paused: bool) {
        self.is_paused = paused;
    }

    pub fn is_paused(&self) -> bool {
        self.is_paused
    }

    pub fn current_frame(&self) -> u64 {
        self.current_frame
    }

    /// Position of the follow track while a crossfade is active.
    pub fn crossfade_follow_frame(&self) -> Option<u64> {
        self.recipe_chain
            .iter()
            .find(|recipe| recipe.is_crossfade())
            .map(|recipe| recipe.follow_frames_consumed())
    }

    pub fn lead_is_empty(&self) -> bool {
        self.lead_consumer
            .as_ref()
            .map(|consumer| consumer.is_empty())
            .unwrap_or(true)
    }

    pub fn process_output(&mut self, output_buffer: &mut [f32]) {
        output_buffer.fill(0.0);

        if self.is_paused {
            return;
        }

        let read_len = if let Some(consumer) = &mut self.lead_consumer {
            consumer.pop_slice(output_buffer)
        } else {
            0
        };

        let mut supplied_len = 0;
        for recipe in &mut self.recipe_chain {
            supplied_len =
                supplied_len.max(recipe.process(output_buffer, self.current_frame, self.channels));
        }

        let channels = self.channels as usize;
        let rendered_len = read_len.max(supplied_len) / channels * channels;
        self.current_frame += (rendered_len / channels) as u64;
    }
}

pub struct AudioOutput {
    renderer: Arc<Mutex<Renderer>>,
    sample_rate: u32,
    channels: u16,
    device_signature: String,
    reconnect_requested: Arc<AtomicBool>,
    #[cfg(not(target_os = "android"))]
    _stream: Stream,
    #[cfg(target_os = "android")]
    _stream: AudioStreamAsync<Output, AndroidOutputCallback>,
}

#[cfg(target_os = "android")]
struct AndroidOutputCallback {
    renderer: Arc<Mutex<Renderer>>,
    shared_state: Arc<SharedEngineState>,
    reconnect_requested: Arc<AtomicBool>,
}

#[cfg(target_os = "android")]
impl AudioOutputCallback for AndroidOutputCallback {
    type FrameType = (f32, Stereo);

    fn on_audio_ready(
        &mut self,
        stream: &mut dyn AudioOutputStreamSafe,
        audio_data: &mut [(f32, f32)],
    ) -> DataCallbackResult {
        // Oboe supplies stereo PCM as one `(left, right)` value per frame, but
        // Renderer intentionally consumes the native interleaved sample buffer.
        // Oboe's callback storage is two adjacent f32 values per stereo frame,
        // so this view neither allocates nor copies on the real-time thread.
        let samples = unsafe {
            std::slice::from_raw_parts_mut(
                audio_data.as_mut_ptr().cast::<f32>(),
                audio_data.len() * 2,
            )
        };
        if let Ok(mut renderer) = self.renderer.try_lock() {
            renderer.process_output(samples);
        } else {
            samples.fill(0.0);
        }
        publish_rms(
            &self.shared_state,
            samples,
            stream.get_sample_rate().max(1) as u32,
            2,
        );
        DataCallbackResult::Continue
    }

    fn on_error_after_close(&mut self, _stream: &mut dyn AudioOutputStreamSafe, error: OboeError) {
        self.reconnect_requested.store(true, Ordering::Release);
        eprintln!("Oboe output stream disconnected: {error:?}");
    }
}

fn normalized_visual_level(rms: f32, peak: f32) -> f32 {
    fn dbfs(value: f32) -> f32 {
        20.0 * value.max(1.0e-6).log10()
    }

    // Raw PCM RMS spends almost all of its useful range below 0.2. Map the
    // musical range logarithmically and retain some peak energy so percussion
    // still produces a visible transient instead of disappearing in an RMS-only
    // average. The exported value is a visual-analysis envelope in 0..1.
    let rms_level = ((dbfs(rms) + 58.0) / 50.0).clamp(0.0, 1.0);
    let peak_level = ((dbfs(peak) + 46.0) / 43.0).clamp(0.0, 1.0);
    (rms_level * 0.78 + peak_level * 0.22)
        .clamp(0.0, 1.0)
        .powf(1.15)
}

fn publish_rms(state: &SharedEngineState, samples: &[f32], sample_rate: u32, channels: u16) {
    let (rms, peak) = if samples.is_empty() {
        (0.0, 0.0)
    } else {
        let sum = samples.iter().map(|sample| sample * sample).sum::<f32>();
        let peak = samples
            .iter()
            .fold(0.0f32, |value, sample| value.max(sample.abs()));
        ((sum / samples.len() as f32).sqrt(), peak)
    };
    let target = normalized_visual_level(rms, peak);
    let previous = f32::from_bits(state.rms_level.load(Ordering::Relaxed)).clamp(0.0, 1.0);
    let frame_count = samples.len() as f32 / channels.max(1) as f32;
    let dt = frame_count / sample_rate.max(1) as f32;
    let time_constant = if target > previous { 0.025 } else { 0.24 };
    let blend = 1.0 - (-dt / time_constant).exp();
    let envelope = previous + (target - previous) * blend.clamp(0.0, 1.0);
    state.rms_level.store(envelope.to_bits(), Ordering::Relaxed);
}

impl AudioOutput {
    pub fn renderer(&self) -> Arc<Mutex<Renderer>> {
        self.renderer.clone()
    }

    pub fn sample_rate(&self) -> u32 {
        self.sample_rate
    }

    pub fn channels(&self) -> u16 {
        self.channels
    }

    pub fn device_signature(&self) -> &str {
        &self.device_signature
    }

    pub fn reconnect_requested(&self) -> bool {
        self.reconnect_requested.load(Ordering::Acquire)
    }

    /// A best-effort identity for the current system default. Desktop CPAL
    /// backends expose the endpoint name; including its default format also
    /// catches in-place sample-rate/channel changes. Android route loss is
    /// signalled by Oboe's post-close error callback instead.
    pub fn default_device_signature() -> Option<String> {
        #[cfg(target_os = "android")]
        {
            return Some("android-default-oboe".to_string());
        }
        #[cfg(not(target_os = "android"))]
        {
            let host = cpal::default_host();
            let device = host.default_output_device()?;
            Some(device_signature(&device))
        }
    }

    #[cfg(not(target_os = "android"))]
    pub fn new(
        preferred_sample_rate: Option<u32>,
        shared_state: Arc<SharedEngineState>,
    ) -> Result<Self, anyhow::Error> {
        let host = cpal::default_host();
        let device = host
            .default_output_device()
            .ok_or_else(|| anyhow::anyhow!("No output device available"))?;
        let device_signature = device_signature(&device);

        let config = if let Some(pref_rate) = preferred_sample_rate {
            let mut configs: Vec<_> = device
                .supported_output_configs()?
                .filter(|config| {
                    matches!(
                        config.sample_format(),
                        SampleFormat::F32 | SampleFormat::I16
                    )
                })
                .collect();

            configs.sort_by(|a, b| {
                let score_fmt = |fmt: SampleFormat| match fmt {
                    SampleFormat::F32 => 2,
                    SampleFormat::I16 => 1,
                    _ => 0,
                };
                let cmp_fmt = score_fmt(b.sample_format()).cmp(&score_fmt(a.sample_format()));
                if cmp_fmt != std::cmp::Ordering::Equal {
                    return cmp_fmt;
                }

                let channel_score = |channels: u16| {
                    if channels == 2 {
                        2
                    } else if channels == 1 {
                        1
                    } else {
                        0
                    }
                };
                let cmp_ch = channel_score(b.channels()).cmp(&channel_score(a.channels()));
                if cmp_ch != std::cmp::Ordering::Equal {
                    return cmp_ch;
                }

                b.max_sample_rate().cmp(&a.max_sample_rate())
            });

            let best = configs
                .into_iter()
                .find(|c| pref_rate >= c.min_sample_rate() && pref_rate <= c.max_sample_rate());

            match best {
                Some(c) => c.with_sample_rate(pref_rate),
                None => device.default_output_config()?,
            }
        } else {
            device.default_output_config()?
        };

        let sample_rate: u32 = config.sample_rate();
        let channels = config.channels();
        let format = config.sample_format();

        let renderer = Arc::new(Mutex::new(Renderer::new(channels)));
        let renderer_clone = renderer.clone();
        let f32_shared_state = shared_state.clone();
        let reconnect_requested = Arc::new(AtomicBool::new(false));

        let stream_config: StreamConfig = config.clone().into();

        let stream = match format {
            SampleFormat::F32 => device.build_output_stream(
                &stream_config,
                move |data: &mut [f32], _: &cpal::OutputCallbackInfo| {
                    if let Ok(mut rnd) = renderer_clone.lock() {
                        rnd.process_output(data);
                    } else {
                        data.fill(0.0);
                    }
                    publish_rms(&f32_shared_state, data, sample_rate, channels);
                },
                {
                    let reconnect_requested = reconnect_requested.clone();
                    move |err| {
                        reconnect_requested.store(true, Ordering::Release);
                        eprintln!("An error occurred on the audio stream: {}", err);
                    }
                },
                None,
            )?,
            SampleFormat::I16 => {
                let mut f32_buf = Vec::new();
                let shared_state = shared_state.clone();
                device.build_output_stream(
                    &stream_config,
                    move |data: &mut [i16], _: &cpal::OutputCallbackInfo| {
                        f32_buf.resize(data.len(), 0.0);
                        f32_buf.fill(0.0);
                        if let Ok(mut rnd) = renderer_clone.lock() {
                            rnd.process_output(&mut f32_buf);
                        }
                        publish_rms(&shared_state, &f32_buf, sample_rate, channels);
                        for (i, sample) in f32_buf.iter().enumerate() {
                            data[i] = (sample.clamp(-1.0, 1.0) * i16::MAX as f32) as i16;
                        }
                    },
                    {
                        let reconnect_requested = reconnect_requested.clone();
                        move |err| {
                            reconnect_requested.store(true, Ordering::Release);
                            eprintln!("An error occurred on the audio stream: {}", err);
                        }
                    },
                    None,
                )?
            }
            _ => return Err(anyhow::anyhow!("Unsupported format: {:?}", format)),
        };

        stream.play()?;

        Ok(Self {
            renderer,
            sample_rate,
            channels,
            device_signature,
            reconnect_requested,
            _stream: stream,
        })
    }

    #[cfg(target_os = "android")]
    pub fn new(
        _preferred_sample_rate: Option<u32>,
        shared_state: Arc<SharedEngineState>,
    ) -> Result<Self, anyhow::Error> {
        let channels = 2u16;
        let renderer = Arc::new(Mutex::new(Renderer::new(channels)));
        let reconnect_requested = Arc::new(AtomicBool::new(false));
        let callback = AndroidOutputCallback {
            renderer: renderer.clone(),
            shared_state,
            reconnect_requested: reconnect_requested.clone(),
        };

        // Leave the sample rate unspecified so Oboe opens the new route at its
        // native rate. The decoder is retargeted to the actual rate below.
        let mut stream = AudioStreamBuilder::default()
            .set_performance_mode(PerformanceMode::LowLatency)
            .set_sharing_mode(SharingMode::Shared)
            .set_usage(Usage::Media)
            .set_content_type(ContentType::Music)
            .set_sample_rate_conversion_quality(SampleRateConversionQuality::Medium)
            .set_format_conversion_allowed(true)
            .set_channel_conversion_allowed(true)
            .set_format::<f32>()
            .set_channel_count::<Stereo>()
            .set_callback(callback)
            .open_stream()
            .map_err(|error| anyhow::anyhow!("open Oboe output: {error:?}"))?;
        let sample_rate = stream.get_sample_rate().max(1) as u32;
        stream
            .start()
            .map_err(|error| anyhow::anyhow!("start Oboe output: {error:?}"))?;

        Ok(Self {
            renderer,
            sample_rate,
            channels,
            device_signature: "android-default-oboe".to_string(),
            reconnect_requested,
            _stream: stream,
        })
    }
}

#[cfg(not(target_os = "android"))]
fn device_signature(device: &cpal::Device) -> String {
    let name = device.name().unwrap_or_else(|_| "<unnamed>".to_string());
    match device.default_output_config() {
        Ok(config) => format!(
            "{name}|{}|{}|{:?}",
            config.sample_rate(),
            config.channels(),
            config.sample_format(),
        ),
        Err(_) => name,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use ringbuf::HeapRb;
    use ringbuf::traits::{Producer, Split};

    #[test]
    fn visual_level_uses_the_musical_db_range() {
        let silence = normalized_visual_level(0.0, 0.0);
        let quiet = normalized_visual_level(0.01, 0.02);
        let normal = normalized_visual_level(0.10, 0.35);
        let loud = normalized_visual_level(0.30, 0.90);
        assert_eq!(silence, 0.0);
        assert!(quiet > 0.0);
        assert!(normal > quiet);
        assert!(loud > normal);
        assert!(loud <= 1.0);
    }

    #[test]
    fn underrun_does_not_advance_timeline() {
        let (_producer, consumer) = HeapRb::<f32>::new(8).split();
        let mut renderer = Renderer::new(2);
        renderer.lead_consumer = Some(consumer);
        renderer.process_output(&mut [0.0; 8]);
        assert_eq!(renderer.current_frame, 0);
    }

    #[test]
    fn timeline_advances_only_for_rendered_frames() {
        let (mut producer, consumer) = HeapRb::<f32>::new(8).split();
        producer.push_slice(&[1.0, 1.0, 1.0, 1.0]);
        let mut renderer = Renderer::new(2);
        renderer.lead_consumer = Some(consumer);
        renderer.process_output(&mut [0.0; 8]);
        assert_eq!(renderer.current_frame, 2);
    }

    #[test]
    fn replay_gain_rejects_non_finite_values() {
        let mut recipe = ReplayGainRecipe::new(f32::NAN);
        let mut samples = [0.5];
        recipe.process(&mut samples, 0, 2);
        assert_eq!(samples[0], 0.5);
    }

    #[test]
    fn crossfade_counts_follow_frames() {
        let (mut producer, consumer) = HeapRb::<f32>::new(8).split();
        producer.push_slice(&[1.0; 8]);
        let mut recipe = CrossfadeRecipe::new(0, 4, consumer);
        let mut output = [1.0; 8];
        assert_eq!(recipe.process(&mut output, 0, 2), 8);
        assert_eq!(recipe.follow_frames_consumed(), 4);
    }

    #[test]
    fn crossfade_starts_follow_at_the_boundary_inside_a_buffer() {
        let (mut lead_producer, lead_consumer) = HeapRb::<f32>::new(16).split();
        lead_producer.push_slice(&[1.0; 8]);
        let (mut follow_producer, follow_consumer) = HeapRb::<f32>::new(16).split();
        follow_producer.push_slice(&[1.0; 8]);

        let mut renderer = Renderer::new(2);
        renderer.begin_track(lead_consumer, 0, None);
        renderer.begin_crossfade(2, 4, follow_consumer, None);
        let mut output = [0.0; 8];
        renderer.process_output(&mut output);

        assert_eq!(renderer.current_frame(), 4);
        assert_eq!(renderer.crossfade_follow_frame(), Some(2));
        assert_eq!(follow_producer.occupied_len(), 4);
        assert_eq!(output[0], 1.0);
        assert_eq!(output[1], 1.0);
    }

    #[test]
    fn finishing_crossfade_promotes_follow_timeline() {
        let (mut lead_producer, lead_consumer) = HeapRb::<f32>::new(16).split();
        lead_producer.push_slice(&[1.0; 8]);
        let (mut follow_producer, follow_consumer) = HeapRb::<f32>::new(16).split();
        follow_producer.push_slice(&[1.0; 8]);

        let mut renderer = Renderer::new(2);
        renderer.begin_track(lead_consumer, 0, None);
        renderer.begin_crossfade(0, 4, follow_consumer, None);
        renderer.process_output(&mut [0.0; 8]);

        assert_eq!(renderer.finish_crossfade(None), Some(4));
        assert_eq!(renderer.current_frame(), 4);
        assert_eq!(renderer.crossfade_follow_frame(), None);
    }
}
