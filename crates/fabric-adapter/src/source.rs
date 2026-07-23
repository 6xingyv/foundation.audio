//! Source-side protocol engine helpers.
//!
//! Depends only on abstract transports + group clock mapping. Does not depend
//! on foundation.audio decode/playback (source may stream file bytes without
//! decoding). Multi-device sync uses GroupInstant + barrier-style Ready/Commit
//! that the fabric SessionClock/Barrier stack already provides semantics for.

use crate::assets::{
    AssetBlob, AnnouncedAssets, asset_transfer_messages, hash_bytes, prepare_announce_assets,
};
use crate::delivery::{DeliveryPlan, DeliveryPlanInput, plan_delivery};
use crate::protocol::{
    AudioControlMessage, MediaDeliveryPolicy, MediaDescriptor, TrackMetaWire,
};
use crate::time::{GroupClock, GroupInstantNs, LocalInstantNs};
use crate::transport::{write_media_object, ControlTransport, MediaStreamTransport};
use std::io::{self, Read};
use std::time::Duration;

#[derive(Clone, Debug)]
pub struct TrackOffer {
    pub generation: u64,
    pub meta: TrackMetaWire,
    pub cover: Option<Vec<u8>>,
    pub cover_mime: String,
    pub lyrics: Option<String>,
    pub media_byte_length: Option<u64>,
    pub media_content_hash: Option<[u8; 32]>,
    pub container_hint: Option<String>,
    pub codec_hint: Option<String>,
}

#[derive(Clone, Debug)]
pub struct SourceSessionConfig {
    pub renderer_ids: Vec<String>,
    pub delivery_preferred: MediaDeliveryPolicy,
    pub allow_relay: bool,
    pub allow_multicast: bool,
    /// How far in the future to schedule synchronized start (group time).
    pub start_delay: Duration,
    /// Minimum buffered media reported by each renderer before commit.
    pub min_buffer_ms: u32,
    pub max_uncertainty_ns: u64,
}

impl Default for SourceSessionConfig {
    fn default() -> Self {
        Self {
            renderer_ids: Vec::new(),
            delivery_preferred: MediaDeliveryPolicy::PerPeerUnicast,
            allow_relay: false,
            allow_multicast: false,
            start_delay: Duration::from_millis(400),
            min_buffer_ms: 80,
            max_uncertainty_ns: 5_000_000,
        }
    }
}

