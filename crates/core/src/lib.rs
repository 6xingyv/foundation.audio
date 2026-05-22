use ringbuf::traits::Split;
use ringbuf::{HeapRb, HeapProd, HeapCons};

#[derive(Debug, Clone)]
pub enum QueueItem {
    Path(String),
    Fd(i32),
}

impl QueueItem {
    pub fn is_path(&self) -> bool {
        matches!(self, QueueItem::Path(_))
    }

    pub fn is_fd(&self) -> bool {
        matches!(self, QueueItem::Fd(_))
    }

    pub fn as_path(&self) -> Option<&str> {
        if let QueueItem::Path(path) = self {
            Some(path)
        } else {
            None
        }
    }

    pub fn as_fd(&self) -> Option<i32> {
        if let QueueItem::Fd(fd) = self {
            Some(*fd)
        } else {
            None
        }
    }
}

#[derive(Debug, Clone, Default)]
pub struct TrackMetadata {
    pub title: Option<String>,
    pub artist: Option<String>,
    pub album: Option<String>,
    pub genre: Option<String>,
    pub year: Option<i32>,
    pub duration_ms: u64,
    pub sample_rate: u32,
    pub channels: u16,
    pub replay_gain_db: Option<f32>,
    pub cover_art: Option<Vec<u8>>,
    pub lyrics: Option<String>,
}

pub struct AudioTrack {
    pub metadata: TrackMetadata,
    pub pcm_producer: HeapProd<f32>,
    pub pcm_consumer: HeapCons<f32>,
}

impl AudioTrack {
    pub fn new(capacity: usize, metadata: TrackMetadata) -> Self {
        let rb = HeapRb::<f32>::new(capacity);
        let (prod, cons) = rb.split();
        Self {
            metadata,
            pcm_producer: prod,
            pcm_consumer: cons,
        }
    }
}


use std::sync::atomic::{AtomicU64, AtomicU32};

#[repr(C)]
pub struct SharedEngineState {
    pub current_frame: AtomicU64,
    pub sample_rate: AtomicU32,
    pub is_paused: AtomicU32, // 1 for true, 0 for false
    pub duration_ms: AtomicU64,
    pub rms_level: AtomicU32, // f32 from bits
    pub peak_level: AtomicU32, // f32 from bits
}

