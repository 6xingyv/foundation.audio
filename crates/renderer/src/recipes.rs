use ringbuf::HeapCons;
use ringbuf::traits::Consumer;

pub(super) trait AudioRecipe: Send {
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

pub(super) struct ReplayGainRecipe {
    scale: f32,
}

impl ReplayGainRecipe {
    pub(super) fn new(gain_db: f32) -> Self {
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

pub(super) struct CrossfadeRecipe {
    start_frame: u64,
    duration_frames: u64,
    follow_consumer: Option<HeapCons<f32>>,
    scratch_buffer: Vec<f32>,
    follow_scale: f32,
    follow_frames_consumed: u64,
}

impl CrossfadeRecipe {
    #[cfg(test)]
    pub(super) fn new(
        start_frame: u64,
        duration_frames: u64,
        follow_consumer: HeapCons<f32>,
    ) -> Self {
        Self::with_follow_gain(start_frame, duration_frames, follow_consumer, None)
    }

    pub(super) fn with_follow_gain(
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
