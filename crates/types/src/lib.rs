use std::sync::atomic::{AtomicU32, AtomicU64};

#[derive(Debug, Clone)]
pub enum QueueItem {
    Path(String),
    Fd(i32),
}

impl QueueItem {
    pub fn is_path(&self) -> bool { matches!(self, QueueItem::Path(_)) }
    pub fn is_fd(&self) -> bool { matches!(self, QueueItem::Fd(_)) }
    pub fn as_path(&self) -> Option<&str> {
        if let QueueItem::Path(p) = self { Some(p) } else { None }
    }
    pub fn as_fd(&self) -> Option<i32> {
        if let QueueItem::Fd(fd) = self { Some(*fd) } else { None }
    }
}

#[derive(Debug, Clone, Default)]
pub struct TrackMetadata {
    pub title: Option<String>,
    pub artist: Option<String>,
    pub album: Option<String>,
    pub album_artist: Option<String>,
    pub genre: Option<String>,
    pub year: Option<i32>,
    pub track_number: Option<i32>,
    pub disc_number: Option<i32>,
    pub duration_ms: u64,
    pub sample_rate: u32,
    pub channels: u16,
    pub bit_rate: u32,
    pub replay_gain_db: Option<f32>,
    pub cover_art: Option<Vec<u8>>,
    pub lyrics: Option<String>,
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

impl PlayMode {
    pub fn from_i32(v: i32) -> Self {
        match v {
            1 => PlayMode::ListLoop,
            2 => PlayMode::SingleLoop,
            3 => PlayMode::Shuffle,
            _ => PlayMode::None,
        }
    }
}

#[derive(Debug, Clone)]
pub struct PlaybackSettings {
    pub crossfade_duration_ms: u32,
    pub analysis_enabled: bool,
    pub replay_gain_enabled: bool,
    pub play_mode: PlayMode,
}

impl Default for PlaybackSettings {
    fn default() -> Self {
        Self {
            crossfade_duration_ms: 5000,
            analysis_enabled: false,
            replay_gain_enabled: false,
            play_mode: PlayMode::None,
        }
    }
}

/// Zero-copy playback counters exposed to the JVM via a direct ByteBuffer.
#[repr(C)]
pub struct SharedEngineState {
    pub current_frame: AtomicU64,
    pub sample_rate: AtomicU32,
    pub is_paused: AtomicU32,
    pub duration_ms: AtomicU64,
    pub rms_level: AtomicU32,
    pub peak_level: AtomicU32,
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

impl Default for SharedEngineState {
    fn default() -> Self { Self::new() }
}
