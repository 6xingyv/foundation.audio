//! FFmpeg-based audio source. Exposes a single `AudioSource` type that
//! can be opened from a filesystem path, an already-open fd (Android
//! ParcelFileDescriptor), or a progressive [`MediaByteSource`] stream
//! (fabric remote media). Owns a unified metadata extraction pipeline and
//! pushes decoded f32 interleaved samples into a ringbuf.

use ffmpeg_next::decoder::Audio;
use ffmpeg_next::format::context::Input;
use ffmpeg_next::software::resampling::Context as ResamplerContext;
use ringbuf::HeapProd;
use ringbuf::traits::Producer;
use std::path::Path;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use types::TrackMetadata;
use util::fd_io::FdFormatHandle;
use util::stream_io::{MediaByteSource, StreamFormatHandle};
use util::{log_e, log_i, log_w};

const TAG: &str = "mf-source";

mod metadata;
pub use metadata::{probe_fd, probe_from_input, probe_path};
pub use util::stream_io::MediaByteSource as ByteSource;

pub struct AudioSource {
    format_ctx: Option<Input>,
    decoder_ctx: Audio,
    resampler: Option<ResamplerContext>,
    target_sample_rate: u32,
    target_channels: u16,
    _fd_handle: Option<FdFormatHandle>,
    _stream_handle: Option<StreamFormatHandle>,
}

// SAFETY: all FFmpeg contexts are exclusively owned by AudioSource and are
// moved to one decoder thread; they are never accessed concurrently.
unsafe impl Send for AudioSource {}

impl AudioSource {
    pub fn open_path<P: AsRef<Path>>(path: P) -> Result<(Self, TrackMetadata), ffmpeg_next::Error> {
        #[cfg(unix)]
        {
            use std::os::fd::AsRawFd;

            // Minimal Android FFmpeg builds often omit the `file` protocol.
            // Open the filesystem path with the OS and feed its descriptor to
            // our custom AVIOContext instead, which also gives path and
            // content-URI playback identical seek/replay semantics.
            let file = std::fs::File::open(path).map_err(|_| ffmpeg_next::Error::InvalidData)?;
            return Self::open_fd(file.as_raw_fd());
        }

        #[cfg(not(unix))]
        {
            ffmpeg_next::init()?;
            let format_ctx = ffmpeg_next::format::input(&path)?;
            let (decoder_ctx, metadata) = build_decoder_and_meta(&format_ctx)?;

            Ok((
                Self {
                    format_ctx: Some(format_ctx),
                    decoder_ctx,
                    resampler: None,
                    target_sample_rate: metadata.sample_rate,
                    target_channels: metadata.channels,
                    _fd_handle: None,
                    _stream_handle: None,
                },
                metadata,
            ))
        }
    }

    pub fn open_fd(fd: i32) -> Result<(Self, TrackMetadata), ffmpeg_next::Error> {
        let mut handle = FdFormatHandle::open(fd)?;
        let format_ctx = handle.take_input()?;
        let (decoder_ctx, metadata) = build_decoder_and_meta(&format_ctx)?;

        Ok((
            Self {
                format_ctx: Some(format_ctx),
                decoder_ctx,
                resampler: None,
                target_sample_rate: metadata.sample_rate,
                target_channels: metadata.channels,
                _fd_handle: Some(handle),
                _stream_handle: None,
            },
            metadata,
        ))
    }

    /// Open a progressive or in-memory media byte stream for demux/decode.
    ///
    /// This is the fabric remote path: the ability layer feeds compressed
    /// container bytes from a reliable stream; foundation.audio never sees an
    /// fd and never materializes the full object unless the source is seekable.
    pub fn open_stream(
        source: Box<dyn MediaByteSource>,
    ) -> Result<(Self, TrackMetadata), ffmpeg_next::Error> {
        let mut handle = StreamFormatHandle::open(source)?;
        let format_ctx = handle.take_input()?;
        let (decoder_ctx, metadata) = build_decoder_and_meta(&format_ctx)?;

        Ok((
            Self {
                format_ctx: Some(format_ctx),
                decoder_ctx,
                resampler: None,
                target_sample_rate: metadata.sample_rate,
                target_channels: metadata.channels,
                _fd_handle: None,
                _stream_handle: Some(handle),
            },
            metadata,
        ))
    }

    /// Set the resampler's output targets. Must be called before `decode_and_push`.
    pub fn set_targets(&mut self, sample_rate: u32, channels: u16) {
        self.target_sample_rate = sample_rate;
        self.target_channels = channels;
        self.resampler = None;
    }

    pub fn seek_to_ms(&mut self, position_ms: u64) -> Result<(), ffmpeg_next::Error> {
        let format_ctx = self.format_ctx.as_mut().unwrap();
        let ts_us = position_ms as i64 * 1000;
        unsafe {
            let ret = ffmpeg_next::ffi::avformat_seek_file(
                format_ctx.as_mut_ptr(),
                -1,
                i64::MIN,
                ts_us,
                i64::MAX,
                0,
            );
            if ret < 0 {
                return Err(ffmpeg_next::Error::from(ret));
            }
        }
        self.decoder_ctx.flush();
        Ok(())
    }

    /// Drain the source into `producer`. Returns when EOF, or when
    /// `cancel` is flipped to true.
    pub fn decode_and_push(
        &mut self,
        producer: &mut HeapProd<f32>,
        cancel: Arc<AtomicBool>,
    ) -> Result<(), ffmpeg_next::Error> {
        let push_cancel = cancel.clone();
        self.decode_interleaved(cancel, |data| {
            let mut remaining = data;
            while !remaining.is_empty() {
                if push_cancel.load(Ordering::Relaxed) {
                    return false;
                }
                let pushed = producer.push_slice(remaining);
                remaining = &remaining[pushed..];
                if !remaining.is_empty() {
                    std::thread::sleep(std::time::Duration::from_millis(5));
                }
            }
            true
        })
    }

