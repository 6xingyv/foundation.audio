//! foundation.audio playback engine.
//!
//! Owns the audio output, the current queue, and all orchestration
//! (track lifecycle, crossfade, watcher loop). Exposes a flat API that
//! JNI / CLI bindings can call without having to reason about threads
//! or ffmpeg.

use queue::Queue;
use renderer::{AudioOutput, Renderer};
use ringbuf::HeapRb;
use ringbuf::traits::Split;
use source::AudioSource;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, RwLock, Weak};
use std::thread;
use std::time::Duration;
use types::{
    MAX_CROSSFADE_DURATION_MS, PlayMode, PlaybackSettings, PlayerState, QueueItem,
    SharedEngineState, TrackMetadata,
};
use util::fd_io::{close_fd, duplicate_fd};
use util::log_i;

const TAG: &str = "mf-engine";

mod orchestration;
use orchestration::TrackSession;

pub struct PlaybackEngine {
    output: Mutex<Option<AudioOutput>>,
    /// Serializes user-initiated track changes with watcher/crossfade changes.
    pub(crate) transition: Mutex<()>,
    pub(crate) queue: Mutex<Queue>,
    settings: RwLock<PlaybackSettings>,
    pub(crate) current_metadata: RwLock<Option<TrackMetadata>>,
    pub(crate) current_session: Mutex<Option<Arc<TrackSession>>>,
    pub(crate) shared_state: Arc<SharedEngineState>,
    pub(crate) state: RwLock<PlayerState>,
    self_weak: Weak<PlaybackEngine>,
}

impl PlaybackEngine {
    pub fn new() -> Arc<Self> {
        let engine = Arc::new_cyclic(|self_weak| Self {
            output: Mutex::new(None),
            transition: Mutex::new(()),
            queue: Mutex::new(Queue::new()),
            settings: RwLock::new(PlaybackSettings::default()),
            current_metadata: RwLock::new(None),
            current_session: Mutex::new(None),
            shared_state: Arc::new(SharedEngineState::new()),
            state: RwLock::new(PlayerState::Stopped),
            self_weak: self_weak.clone(),
        });
        Self::spawn_output_device_monitor(&engine);
        engine
    }

    fn arc_self(&self) -> Arc<PlaybackEngine> {
        self.self_weak
            .upgrade()
            .expect("engine dropped while in use")
    }

    pub fn shared_state(&self) -> Arc<SharedEngineState> {
        self.shared_state.clone()
    }

    pub fn current_metadata(&self) -> Option<TrackMetadata> {
        self.current_metadata.read().unwrap().clone()
    }

    pub fn queue_index(&self) -> Option<i32> {
        self.queue
            .lock()
            .unwrap()
            .current_index()
            .and_then(|index| i32::try_from(index).ok())
    }

    pub fn queue_len(&self) -> usize {
        self.queue.lock().unwrap().len()
    }

    pub fn play_mode(&self) -> PlayMode {
        self.settings.read().unwrap().play_mode
    }

    pub fn set_play_mode(&self, mode: PlayMode) {
        self.settings.write().unwrap().play_mode = mode;
    }

    pub fn set_crossfade_duration(&self, ms: u32) -> bool {
        if ms > MAX_CROSSFADE_DURATION_MS {
            return false;
        }
        self.settings.write().unwrap().crossfade_duration_ms = ms;
        true
    }

    pub fn crossfade_duration_ms(&self) -> u32 {
        self.settings.read().unwrap().crossfade_duration_ms
    }

    pub fn set_replay_gain_enabled(&self, enabled: bool) {
        self.settings.write().unwrap().replay_gain_enabled = enabled;
    }

    pub fn state(&self) -> PlayerState {
        *self.state.read().unwrap()
    }

    pub fn add_to_queue_path(&self, path: String) -> bool {
        if path.trim().is_empty() {
            return false;
        }
        self.queue.lock().unwrap().add_path(path);
        true
    }

