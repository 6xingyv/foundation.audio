//! Wire contract for `com.mocharealm.foundation.audio.render`.
//!
//! Control and asset transfer use reliable messages. Compressed media uses a
//! reliable stream. Playback feedback uses datagrams (latest-state, droppable).
//! Clock/barrier timing uses fabric SessionClock GroupInstant values; this
//! crate only carries those integers and never reimplements hub clock probing.

use serde::{Deserialize, Serialize};

/// Content-addressed blob id (SHA-256).
pub type ContentHash = [u8; 32];

#[derive(Clone, Copy, Debug, Deserialize, Eq, PartialEq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum AudioFabricRole {
    Source,
    Renderer,
    Controller,
}

/// How compressed media bytes are delivered to renderers.
///
/// Logical topology is always one source port → many renderer ports. The
/// delivery policy only chooses the physical fanout strategy so Ability line
/// semantics stay stable when the hub enables relay or multicast.
#[derive(Clone, Copy, Debug, Default, Deserialize, Eq, PartialEq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum MediaDeliveryPolicy {
    /// One reliable stream per renderer (default). Highest uplink cost on the
    /// source: roughly `N * media_bytes` plus control/assets.
    #[default]
    PerPeerUnicast,
    /// Source sends once to a relay root; hub/peers re-forward opaque bytes.
    /// Source uplink ≈ `1 * media_bytes` when the tree is balanced.
    RelayTree,
    /// Single group delivery when the link supports multicast. Medium load ≈
    /// one copy; still requires group key / epoch / replay protection from fabric.
    Multicast,
}

/// Presentation + technical track metadata carried on the control plane.
///
/// Large blobs (cover art, long lyrics) are content-addressed: the announce
/// carries hashes, and peers request missing assets once. Do not embed multi-MB
/// cover art in every control message or re-send it on seek.
#[derive(Clone, Debug, Default, Deserialize, PartialEq, Serialize)]
pub struct TrackMetaWire {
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
    /// Inline lyrics when small; otherwise set [`TrackAnnounce::lyrics_hash`].
    pub lyrics: Option<String>,
}

#[derive(Clone, Debug, Deserialize, PartialEq, Serialize)]
pub struct MediaDescriptor {
    /// Preferred: original compressed container (mp3/aac/flac/opus…), never PCM.
    pub container_hint: Option<String>,
    pub codec_hint: Option<String>,
    pub byte_length: Option<u64>,
    pub content_hash: Option<ContentHash>,
    pub delivery: MediaDeliveryPolicy,
}

#[derive(Clone, Debug, Deserialize, PartialEq, Serialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum AudioControlMessage {
    /// Source → renderers: new logical track. Assets referenced by hash.
    TrackAnnounce {
        generation: u64,
        meta: TrackMetaWire,
        cover_hash: Option<ContentHash>,
        /// When lyrics are large or shared across tracks.
        lyrics_hash: Option<ContentHash>,
        media: MediaDescriptor,
    },
    /// Renderer → source/coordinator: missing content-addressed blob.
    AssetRequest {
        hash: ContentHash,
    },
    /// Source → renderer: full asset when small enough for one message.
    AssetOffer {
        hash: ContentHash,
        mime: String,
        bytes: Vec<u8>,
    },
    /// Source → renderer: chunked asset transfer for large covers/lyrics.
    AssetChunk {
        hash: ContentHash,
        mime: String,
        index: u32,
        total: u32,
        data: Vec<u8>,
    },
    /// Barrier-style prepare using fabric GroupInstant nanoseconds.
    /// Renderers map via SessionClock::group_to_local when available.
    ///
    /// `start_at_local_ns` is an optional platform bridge field: when the Hub
    /// path has no SessionClock, the source may pre-map GroupInstant → remote
    /// local monotonic time after application-level clock probes.
    PrepareSynced {
        generation: u64,
        activate_at_group_ns: i128,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        start_at_local_ns: Option<u64>,
    },
    /// Renderer acknowledges it has enough media buffer and clock quality.
    Ready {
        generation: u64,
        participant_id: String,
        uncertainty_ns: u64,
        buffered_ms: u32,
    },
    Reject {
        generation: u64,
        participant_id: String,
        reason: String,
    },
    Commit {
        generation: u64,
        activate_at_group_ns: i128,
    },
    Abort {
        generation: u64,
        reason: String,
    },
    Play {
        generation: u64,
    },
    Pause {
        generation: u64,
    },
    Stop {
        generation: u64,
    },
    Seek {
        generation: u64,
        position_ms: u64,
    },
    /// Lightweight local control used by platform adapters without a full session.
    Ping,
    Status,
}

/// Droppable latest-state feedback on the `feedback` datagram port.
#[derive(Clone, Debug, Deserialize, PartialEq, Serialize)]
pub struct AudioFeedbackDatagram {
    pub generation: u64,
    pub state: AudioPlaybackState,
    pub position_ms: u64,
    pub duration_ms: u64,
    pub buffered_ms: u32,
    pub sample_rate: u32,
    pub underruns: u32,
}

#[derive(Clone, Copy, Debug, Deserialize, Eq, PartialEq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum AudioPlaybackState {
    Stopped,
    Playing,
    Paused,
    Buffering,
}

/// Maximum inline asset size on reliable messages before chunking.
pub const MAX_INLINE_ASSET_BYTES: usize = 48 * 1024;
/// Asset chunk payload size for control-plane transfer.
pub const ASSET_CHUNK_BYTES: usize = 24 * 1024;
/// Lyrics larger than this should be content-addressed rather than inlined.
pub const MAX_INLINE_LYRICS_CHARS: usize = 8 * 1024;

impl TrackMetaWire {
    pub fn from_parts(
        title: Option<String>,
        artist: Option<String>,
        album: Option<String>,
        album_artist: Option<String>,
        genre: Option<String>,
        year: Option<i32>,
        track_number: Option<i32>,
        disc_number: Option<i32>,
        duration_ms: u64,
        sample_rate: u32,
        channels: u16,
        bit_rate: u32,
        replay_gain_db: Option<f32>,
        lyrics: Option<String>,
    ) -> Self {
        Self {
            title,
            artist,
            album,
            album_artist,
            genre,
            year,
            track_number,
            disc_number,
            duration_ms,
            sample_rate,
            channels,
            bit_rate,
            replay_gain_db,
            lyrics,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn control_message_round_trip_preserves_metadata() {
        let msg = AudioControlMessage::TrackAnnounce {
            generation: 3,
            meta: TrackMetaWire {
                title: Some("Song".into()),
                artist: Some("Artist".into()),
                album: Some("Album".into()),
                lyrics: Some("la la".into()),
                duration_ms: 180_000,
                sample_rate: 48_000,
                channels: 2,
                ..Default::default()
            },
            cover_hash: Some([9u8; 32]),
            lyrics_hash: None,
            media: MediaDescriptor {
                container_hint: Some("mp3".into()),
                codec_hint: Some("mp3".into()),
                byte_length: Some(1_024_000),
                content_hash: Some([1u8; 32]),
                delivery: MediaDeliveryPolicy::RelayTree,
            },
        };
        let bytes = serde_json::to_vec(&msg).unwrap();
        let back: AudioControlMessage = serde_json::from_slice(&bytes).unwrap();
        assert_eq!(back, msg);
    }
}
