//! Per-track session bookkeeping + crossfade execution. Split out of
//! `lib.rs` to keep the public engine surface readable.

use crate::{PlaybackEngine, TAG, open_source_for_item};
use renderer::{CrossfadeRecipe, Renderer, ReplayGainRecipe};
use ringbuf::HeapRb;
use ringbuf::traits::Split;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::thread;
use std::time::Duration;
use types::PlayerState;
use util::log_i;

pub struct TrackSession {
    pub generation: u64,
    pub duration_ms: u64,
    cancel: Arc<AtomicBool>,
    decoder_done: AtomicBool,
}

impl TrackSession {
    pub fn new(generation: u64, cancel: Arc<AtomicBool>, duration_ms: u64) -> Self {
        Self {
            generation,
            duration_ms,
            cancel,
            decoder_done: AtomicBool::new(false),
        }
    }
    pub fn cancel(&self) {
        self.cancel.store(true, Ordering::Release);
    }
    pub fn is_cancelled(&self) -> bool {
        self.cancel.load(Ordering::Acquire)
    }
    pub fn cancel_handle(&self) -> Arc<AtomicBool> {
        self.cancel.clone()
    }
    pub fn mark_decoder_done(&self) {
        self.decoder_done.store(true, Ordering::Release);
    }
    pub fn is_decoder_done(&self) -> bool {
        self.decoder_done.load(Ordering::Acquire)
    }
}

pub(crate) fn trigger_crossfade(
    engine: &PlaybackEngine,
    session: &Arc<TrackSession>,
    renderer: &Arc<Mutex<Renderer>>,
    sample_rate: u32,
    channels: u16,
    cross_start_frame: u64,
    xfade_ms: u64,
) -> bool {
    log_i!(
        TAG,
        "trigger_crossfade: sr={}, xfade_ms={}",
        sample_rate,
        xfade_ms
    );

    let mode = engine.play_mode();
    let next_item = {
        let mut q = engine.queue.lock().unwrap();
        q.peek_next(mode)
    };
    let Some(next_item) = next_item else {
        log_i!(TAG, "trigger_crossfade: no next, letting track finish");
        return false;
    };

    let (mut source_b, mut meta_b) = match open_source_for_item(&next_item) {
        Ok(v) => v,
        Err(e) => {
            log_i!(TAG, "trigger_crossfade: open_source failed: {:?}", e);
            return false;
        }
    };
    source_b.set_targets(sample_rate, channels);
    meta_b.sample_rate = sample_rate;
    meta_b.channels = channels;

    let cap = (sample_rate as usize)
        .saturating_mul(channels.max(1) as usize)
        .saturating_mul(10)
        .max(1024);
    let (mut prod_b, cons_b) = HeapRb::<f32>::new(cap).split();

    let xfade_cancel = Arc::new(AtomicBool::new(false));
    let new_gen = engine.session_gen.fetch_add(1, Ordering::AcqRel) + 1;
    let new_session = Arc::new(TrackSession::new(
        new_gen,
        xfade_cancel.clone(),
        meta_b.duration_ms,
    ));
    let xfade_cancel_dec = xfade_cancel.clone();
    let decode_session = new_session.clone();
    thread::spawn(move || {
        let _ = source_b.decode_and_push(&mut prod_b, xfade_cancel_dec);
        decode_session.mark_decoder_done();
    });

    let cross_frames = (sample_rate as u64 * xfade_ms) / 1000;
    let replay_gain = if engine.settings.read().unwrap().replay_gain_enabled {
        meta_b.replay_gain_db
    } else {
        None
    };
    {
        let mut r = renderer.lock().unwrap();
        r.recipe_chain
            .push(Box::new(CrossfadeRecipe::with_follow_gain(
                cross_start_frame,
                cross_frames,
                cons_b,
                replay_gain,
            )));
    }

    // Advance queue index NOW (not after xfade completes) so UI and the
    // engine's notion of "current track" stay consistent with the audio.
    // When peek_next was shuffle, this next() call will land on the same
    // precomputed index.
    {
        let mut q = engine.queue.lock().unwrap();
        let _ = q.next(mode);
    }
    *engine.current_metadata.write().unwrap() = Some(meta_b.clone());
    engine
        .shared_state
        .duration_ms
        .store(meta_b.duration_ms, Ordering::Relaxed);

    *engine.current_session.lock().unwrap() = Some(new_session.clone());

    let renderer_c = renderer.clone();
    let engine_handle = engine.arc_self();
    let new_session_c = new_session.clone();
    let old_session = session.clone();
    thread::spawn(move || {
        let crossfade_end = cross_start_frame.saturating_add(cross_frames.max(1));
        loop {
            if new_session_c.is_cancelled() {
                old_session.cancel();
                return;
            }
            if renderer_c.lock().unwrap().current_frame >= crossfade_end {
                break;
            }
            thread::sleep(Duration::from_millis(10));
        }

        let mut next_consumer = None;
        let mut follow_frames = 0;
        {
            let mut rnd = renderer_c.lock().unwrap();
            for recipe in &mut rnd.recipe_chain {
                if recipe.is_crossfade() {
                    follow_frames = recipe.follow_frames_consumed();
                    if let Some(cons) = recipe.take_follow_consumer() {
                        next_consumer = Some(cons);
                    }
                }
            }
            if let Some(cons) = next_consumer {
                rnd.recipe_chain.clear();
                if let Some(gain) = replay_gain {
                    rnd.recipe_chain.push(Box::new(ReplayGainRecipe::new(gain)));
                }
                rnd.lead_consumer = Some(cons);
                rnd.current_frame = follow_frames;
            }
        }
        old_session.cancel();
        engine_handle
            .shared_state
            .current_frame
            .store(follow_frames, Ordering::Relaxed);
        *engine_handle.state.write().unwrap() = PlayerState::Playing;

        engine_handle.spawn_watcher(new_session_c.clone(), renderer_c, sample_rate, channels);
    });
    true
}