    /// Ownership: engine dups the fd and stores the duped copy.
    /// Callers may close their fd immediately after this returns.
    pub fn add_to_queue_fd(&self, fd: i32) -> bool {
        let Ok(duped) = duplicate_fd(fd) else {
            return false;
        };
        self.queue.lock().unwrap().add_fd(duped);
        true
    }

    pub fn clear_queue(&self) {
        let _transition = self.transition.lock().unwrap();
        self.stop_locked();
        self.clear_queue_locked();
    }

    fn clear_queue_locked(&self) {
        let mut q = self.queue.lock().unwrap();
        for item in q.drain() {
            if let QueueItem::Fd(fd) = item {
                close_fd(fd);
            }
        }
    }

    pub fn set_queue_index(&self, index: usize) -> bool {
        let _transition = self.transition.lock().unwrap();
        let (previous, item) = {
            let mut q = self.queue.lock().unwrap();
            let previous = q.current_index();
            let Some(item) = q.get(index).cloned() else {
                return false;
            };
            q.set_current_index(index);
            (previous, item)
        };
        if self.start_playback_locked(item) {
            true
        } else {
            self.queue.lock().unwrap().restore_current_index(previous);
            false
        }
    }

    pub fn skip_next(&self) -> bool {
        let _transition = self.transition.lock().unwrap();
        let mode = self.play_mode();
        let (previous, item) = {
            let mut queue = self.queue.lock().unwrap();
            (queue.current_index(), queue.next(mode))
        };
        match item {
            Some(item) => {
                if self.start_playback_locked(item) {
                    true
                } else {
                    self.queue.lock().unwrap().restore_current_index(previous);
                    false
                }
            }
            None => false,
        }
    }

    pub fn skip_previous(&self) -> bool {
        let _transition = self.transition.lock().unwrap();
        let mode = self.play_mode();
        let (previous, item) = {
            let mut queue = self.queue.lock().unwrap();
            (queue.current_index(), queue.previous(mode))
        };
        match item {
            Some(item) => {
                if self.start_playback_locked(item) {
                    true
                } else {
                    self.queue.lock().unwrap().restore_current_index(previous);
                    false
                }
            }
            None => false,
        }
    }

    pub fn pause(&self) {
        let _transition = self.transition.lock().unwrap();
        if !matches!(self.state(), PlayerState::Playing | PlayerState::Buffering) {
            return;
        }
        if let Some(out) = self.output.lock().unwrap().as_ref() {
            let renderer = out.renderer();
            if let Ok(mut renderer) = renderer.lock() {
                renderer.set_paused(true);
            }
        }
        *self.state.write().unwrap() = PlayerState::Paused;
        self.shared_state.is_paused.store(1, Ordering::Relaxed);
    }

    pub fn resume(&self) {
        let _transition = self.transition.lock().unwrap();
        if self.state() != PlayerState::Paused || self.current_session.lock().unwrap().is_none() {
            return;
        }
        if let Some(out) = self.output.lock().unwrap().as_ref() {
            let renderer = out.renderer();
            if let Ok(mut renderer) = renderer.lock() {
                renderer.set_paused(false);
            }
        }
        *self.state.write().unwrap() = PlayerState::Playing;
        self.shared_state.is_paused.store(0, Ordering::Relaxed);
    }

    pub fn stop(&self) {
        let _transition = self.transition.lock().unwrap();
        self.stop_locked();
    }

    fn stop_locked(&self) {
        self.cancel_current_session();
        if let Some(out) = self.output.lock().unwrap().as_ref() {
            let renderer = out.renderer();
            if let Ok(mut renderer) = renderer.lock() {
                renderer.stop();
            }
        }
        *self.state.write().unwrap() = PlayerState::Stopped;
        *self.current_metadata.write().unwrap() = None;
        self.shared_state.is_paused.store(1, Ordering::Relaxed);
        self.shared_state.current_frame.store(0, Ordering::Relaxed);
        self.shared_state.duration_ms.store(0, Ordering::Relaxed);
    }

    pub fn is_playing(&self) -> bool {
        matches!(self.state(), PlayerState::Playing)
    }

