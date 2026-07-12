//! Unified metadata extraction from an ffmpeg `Input`. Called from both
//! path- and fd-based open paths, and from bare probes that don't need a
//! full decoder handle.

use ffmpeg_next::decoder::Audio;
use ffmpeg_next::format::context::Input;
use std::path::Path;
use types::TrackMetadata;
use util::fd_io::FdFormatHandle;

pub fn build_from_input(format_ctx: &Input, decoder_ctx: &Audio) -> TrackMetadata {
    let mut metadata = TrackMetadata {
        duration_ms: if format_ctx.duration() > 0 {
            (format_ctx.duration() as u64) / 1000
        } else {
            0
        },
        sample_rate: decoder_ctx.rate(),
        channels: decoder_ctx.channels() as u16,
        bit_rate: decoder_ctx.bit_rate() as u32,
        ..Default::default()
    };

    let dict = format_ctx.metadata();
    metadata.title = dict.get("title").map(|v| v.to_string());
    metadata.artist = dict.get("artist").map(|v| v.to_string());
    metadata.album = dict.get("album").map(|v| v.to_string());
    metadata.album_artist = dict
        .get("album_artist")
        .or_else(|| dict.get("ALBUMARTIST"))
        .map(|v| v.to_string());
    metadata.genre = dict.get("genre").map(|v| v.to_string());
    metadata.year = dict.get("date").or_else(|| dict.get("year")).and_then(|v| {
        v.split(|c: char| !c.is_ascii_digit())
            .find(|s| s.len() == 4)
            .and_then(|s| s.parse::<i32>().ok())
    });
    metadata.track_number = dict
        .get("track")
        .and_then(|v| v.split('/').next().and_then(|s| s.parse::<i32>().ok()));
    metadata.disc_number = dict
        .get("disc")
        .and_then(|v| v.split('/').next().and_then(|s| s.parse::<i32>().ok()));
    metadata.lyrics = dict
        .get("LYRICS")
        .or_else(|| dict.get("lyrics"))
        .or_else(|| dict.get("lyrics-eng"))
        .map(|v| v.to_string());

    for s in format_ctx.streams() {
        if !s
            .disposition()
            .contains(ffmpeg_next::format::stream::Disposition::ATTACHED_PIC)
        {
            continue;
        }
        // SAFETY: AVStream and its attached packet are owned by format_ctx and
        // remain alive for this copy. FFmpeg guarantees `size` bytes at `data`.
        unsafe {
            let av_stream = s.as_ptr();
            let packet = &(*av_stream).attached_pic;
            if !packet.data.is_null() && packet.size > 0 {
                let slice = std::slice::from_raw_parts(packet.data, packet.size as usize);
                metadata.cover_art = Some(slice.to_vec());
                break;
            }
        }
    }

    metadata
}

pub fn probe_from_input(format_ctx: &Input) -> Result<TrackMetadata, ffmpeg_next::Error> {
    let stream = format_ctx
        .streams()
        .best(ffmpeg_next::media::Type::Audio)
        .ok_or(ffmpeg_next::Error::StreamNotFound)?;
    let context = ffmpeg_next::codec::context::Context::from_parameters(stream.parameters())?;
    let decoder_ctx = context.decoder().audio()?;
    Ok(build_from_input(format_ctx, &decoder_ctx))
}

pub fn probe_path<P: AsRef<Path>>(path: P) -> Result<TrackMetadata, ffmpeg_next::Error> {
    ffmpeg_next::init()?;
    let format_ctx = ffmpeg_next::format::input(&path)?;
    probe_from_input(&format_ctx)
}

pub fn probe_fd(fd: i32) -> Result<TrackMetadata, ffmpeg_next::Error> {
    let handle = FdFormatHandle::open(fd)?;
    probe_from_input(handle.input().ok_or(ffmpeg_next::Error::Bug)?)
}