#[derive(Debug)]
pub enum SourceError<E> {
    Transport(E),
    Io(io::Error),
    Clock,
    NotReady(&'static str),
}

/// Orchestrates announce → asset repair → media fanout plan → barrier start.
pub struct AudioSourceEngine<C, T, M> {
    clock: C,
    control: T,
    media: M,
    config: SourceSessionConfig,
}

impl<C, T, M> AudioSourceEngine<C, T, M>
where
    C: GroupClock,
    T: ControlTransport,
    M: MediaStreamTransport,
{
    pub fn new(clock: C, control: T, media: M, config: SourceSessionConfig) -> Self {
        Self {
            clock,
            control,
            media,
            config,
        }
    }

    pub fn plan_for_offer(&self, offer: &TrackOffer, announced: &AnnouncedAssets) -> DeliveryPlan {
        let cover_bytes = announced.cover.as_ref().map(|b| b.bytes.len() as u64);
        let lyrics_bytes = announced
            .lyrics_asset
            .as_ref()
            .map(|b| b.bytes.len() as u64);
        plan_delivery(&DeliveryPlanInput {
            renderer_count: self.config.renderer_ids.len(),
            media_bytes: offer.media_byte_length,
            cover_bytes,
            lyrics_bytes,
            // Unknown until peers respond; optimistic zero cache hits.
            cover_cache_hits: 0,
            lyrics_cache_hits: 0,
            allow_relay: self.config.allow_relay,
            allow_multicast: self.config.allow_multicast,
            preferred: self.config.delivery_preferred,
        })
    }

    /// Announce track metadata and content hashes to all renderers.
    pub fn announce_track(
        &self,
        offer: &TrackOffer,
    ) -> Result<(AnnouncedAssets, DeliveryPlan), SourceError<T::Error>> {
        let announced = prepare_announce_assets(
            offer.meta.clone(),
            offer.cover.clone(),
            &offer.cover_mime,
            offer.lyrics.clone(),
        );
        let plan = self.plan_for_offer(offer, &announced);
        let media = MediaDescriptor {
            container_hint: offer.container_hint.clone(),
            codec_hint: offer.codec_hint.clone(),
            byte_length: offer.media_byte_length,
            content_hash: offer.media_content_hash,
            delivery: plan.policy,
        };
        let message = AudioControlMessage::TrackAnnounce {
            generation: offer.generation,
            meta: announced.meta.clone(),
            cover_hash: announced.cover_hash,
            lyrics_hash: announced.lyrics_hash,
            media,
        };
        for renderer in &self.config.renderer_ids {
            self.control
                .send_control(Some(renderer), &message)
                .map_err(SourceError::Transport)?;
        }
        Ok((announced, plan))
    }

    /// Serve content-addressed assets only to peers that request them.
    pub fn fulfill_asset_request(
        &self,
        participant_id: &str,
        hash: [u8; 32],
        blob: &AssetBlob,
    ) -> Result<(), SourceError<T::Error>> {
        if hash_bytes(&blob.bytes) != hash {
            return Err(SourceError::NotReady("asset hash mismatch"));
        }
        for message in asset_transfer_messages(hash, blob) {
            self.control
                .send_control(Some(participant_id), &message)
                .map_err(SourceError::Transport)?;
        }
        Ok(())
    }

    /// Push compressed media according to the delivery plan.
    ///
    /// For `PerPeerUnicast`, `route_keys` should be the renderer ids.
    /// For relay/multicast, pass a single logical route key (e.g. `"media"`).
    pub fn push_media<R: Read>(
        &self,
        plan: &DeliveryPlan,
        generation: u64,
        byte_length: u64,
        mut body: R,
        route_keys: &[String],
    ) -> Result<u64, SourceError<M::Error>> {
        let keys: Vec<&str> = if plan.media_stream_count <= 1 {
            route_keys
                .first()
                .map(|k| vec![k.as_str()])
                .unwrap_or_else(|| vec!["media"])
        } else {
            route_keys.iter().map(String::as_str).collect()
        };

        // Relay/multicast: one pass. Unicast N>1: buffer once then fan out so
        // the source never re-encodes and never sends PCM.
        if keys.len() == 1 {
            let mut writer = self
                .media
                .open_media_writer(keys[0])
                .map_err(SourceError::Transport)?;
            return write_media_object(&mut writer, generation, byte_length, &mut body)
                .map_err(SourceError::Io);
        }

        let mut bytes = Vec::new();
        body.read_to_end(&mut bytes).map_err(SourceError::Io)?;
        let mut written = 0u64;
        for key in keys {
            let mut writer = self
                .media
                .open_media_writer(key)
                .map_err(SourceError::Transport)?;
            let mut cursor = io::Cursor::new(&bytes);
            written = write_media_object(
                &mut writer,
                generation,
                byte_length.max(bytes.len() as u64),
                &mut cursor,
            )
            .map_err(SourceError::Io)?;
        }
        Ok(written)
    }

    /// Choose a shared GroupInstant activation time and run barrier messaging.
    pub fn synchronize_start(
        &self,
        generation: u64,
    ) -> Result<GroupInstantNs, SourceError<T::Error>> {
        let now_local = self.clock.local_now();
        let activate_local = LocalInstantNs(
            now_local
                .0
                .saturating_add(self.config.start_delay.as_nanos() as u64),
        );
        let activate_group = self
            .clock
            .local_to_group(activate_local)
            .map_err(|_| SourceError::Clock)?;

        let prepare = AudioControlMessage::PrepareSynced {
            generation,
            activate_at_group_ns: activate_group.0,
            start_at_local_ns: None,
        };
        for renderer in &self.config.renderer_ids {
            self.control
                .send_control(Some(renderer), &prepare)
                .map_err(SourceError::Transport)?;
        }

        let mut ready = 0usize;
        // Drain ready replies for this generation. Real integrations multiplex
        // control on a task; this synchronous form is for structured tests /
        // simple adapters.
        while ready < self.config.renderer_ids.len() {
            let (_from, message) = self
                .control
                .recv_control()
                .map_err(SourceError::Transport)?;
            match message {
                AudioControlMessage::Ready {
                    generation: g,
                    uncertainty_ns,
                    buffered_ms,
                    ..
                } if g == generation => {
                    if uncertainty_ns > self.config.max_uncertainty_ns {
                        let abort = AudioControlMessage::Abort {
                            generation,
                            reason: "clock uncertainty".into(),
                        };
                        self.broadcast_control(&abort)?;
                        return Err(SourceError::NotReady("clock uncertainty"));
                    }
                    if buffered_ms < self.config.min_buffer_ms {
                        let abort = AudioControlMessage::Abort {
                            generation,
                            reason: "insufficient buffer".into(),
                        };
                        self.broadcast_control(&abort)?;
                        return Err(SourceError::NotReady("insufficient buffer"));
                    }
                    ready += 1;
                }
                AudioControlMessage::Reject {
                    generation: g,
                    reason,
                    ..
                } if g == generation => {
                    let abort = AudioControlMessage::Abort {
                        generation,
                        reason,
                    };
                    self.broadcast_control(&abort)?;
                    return Err(SourceError::NotReady("renderer rejected"));
                }
                _ => {}
            }
        }

        let commit = AudioControlMessage::Commit {
            generation,
            activate_at_group_ns: activate_group.0,
        };
        self.broadcast_control(&commit)?;
        Ok(activate_group)
    }

    fn broadcast_control(
        &self,
        message: &AudioControlMessage,
    ) -> Result<(), SourceError<T::Error>> {
        for renderer in &self.config.renderer_ids {
            self.control
                .send_control(Some(renderer), message)
                .map_err(SourceError::Transport)?;
        }
        Ok(())
    }
}

/// Hash media bytes when the source has the full object available.
pub fn hash_media_bytes(bytes: &[u8]) -> [u8; 32] {
    hash_bytes(bytes)
}