    /// Seek to absolute position in ms on the current track. Tears down
    /// and rebuilds the decoder thread.
    pub fn seek(&self, position_ms: u64) -> bool {
        let _transition = self.transition.lock().unwrap();
        let item = match self.queue.lock().unwrap().current() {
            Some(it) => it.clone(),
            None => return false,
        };
        let duration_ms = self
            .current_metadata()
            .map(|metadata| metadata.duration_ms)
            .unwrap_or(0);
        let position_ms = if duration_ms > 0 {
            position_ms.min(duration_ms)
        } else {
            position_ms
        };
        self.start_playback_at_locked(item, position_ms)
    }

    pub fn play_path(&self, path: String) -> bool {
        if path.trim().is_empty() {
            return false;
        }
        let _transition = self.transition.lock().unwrap();
        self.stop_locked();
        self.clear_queue_locked();
        self.queue.lock().unwrap().add_path(path.clone());
        self.queue.lock().unwrap().set_current_index(0);
        self.start_playback_locked(QueueItem::Path(path))
    }

    pub fn play_fd(&self, fd: i32) -> bool {
        let Ok(duped) = duplicate_fd(fd) else {
            return false;
        };
        let _transition = self.transition.lock().unwrap();
        self.stop_locked();
        self.clear_queue_locked();
        {
            let mut q = self.queue.lock().unwrap();
            q.add_fd(duped);
            q.set_current_index(0);
        }
        self.start_playback_locked(QueueItem::Fd(duped))
    }

    fn start_playback_locked(&self, item: QueueItem) -> bool {
        self.start_playback_at_locked_with_output(item, 0, false, false, true)
    }

    fn start_playback_at_locked(&self, item: QueueItem, seek_ms: u64) -> bool {
        self.start_playback_at_locked_with_output(item, seek_ms, false, false, false)
    }

    fn start_playback_at_locked_with_output(
        &self,
        item: QueueItem,
        seek_ms: u64,
        rebuild_output: bool,
        preserve_paused: bool,
        new_logical_play: bool,
    ) -> bool {
        log_i!(
            TAG,
            "start_playback_at: item={:?}, seek_ms={}",
            &item,
            seek_ms
        );

        let (mut source, mut metadata) = match open_source_for_item(&item) {
            Ok(v) => v,
            Err(e) => {
                log_i!(TAG, "start_playback_at: open failed: {:?}", e);
                return false;
            }
        };

        let preferred_rate = (metadata.sample_rate > 0).then_some(metadata.sample_rate);
        // Open a replacement before disturbing the active stream. If opening
        // the new default route fails, the current playback remains intact and
        // the monitor retries on its next pass.
        let mut replacement = if rebuild_output {
            match AudioOutput::new(preferred_rate, self.shared_state.clone()) {
                Ok(output) => Some(output),
                Err(error) => {
                    log_i!(TAG, "replacement AudioOutput::new failed: {:?}", error);
                    return false;
                }
            }
        } else {
            None
        };

        let mut out_guard = self.output.lock().unwrap();
        if out_guard.is_none() && replacement.is_none() {
            match AudioOutput::new(preferred_rate, self.shared_state.clone()) {
                Ok(output) => replacement = Some(output),
                Err(error) => {
                    log_i!(TAG, "AudioOutput::new failed: {:?}", error);
                    return false;
                }
            }
        }
        let replacing_output = replacement.is_some();
        let out = replacement
            .as_mut()
            .or_else(|| out_guard.as_mut())
            .expect("audio output must be available");
        let sample_rate = out.sample_rate();
        let channels = out.channels();
        metadata.sample_rate = sample_rate;
        metadata.channels = channels;

        if seek_ms > 0 && source.seek_to_ms(seek_ms).is_err() {
            log_i!(TAG, "start_playback_at: seek failed");
            return false;
        }
        source.set_targets(sample_rate, channels);

        let cap = playback_buffer_capacity(sample_rate, channels);
        let (mut prod, cons) = HeapRb::<f32>::new(cap).split();

        let cancel = Arc::new(AtomicBool::new(false));
        let session = Arc::new(TrackSession::new(cancel, metadata.duration_ms));

        let replay_gain = if self.settings.read().unwrap().replay_gain_enabled {
            metadata.replay_gain_db
        } else {
            None
        };
        let renderer = out.renderer();
        renderer.lock().unwrap().begin_track(
            cons,
            (seek_ms * sample_rate as u64) / 1000,
            replay_gain,
        );
        if replacing_output || preserve_paused {
            // A newly opened stream starts immediately. Hold it silent until
            // the old stream has been cancelled and dropped.
            renderer.lock().unwrap().set_paused(true);
        }

        let cancel_dec = session.cancel_handle();
        let decode_session = session.clone();
        thread::spawn(move || {
            let _ = source.decode_and_push(&mut prod, cancel_dec);
            decode_session.mark_decoder_done();
        });

        // Keep the old track and output alive until their replacements have
        // opened successfully. Failed route switches therefore do not stop
        // playback.
        self.cancel_current_session();
        if let Some(output) = replacement.take() {
            *out_guard = Some(output);
        }
        if !preserve_paused {
            renderer.lock().unwrap().set_paused(false);
        }

        *self.current_metadata.write().unwrap() = Some(metadata.clone());
        *self.state.write().unwrap() = if preserve_paused {
            PlayerState::Paused
        } else {
            PlayerState::Playing
        };

        self.shared_state
            .sample_rate
            .store(sample_rate, Ordering::Relaxed);
        self.shared_state
            .duration_ms
            .store(metadata.duration_ms, Ordering::Relaxed);
        self.shared_state
            .is_paused
            .store(preserve_paused as u32, Ordering::Relaxed);
        self.shared_state
            .current_frame
            .store((seek_ms * sample_rate as u64) / 1000, Ordering::Relaxed);
        if new_logical_play {
            self.shared_state
                .playback_generation
                .fetch_add(1, Ordering::Release);
        }

        *self.current_session.lock().unwrap() = Some(session.clone());

        drop(out_guard);

        self.spawn_watcher(session, renderer, sample_rate, channels);
        true
    }