    /// Decode the complete source into packed, interleaved f32 chunks.
    ///
    /// The callback runs synchronously on the decoder thread and must consume
    /// the slice before returning. Returning `false` stops decoding cleanly.
    /// Playback uses this through [decode_and_push], while offline analysis can
    /// feed the exact same resampled PCM directly into a loudness meter without
    /// an intermediate ring buffer or copy.
    pub fn decode_interleaved<F>(
        &mut self,
        cancel: Arc<AtomicBool>,
        mut consume: F,
    ) -> Result<(), ffmpeg_next::Error>
    where
        F: FnMut(&[f32]) -> bool,
    {
        log_i!(
            TAG,
            "decode_interleaved start: target_sr={}, target_ch={}",
            self.target_sample_rate,
            self.target_channels
        );

        let format_ctx = self.format_ctx.as_mut().unwrap();
        let stream_index = format_ctx
            .streams()
            .best(ffmpeg_next::media::Type::Audio)
            .ok_or(ffmpeg_next::Error::StreamNotFound)?
            .index();

        let mut packets = format_ctx.packets();

        while let Some((stream, packet)) = packets.next() {
            if cancel.load(Ordering::Relaxed) {
                break;
            }
            if stream.index() != stream_index {
                continue;
            }

            if self.decoder_ctx.send_packet(&packet).is_err() {
                continue;
            }

            let mut decoded = ffmpeg_next::frame::Audio::empty();
            while self.decoder_ctx.receive_frame(&mut decoded).is_ok() {
                if cancel.load(Ordering::Relaxed) {
                    return Ok(());
                }
                if !consume_frame(
                    &mut self.resampler,
                    self.target_sample_rate,
                    self.target_channels,
                    &decoded,
                    &mut consume,
                )? {
                    return Ok(());
                }
            }
        }

        if cancel.load(Ordering::Relaxed) {
            return Ok(());
        }

        log_i!(TAG, "decode_interleaved: flushing EOF frames");
        let _ = self.decoder_ctx.send_eof();
        let mut decoded = ffmpeg_next::frame::Audio::empty();
        while self.decoder_ctx.receive_frame(&mut decoded).is_ok() {
            if cancel.load(Ordering::Relaxed) {
                return Ok(());
            }
            if !consume_frame(
                &mut self.resampler,
                self.target_sample_rate,
                self.target_channels,
                &decoded,
                &mut consume,
            )? {
                return Ok(());
            }
        }
        log_i!(TAG, "decode_interleaved end");
        Ok(())
    }
}

fn build_decoder_and_meta(
    format_ctx: &Input,
) -> Result<(Audio, TrackMetadata), ffmpeg_next::Error> {
    let stream = format_ctx
        .streams()
        .best(ffmpeg_next::media::Type::Audio)
        .ok_or(ffmpeg_next::Error::StreamNotFound)?;

    let context = ffmpeg_next::codec::context::Context::from_parameters(stream.parameters())?;
    let decoder_ctx = context.decoder().audio()?;

    let metadata = metadata::build_from_input(format_ctx, &decoder_ctx);
    Ok((decoder_ctx, metadata))
}

fn consume_frame<F>(
    resampler_slot: &mut Option<ResamplerContext>,
    target_sr: u32,
    target_ch: u16,
    decoded: &ffmpeg_next::frame::Audio,
    consume: &mut F,
) -> Result<bool, ffmpeg_next::Error>
where
    F: FnMut(&[f32]) -> bool,
{
    if resampler_slot.is_none() {
        let mut layout = decoded.channel_layout();
        let channels = decoded.channels() as i32;
        let rate = if decoded.rate() > 0 {
            decoded.rate()
        } else {
            target_sr
        };
        if layout.is_empty() {
            layout = ffmpeg_next::channel_layout::ChannelLayout::default(if channels > 0 {
                channels
            } else {
                2
            });
        }
        let target_layout = ffmpeg_next::channel_layout::ChannelLayout::default(target_ch as i32);
        match ResamplerContext::get(
            decoded.format(),
            layout,
            rate,
            ffmpeg_next::format::Sample::F32(ffmpeg_next::format::sample::Type::Packed),
            target_layout,
            target_sr,
        ) {
            Ok(r) => *resampler_slot = Some(r),
            Err(e) => {
                log_e!(TAG, "resampler init failed: {:?}", e);
                return Ok(true);
            }
        }
    }

    let Some(resampler) = resampler_slot.as_mut() else {
        return Ok(true);
    };

    let mut resampled = ffmpeg_next::frame::Audio::empty();
    if resampler.run(decoded, &mut resampled).is_err() {
        log_w!(TAG, "resampler.run failed");
        return Ok(true);
    }

    let nb_samples = resampled.samples();
    let channels = resampled.channels();
    let total = nb_samples * channels as usize;
    if total == 0 {
        return Ok(true);
    }

    if !resampled.is_packed() || resampled.planes() == 0 {
        return Err(ffmpeg_next::Error::InvalidData);
    }
    let samples = bytemuck::try_cast_slice::<u8, f32>(resampled.data(0))
        .map_err(|_| ffmpeg_next::Error::InvalidData)?;
    let data = samples
        .get(..total)
        .ok_or(ffmpeg_next::Error::InvalidData)?;
    Ok(consume(data))
}
