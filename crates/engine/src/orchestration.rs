//! Per-track session bookkeeping + crossfade execution. Split out of
//! `lib.rs` to keep the public engine surface readable.

use crate::{open_source_for_item, PlaybackEngine, TAG};
use renderer::{CrossfadeRecipe, Renderer};
use types::PlayerState;
use util::log_i;
use ringbuf::traits::Split;
use ringbuf::HeapRb;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::thread;
use std::time::Duration;

pub struct TrackSession {
    pub generation: u64,
    pub duration_ms: u64,
    cancel: Arc<AtomicBool>,
}

impl TrackSession {
    pub fn new(generation: u64, cancel: Arc<AtomicBool>, duration_ms: u64) -> Self {
        Self { generation, duration_ms, cancel }
    }
    pub fn cancel(&self) { self.cancel.store(true, Ordering::Release); }
    pub fn is_cancelled(&self) -> bool { self.cancel.load(Ordering::Acquire) }
    pub fn cancel_handle(&self) -> Arc<AtomicBool> { self.cancel.clone() }
}

pub(crate) fn trigger_crossfade(
    engine: &PlaybackEngine,
    _session: &Arc<TrackSession>,
    renderer: &Arc<Mutex<Renderer>>,
    sample_rate: u32,
    channels: u16,
    cross_start_frame: u64,
    xfade_ms: u64,
) {
    log_i!(TAG, "trigger_crossfade: sr={}, xfade_ms={}", sample_rate, xfade_ms);

    let mode = engine.play_mode();
    let next_item = {
        let mut q = engine.queue.lock().unwrap();
        q.peek_next(mode)
    };
    let Some(next_item) = next_item else {
        log_i!(TAG, "trigger_crossfade: no next, letting track finish");
        return;
    };

    let (mut source_b, mut meta_b) = match open_source_for_item(&next_item) {
        Ok(v) => v,
        Err(e) => {
            log_i!(TAG, "trigger_crossfade: open_source failed: {:?}", e);
            return;
        }
    };
    source_b.set_targets(sample_rate, channels);
    meta_b.sample_rate = sample_rate;
    meta_b.channels = channels;

    let cap = (sample_rate * channels as u32 * 10) as usize;
    let (mut prod_b, cons_b) = HeapRb::<f32>::new(cap).split();

    let xfade_cancel = Arc::new(AtomicBool::new(false));
    let xfade_cancel_dec = xfade_cancel.clone();
    thread::spawn(move || {
        let _ = source_b.decode_and_push(&mut prod_b, xfade_cancel_dec);
    });

    let cross_frames = (sample_rate as u64 * xfade_ms) / 1000;
    {
        let mut r = renderer.lock().unwrap();
        r.recipe_chain.push(Box::new(CrossfadeRecipe::new(
            cross_start_frame,
            cross_frames,
            cons_b,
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
    engine.shared_state.duration_ms.store(meta_b.duration_ms, Ordering::Relaxed);

    let new_gen = engine.session_gen.fetch_add(1, Ordering::AcqRel) + 1;
    let new_session = Arc::new(TrackSession::new(new_gen, xfade_cancel.clone(), meta_b.duration_ms));
    *engine.current_session.lock().unwrap() = Some(new_session.clone());

    let renderer_c = renderer.clone();
    let engine_handle = engine.arc_self();
    let new_session_c = new_session.clone();
    thread::spawn(move || {
        thread::sleep(Duration::from_millis(xfade_ms));
        if new_session_c.is_cancelled() { return; }

        let mut next_consumer = None;
        {
            let mut rnd = renderer_c.lock().unwrap();
            for recipe in &mut rnd.recipe_chain {
                if recipe.is_crossfade() {
                    if let Some(cons) = recipe.take_follow_consumer() {
                        next_consumer = Some(cons);
                    }
                }
            }
            if let Some(cons) = next_consumer {
                rnd.recipe_chain.retain(|r| !r.is_crossfade());
                rnd.lead_consumer = Some(cons);
                rnd.current_frame = (xfade_ms * sample_rate as u64) / 1000;
            }
        }
        engine_handle.shared_state.current_frame.store(
            (xfade_ms * sample_rate as u64) / 1000,
            Ordering::Relaxed,
        );
        *engine_handle.state.write().unwrap() = PlayerState::Playing;

        engine_handle.spawn_watcher(new_session_c.clone(), renderer_c, sample_rate, channels);
    });
}

#[allow(dead_code)]
fn _mark_used(_session: &Arc<TrackSession>) {}