    fn spawn_output_device_monitor(engine: &Arc<Self>) {
        let weak = Arc::downgrade(engine);
        thread::spawn(move || {
            loop {
                thread::sleep(Duration::from_millis(500));
                let Some(engine) = weak.upgrade() else {
                    break;
                };

                let should_rebuild = {
                    let output = engine.output.lock().unwrap();
                    output.as_ref().is_some_and(|output| {
                        output.reconnect_requested()
                            || AudioOutput::default_device_signature()
                                .is_some_and(|current| current != output.device_signature())
                    })
                };
                if should_rebuild {
                    engine.rebuild_output_device();
                }
            }
        });
    }

    fn rebuild_output_device(&self) {
        let _transition = self.transition.lock().unwrap();
        let state = self.state();
        if state == PlayerState::Stopped {
            // There is no decoder timeline to preserve. The next playback will
            // lazily open the then-current default device.
            self.output.lock().unwrap().take();
            return;
        }

        let item = match self.queue.lock().unwrap().current().cloned() {
            Some(item) => item,
            None => return,
        };
        let sample_rate = self.shared_state.sample_rate.load(Ordering::Relaxed);
        let current_frame = self.shared_state.current_frame.load(Ordering::Relaxed);
        let position_ms = if sample_rate == 0 {
            0
        } else {
            current_frame.saturating_mul(1000) / u64::from(sample_rate)
        };
        let paused = state == PlayerState::Paused;

        if self.start_playback_at_locked_with_output(item, position_ms, true, paused, false) {
            log_i!(
                TAG,
                "reopened default output at {} ms (paused={})",
                position_ms,
                paused
            );
        }
    }

    fn cancel_current_session(&self) {
        if let Some(sess) = self.current_session.lock().unwrap().take() {
            sess.cancel();
        }
    }

