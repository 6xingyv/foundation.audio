mod level;
mod output;
mod recipes;

pub use output::AudioOutput;
use recipes::{AudioRecipe, CrossfadeRecipe, ReplayGainRecipe};
use ringbuf::HeapCons;
use ringbuf::traits::{Consumer, Observer};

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

#[cfg(test)]
mod tests {
    use super::level::normalized_visual_level;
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