impl SharedEngineState {
    pub const fn new() -> Self {
        Self {
            current_frame: AtomicU64::new(0),
            sample_rate: AtomicU32::new(44100),
            is_paused: AtomicU32::new(1),
            duration_ms: AtomicU64::new(0),
            rms_level: AtomicU32::new(0),
            peak_level: AtomicU32::new(0),
        }
    }
}
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PlayerState {
    Stopped,
    Playing,
    Paused,
    Buffering,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[repr(i32)]
pub enum PlayMode {
    None = 0,
    ListLoop = 1,
    SingleLoop = 2,
    Shuffle = 3,
}

pub struct PlaybackSettings {
    pub crossfade_duration_ms: u32,
    pub analysis_enabled: bool,
    pub replay_gain_enabled: bool,
    pub play_mode: PlayMode,
}

impl Default for PlaybackSettings {
    fn default() -> Self {
        Self {
            crossfade_duration_ms: 5000, // 5s default
            analysis_enabled: false,
            replay_gain_enabled: false,
            play_mode: PlayMode::None,
        }
    }
}

pub struct Queue {
    pub items: Vec<QueueItem>, // File paths or fds
    pub current_index: Option<usize>,
    pub shuffle_order: Vec<usize>,
}

impl Queue {
    pub fn new() -> Self {
        Self {
            items: Vec::new(),
            current_index: None,
            shuffle_order: Vec::new(),
        }
    }

    pub fn add(&mut self, item: QueueItem) {
        self.items.push(item);
    }

    pub fn add_path(&mut self, path: String) {
        self.items.push(QueueItem::Path(path));
    }

    pub fn add_fd(&mut self, fd: i32) {
        self.items.push(QueueItem::Fd(fd));
    }
    
    pub fn clear(&mut self) {
        self.items.clear();
        self.current_index = None;
        self.shuffle_order.clear();
    }

    pub fn set_current_index(&mut self, index: usize) {
        if index < self.items.len() {
            self.current_index = Some(index);
        }
    }

    pub fn next(&mut self, mode: PlayMode) -> Option<QueueItem> {
        if self.items.is_empty() {
            return None;
        }

        if let Some(idx) = self.current_index {
            match mode {
                PlayMode::SingleLoop => {
                    // Stay on the same index
                    return Some(self.items[idx].clone());
                }
                PlayMode::Shuffle => {
                    if self.shuffle_order.is_empty() || self.shuffle_order.len() != self.items.len() {
                        self.regenerate_shuffle_order(idx);
                    }
                    // Find current in shuffle order
                    if let Some(pos) = self.shuffle_order.iter().position(|&i| i == idx) {
                        let next_pos = pos + 1;
                        if next_pos < self.shuffle_order.len() {
                            self.current_index = Some(self.shuffle_order[next_pos]);
                            return Some(self.items[self.shuffle_order[next_pos]].clone());
                        } else {
                            // Reached end of shuffle list, loop back or stop
                            // Let's loop back for shuffle
                            self.regenerate_shuffle_order(usize::MAX); // Start fresh
                            self.current_index = Some(self.shuffle_order[0]);
                            return Some(self.items[self.shuffle_order[0]].clone());
                        }
                    }
                }
                PlayMode::ListLoop => {
                    let next_idx = (idx + 1) % self.items.len();
                    self.current_index = Some(next_idx);
                    return Some(self.items[next_idx].clone());
                }
                PlayMode::None => {
                    let next_idx = idx + 1;
                    if next_idx < self.items.len() {
                        self.current_index = Some(next_idx);
                        return Some(self.items[next_idx].clone());
                    } else {
                        return None; // End of list
                    }
                }
            }
        }

        // Initial play
        let idx = if mode == PlayMode::Shuffle {
            self.regenerate_shuffle_order(usize::MAX);
            self.shuffle_order[0]
        } else {
            0
        };
        self.current_index = Some(idx);
        Some(self.items[idx].clone())
    }

    pub fn previous(&mut self, mode: PlayMode) -> Option<QueueItem> {
        if self.items.is_empty() {
            return None;
        }

        if let Some(idx) = self.current_index {
            match mode {
                PlayMode::SingleLoop => {
                    return Some(self.items[idx].clone());
                }
                PlayMode::Shuffle => {
                    if self.shuffle_order.is_empty() || self.shuffle_order.len() != self.items.len() {
                        self.regenerate_shuffle_order(idx);
                    }
                    if let Some(pos) = self.shuffle_order.iter().position(|&i| i == idx) {
                        if pos > 0 {
                            let prev_pos = pos - 1;
                            self.current_index = Some(self.shuffle_order[prev_pos]);
                            return Some(self.items[self.shuffle_order[prev_pos]].clone());
                        } else {
                            let prev_pos = self.shuffle_order.len() - 1;
                            self.current_index = Some(self.shuffle_order[prev_pos]);
                            return Some(self.items[self.shuffle_order[prev_pos]].clone());
                        }
                    }
                }
                PlayMode::ListLoop => {
                    let prev_idx = if idx == 0 { self.items.len() - 1 } else { idx - 1 };
                    self.current_index = Some(prev_idx);
                    return Some(self.items[prev_idx].clone());
                }
                PlayMode::None => {
                    let prev_idx = if idx > 0 { idx - 1 } else { 0 };
                    self.current_index = Some(prev_idx);
                    return Some(self.items[prev_idx].clone());
                }
            }
        }

        let idx = 0;
        self.current_index = Some(idx);
        Some(self.items[idx].clone())
    }

    /// Peek at the next track without advancing the current index.
    pub fn peek_next(&self, mode: PlayMode) -> Option<QueueItem> {
        if self.items.is_empty() {
            return None;
        }

        if let Some(idx) = self.current_index {
            match mode {
                PlayMode::SingleLoop => {
                    return Some(self.items[idx].clone());
                }
                PlayMode::Shuffle => {
                    if self.shuffle_order.is_empty() || self.shuffle_order.len() != self.items.len() {
                        // Need to regenerate, but we can't mutate self in a non-mut method.
                        // Fall back to returning None or handle differently.
                        // For simplicity, we'll return None here and let next() handle regeneration.
                        return None;
                    }
                    if let Some(pos) = self.shuffle_order.iter().position(|&i| i == idx) {
                        let next_pos = pos + 1;
                        if next_pos < self.shuffle_order.len() {
                            return Some(self.items[self.shuffle_order[next_pos]].clone());
                        } else {
                            // Loop back to start of shuffle order
                            return Some(self.items[self.shuffle_order[0]].clone());
                        }
                    }
                }
                PlayMode::ListLoop => {
                    let next_idx = (idx + 1) % self.items.len();
                    return Some(self.items[next_idx].clone());
                }
                PlayMode::None => {
                    let next_idx = idx + 1;
                    if next_idx < self.items.len() {
                        return Some(self.items[next_idx].clone());
                    } else {
                        return None;
                    }
                }
            }
        }

        // If no current index, peek at first item
        if !self.items.is_empty() {
            return Some(self.items[0].clone());
        }
        None
    }

    fn regenerate_shuffle_order(&mut self, current_idx: usize) {
        use rand::seq::SliceRandom;
        let mut rng = rand::rng();
        
        self.shuffle_order.clear();
        for i in 0..self.items.len() {
            if i != current_idx {
                self.shuffle_order.push(i);
            }
        }
        self.shuffle_order.shuffle(&mut rng);
        
        if current_idx != usize::MAX && current_idx < self.items.len() {
            self.shuffle_order.insert(0, current_idx);
        }
    }
}

pub struct TimelineScheduler {
    pub current_state: PlayerState,
    pub current_frame: u64,
    pub settings: PlaybackSettings,
}

impl TimelineScheduler {
    pub fn new() -> Self {
        Self {
            current_state: PlayerState::Stopped,
            current_frame: 0,
            settings: PlaybackSettings::default(),
        }
    }
}

impl Default for TimelineScheduler {
    fn default() -> Self {
        Self::new()
    }
}