    pub(crate) fn is_current_session(&self, session: &Arc<TrackSession>) -> bool {
        self.current_session
            .lock()
            .unwrap()
            .as_ref()
            .is_some_and(|current| Arc::ptr_eq(current, session))
    }

    fn spawn_watcher(
        self: &Self,
        session: Arc<TrackSession>,
        renderer: Arc<Mutex<Renderer>>,
        sample_rate: u32,
        channels: u16,
    ) {
        let engine = self.arc_self();
        thread::spawn(move || {
            let duration_ms = session.duration_ms;
            let duration_frames = (duration_ms * sample_rate as u64) / 1000;
            let mut triggered_crossfade = false;

            loop {
                if session.is_cancelled() {
                    break;
                }

                let (current_f, is_paused, lead_is_empty) = {
                    let r = renderer.lock().unwrap();
                    (r.current_frame(), r.is_paused(), r.lead_is_empty())
                };

                engine
                    .shared_state
                    .current_frame
                    .store(current_f, Ordering::Relaxed);
                engine
                    .shared_state
                    .is_paused
                    .store(is_paused as u32, Ordering::Relaxed);

                if is_paused {
                    thread::sleep(Duration::from_millis(100));
                    continue;
                }

                let xfade_ms = engine.crossfade_duration_ms() as u64;
                if xfade_ms > 0 && duration_ms > xfade_ms {
                    let cross_start_frame = ((duration_ms - xfade_ms) * sample_rate as u64) / 1000;
                    if current_f >= cross_start_frame && !triggered_crossfade {
                        triggered_crossfade = true;
                        if engine.trigger_crossfade(
                            &session,
                            &renderer,
                            sample_rate,
                            channels,
                            cross_start_frame,
                            xfade_ms,
                        ) {
                            break;
                        }
                    }
                }

                let reached_declared_end = duration_ms > 0 && current_f >= duration_frames;
                let drained_after_decode = session.is_decoder_done() && lead_is_empty;
                if reached_declared_end || drained_after_decode {
                    engine.advance_at_end(&session);
                    break;
                }

                thread::sleep(Duration::from_millis(50));
            }
        });
    }

    fn trigger_crossfade(
        &self,
        session: &Arc<TrackSession>,
        renderer: &Arc<Mutex<Renderer>>,
        sample_rate: u32,
        channels: u16,
        cross_start_frame: u64,
        xfade_ms: u64,
    ) -> bool {
        orchestration::trigger_crossfade(
            self,
            session,
            renderer,
            sample_rate,
            channels,
            cross_start_frame,
            xfade_ms,
        )
    }

    fn advance_at_end(&self, session: &Arc<TrackSession>) {
        let _transition = self.transition.lock().unwrap();
        if session.is_cancelled() || !self.is_current_session(session) {
            return;
        }
        let mode = self.play_mode();
        let (previous, next) = {
            let mut queue = self.queue.lock().unwrap();
            (queue.current_index(), queue.next(mode))
        };
        match next {
            Some(item) => {
                if !self.start_playback_locked(item) {
                    self.queue.lock().unwrap().restore_current_index(previous);
                    self.stop_locked();
                }
            }
            None => {
                self.stop_locked();
            }
        }
    }
}

impl Drop for PlaybackEngine {
    fn drop(&mut self) {
        if let Some(session) = self
            .current_session
            .get_mut()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .take()
        {
            session.cancel();
        }
        let queue = self
            .queue
            .get_mut()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        for item in queue.drain() {
            if let QueueItem::Fd(fd) = item {
                close_fd(fd);
            }
        }
    }
}

fn open_source_for_item(
    item: &QueueItem,
) -> Result<(AudioSource, TrackMetadata), ffmpeg_next::Error> {
    match item {
        QueueItem::Path(p) => AudioSource::open_path(p),
        QueueItem::Fd(fd) => AudioSource::open_fd(*fd),
    }
}

fn playback_buffer_capacity(sample_rate: u32, channels: u16) -> usize {
    (sample_rate as usize)
        .saturating_mul(channels.max(1) as usize)
        .saturating_mul(10)
        .max(1024)
}
