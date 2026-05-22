use engine_core::TrackMetadata;
use ffmpeg_next::format::context::Input;
use ffmpeg_next::decoder::Audio;
use ffmpeg_next::software::resampling::Context as ResamplerContext;
use ringbuf::traits::Producer;
use ringbuf::HeapProd;
use std::path::Path;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Arc;

const ANDROID_LOG_ERROR: i32 = 6;
const ANDROID_LOG_WARN: i32 = 5;
const ANDROID_LOG_INFO: i32 = 4;
const ANDROID_LOG_DEBUG: i32 = 3;

unsafe extern "C" {
    fn __android_log_print(prio: i32, tag: *const std::ffi::c_char, fmt: *const std::ffi::c_char, ...) -> i32;
}

fn log_print(prio: i32, msg: &str) {
    unsafe {
        let tag = std::ffi::CString::new("FFmpegDecoder").unwrap();
        let fmt = std::ffi::CString::new("%s").unwrap();
        let c_msg = std::ffi::CString::new(msg).unwrap();
        __android_log_print(prio, tag.as_ptr(), fmt.as_ptr(), c_msg.as_ptr());
    }
}

macro_rules! log_debug {
    ($($arg:tt)*) => { log_print(ANDROID_LOG_DEBUG, &format!($($arg)*)) };
}
macro_rules! log_info {
    ($($arg:tt)*) => { log_print(ANDROID_LOG_INFO, &format!($($arg)*)) };
}
macro_rules! log_warn {
    ($($arg:tt)*) => { log_print(ANDROID_LOG_WARN, &format!($($arg)*)) };
}
macro_rules! log_error {
    ($($arg:tt)*) => { log_print(ANDROID_LOG_ERROR, &format!($($arg)*)) };
}

pub struct FFmpegDecoder {
    pub format_ctx: Option<Input>,
    pub decoder_ctx: Audio,
    pub resampler: Option<ResamplerContext>,
    pub target_sample_rate: u32,
    pub target_channels: u16,
    pub avio_ctx: *mut ffmpeg_next::ffi::AVIOContext,
    pub io_ctx: *mut FdIOContext,
}

unsafe impl Send for FFmpegDecoder {}

#[repr(C)]
struct FdIOContext {
    fd: i32,
    file_size: i64,
    start_pos: i64, // FD 的逻辑起点（Scoped Storage 可能非 0）
}

fn get_errno() -> i32 {
    std::io::Error::last_os_error().raw_os_error().unwrap_or(0)
}

unsafe extern "C" fn fd_read_packet(opaque: *mut std::ffi::c_void, buf: *mut u8, buf_size: i32) -> i32 {
    let ctx = unsafe { &*(opaque as *const FdIOContext) };
    loop {
        let bytes_read = unsafe { libc::read(ctx.fd, buf as *mut libc::c_void, buf_size as usize) };
        if bytes_read < 0 {
            let err = get_errno();
            if err == libc::EINTR {
                continue;
            }
            return -err;
        }
        if bytes_read == 0 {
            return ffmpeg_next::ffi::AVERROR_EOF;
        }
        return bytes_read as i32;
    }
}

unsafe extern "C" fn fd_seek(opaque: *mut std::ffi::c_void, offset: i64, whence: i32) -> i64 {
    let ctx = &*(opaque as *const FdIOContext);

    if whence == ffmpeg_next::ffi::AVSEEK_SIZE {
        return if ctx.file_size >= 0 { ctx.file_size - ctx.start_pos } else { -1 };
    }

    if ctx.file_size < 0 { return -1; }

    let safe_whence = whence & !ffmpeg_next::ffi::AVSEEK_FORCE;

    let target_pos = match safe_whence {
        libc::SEEK_SET => offset,
        libc::SEEK_CUR => {
            let cur_phys = libc::lseek64(ctx.fd, 0, libc::SEEK_CUR);
            if cur_phys < 0 { return -1; }
            cur_phys + offset
        },
        libc::SEEK_END => ctx.file_size + offset,
        _ => return -1,
    };

    let final_pos = ctx.start_pos + target_pos;

    let result = libc::lseek64(ctx.fd, final_pos, libc::SEEK_SET);
    if result < 0 {
        return -get_errno() as i64;
    }

    result - ctx.start_pos
}

/// 从 fd 打开 format context，返回 (Input, avio_ctx, io_ctx) 以便外部正确释放
fn open_format_ctx_from_fd(fd: i32) -> Result<(Input, *mut ffmpeg_next::ffi::AVIOContext, *mut FdIOContext), ffmpeg_next::Error> {
    unsafe {
        ffmpeg_next::init()?;

        let current_pos = libc::lseek64(fd, 0, libc::SEEK_CUR).max(0);
        let file_size = libc::lseek64(fd, 0, libc::SEEK_END);

        if file_size >= 0 {
            libc::lseek64(fd, current_pos, libc::SEEK_SET);
        }

        let io_ctx = libc::malloc(std::mem::size_of::<FdIOContext>()) as *mut FdIOContext;
        if io_ctx.is_null() {
            return Err(ffmpeg_next::Error::Bug);
        }
        (*io_ctx).fd = fd;
        (*io_ctx).file_size = file_size;
        (*io_ctx).start_pos = current_pos;

        let avio_buffer_size = 32768;
        let avio_buffer = ffmpeg_next::ffi::av_malloc(avio_buffer_size as usize) as *mut u8;
        if avio_buffer.is_null() {
            libc::free(io_ctx as *mut libc::c_void);
            return Err(ffmpeg_next::Error::Bug);
        }

        let avio_ctx = ffmpeg_next::ffi::avio_alloc_context(
            avio_buffer, avio_buffer_size, 0, io_ctx as *mut std::ffi::c_void,
            Some(fd_read_packet), None, Some(fd_seek)
        );

        if avio_ctx.is_null() {
            ffmpeg_next::ffi::av_free(avio_buffer as *mut std::ffi::c_void);
            libc::free(io_ctx as *mut libc::c_void);
            return Err(ffmpeg_next::Error::Bug);
        }

        let mut av_fmt_ctx = ffmpeg_next::ffi::avformat_alloc_context();
        (*av_fmt_ctx).pb = avio_ctx;
        (*av_fmt_ctx).flags |= 0x0080; // AVFMT_FLAG_CUSTOM_IO
        (*av_fmt_ctx).probesize = 32 * 1024 * 1024;

        if ffmpeg_next::ffi::avformat_open_input(&mut av_fmt_ctx, std::ptr::null(), std::ptr::null_mut(), std::ptr::null_mut()) < 0 {
            ffmpeg_next::ffi::av_freep(&mut (*avio_ctx).buffer as *mut _ as *mut std::ffi::c_void);
            let mut ctx = avio_ctx;
            ffmpeg_next::ffi::avio_context_free(&mut ctx);
            libc::free(io_ctx as *mut libc::c_void);
            return Err(ffmpeg_next::Error::InvalidData);
        }

        if ffmpeg_next::ffi::avformat_find_stream_info(av_fmt_ctx, std::ptr::null_mut()) < 0 {
            ffmpeg_next::ffi::avformat_close_input(&mut av_fmt_ctx);
            ffmpeg_next::ffi::av_freep(&mut (*avio_ctx).buffer as *mut _ as *mut std::ffi::c_void);
            let mut ctx = avio_ctx;
            ffmpeg_next::ffi::avio_context_free(&mut ctx);
            libc::free(io_ctx as *mut libc::c_void);
            return Err(ffmpeg_next::Error::InvalidData);
        }

        Ok((Input::wrap(av_fmt_ctx), avio_ctx, io_ctx))
    }
}

/// 安全释放 fd IO 相关资源：先 drop format_ctx，再释放 avio_ctx，最后释放 io_ctx
unsafe fn cleanup_fd_io(avio_ctx: *mut ffmpeg_next::ffi::AVIOContext, io_ctx: *mut FdIOContext) {
    if !avio_ctx.is_null() {
        ffmpeg_next::ffi::av_freep(&mut (*avio_ctx).buffer as *mut _ as *mut std::ffi::c_void);
        let mut ctx = avio_ctx;
        ffmpeg_next::ffi::avio_context_free(&mut ctx);
    }
    if !io_ctx.is_null() {
        libc::free(io_ctx as *mut libc::c_void);
    }
}

impl Drop for FFmpegDecoder {
    fn drop(&mut self) {
        self.format_ctx.take();
        unsafe { cleanup_fd_io(self.avio_ctx, self.io_ctx); }
    }
}

impl FFmpegDecoder {
    pub fn probe_metadata<P: AsRef<Path>>(path: P) -> Result<TrackMetadata, ffmpeg_next::Error> {
        ffmpeg_next::init()?;
        let format_ctx = ffmpeg_next::format::input(&path)?;
        let stream = format_ctx.streams().best(ffmpeg_next::media::Type::Audio)
            .ok_or(ffmpeg_next::Error::StreamNotFound)?;
        
        let context = ffmpeg_next::codec::context::Context::from_parameters(stream.parameters())?;
        let decoder_ctx = context.decoder().audio()?;
        
        let mut metadata = TrackMetadata {
            duration_ms: format_ctx.duration() as u64 / 1000,
            sample_rate: decoder_ctx.rate(),
            channels: decoder_ctx.channels() as u16,
            ..Default::default()
        };

        let dict = format_ctx.metadata();
        metadata.title = dict.get("title").map(|v| v.to_string());
        metadata.artist = dict.get("artist").map(|v| v.to_string());
        metadata.album = dict.get("album").map(|v| v.to_string());
        metadata.genre = dict.get("genre").map(|v| v.to_string());
        metadata.year = dict.get("date").and_then(|v| v.parse::<i32>().ok());
        metadata.lyrics = dict.get("LYRICS").map(|v| v.to_string());

        // Extract cover art from attached pictures
        for s in format_ctx.streams() {
            unsafe {
                let av_stream = s.as_ptr();
                let disposition = (*av_stream).disposition;
                if (disposition & ffmpeg_next::ffi::AV_DISPOSITION_ATTACHED_PIC) != 0 {
                    let packet = &(*av_stream).attached_pic;
                    if !packet.data.is_null() && packet.size > 0 {
                        let slice = std::slice::from_raw_parts(packet.data, packet.size as usize);
                        metadata.cover_art = Some(slice.to_vec());
                        break;
                    }
                }
            }
        }

        Ok(metadata)
    }

    pub fn probe_metadata_fd(fd: i32) -> Result<TrackMetadata, ffmpeg_next::Error> {
        let (format_ctx, avio_ctx, io_ctx) = open_format_ctx_from_fd(fd)?;
        let stream = format_ctx.streams().best(ffmpeg_next::media::Type::Audio)
            .ok_or(ffmpeg_next::Error::StreamNotFound)?;
        
        let context = ffmpeg_next::codec::context::Context::from_parameters(stream.parameters())?;
        let decoder_ctx = context.decoder().audio()?;
        
        let mut metadata = TrackMetadata {
            duration_ms: format_ctx.duration() as u64 / 1000,
            sample_rate: decoder_ctx.rate(),
            channels: decoder_ctx.channels() as u16,
            ..Default::default()
        };

        let dict = format_ctx.metadata();
        metadata.title = dict.get("title").map(|v| v.to_string());
        metadata.artist = dict.get("artist").map(|v| v.to_string());
        metadata.album = dict.get("album").map(|v| v.to_string());
        metadata.genre = dict.get("genre").map(|v| v.to_string());
        metadata.year = dict.get("date").and_then(|v| v.parse::<i32>().ok());
        metadata.lyrics = dict.get("LYRICS").map(|v| v.to_string());

        // Extract cover art from attached pictures
        for s in format_ctx.streams() {
            unsafe {
                let av_stream = s.as_ptr();
                let disposition = (*av_stream).disposition;
                if (disposition & ffmpeg_next::ffi::AV_DISPOSITION_ATTACHED_PIC) != 0 {
                    let packet = &(*av_stream).attached_pic;
                    if !packet.data.is_null() && packet.size > 0 {
                        let slice = std::slice::from_raw_parts(packet.data, packet.size as usize);
                        metadata.cover_art = Some(slice.to_vec());
                        break;
                    }
                }
            }
        }

        // 先 drop format_ctx（执行 avformat_close_input），再释放 IO 资源
        drop(format_ctx);
        unsafe { cleanup_fd_io(avio_ctx, io_ctx); }

        Ok(metadata)
    }

    pub fn new<P: AsRef<Path>>(path: P, target_sample_rate: u32, target_channels: u16) -> Result<Self, ffmpeg_next::Error> {
        log_info!("=== FFmpegDecoder::new START ===");
        log_info!("path={:?}, target_sample_rate={}, target_channels={}", path.as_ref(), target_sample_rate, target_channels);
        
        ffmpeg_next::init()?;
        let format_ctx = ffmpeg_next::format::input(&path)?;

        let stream = format_ctx.streams().best(ffmpeg_next::media::Type::Audio)
            .ok_or(ffmpeg_next::Error::StreamNotFound)?;

        log_info!("Audio stream found: index={}, duration={}ms", stream.index(), format_ctx.duration() / 1000);

        let context = ffmpeg_next::codec::context::Context::from_parameters(stream.parameters())?;
        let decoder_ctx = context.decoder().audio()?;

        log_info!("Decoder context created: format={:?}, rate={}, channels={}, channel_layout={}", 
            decoder_ctx.format(), decoder_ctx.rate(), decoder_ctx.channels(), decoder_ctx.channel_layout().bits());
        log_info!("Resampler will be lazily initialized on first decoded frame");

        Ok(Self {
            format_ctx: Some(format_ctx),
            decoder_ctx,
            resampler: None,
            target_sample_rate,
            target_channels,
            avio_ctx: std::ptr::null_mut(),
            io_ctx: std::ptr::null_mut(),
        })
    }

    pub fn new_from_fd(fd: i32, target_sample_rate: u32, target_channels: u16) -> Result<Self, ffmpeg_next::Error> {
        log_info!("=== FFmpegDecoder::new_from_fd START ===");
        log_info!("fd={}, target_sample_rate={}, target_channels={}", fd, target_sample_rate, target_channels);
        
        let (format_ctx, avio_ctx, io_ctx) = open_format_ctx_from_fd(fd)?;

        let stream = format_ctx.streams().best(ffmpeg_next::media::Type::Audio)
            .ok_or(ffmpeg_next::Error::StreamNotFound)?;

        log_info!("Audio stream found: index={}, duration={}ms", stream.index(), format_ctx.duration() / 1000);

        let context = ffmpeg_next::codec::context::Context::from_parameters(stream.parameters())?;
        let decoder_ctx = context.decoder().audio()?;

        log_info!("Decoder context created: format={:?}, rate={}, channels={}, channel_layout={}", 
            decoder_ctx.format(), decoder_ctx.rate(), decoder_ctx.channels(), decoder_ctx.channel_layout().bits());
        log_info!("Resampler will be lazily initialized on first decoded frame");

        Ok(Self {
            format_ctx: Some(format_ctx),
            decoder_ctx,
            resampler: None,
            target_sample_rate,
            target_channels,
            avio_ctx,
            io_ctx
        })
    }

    pub fn extract_metadata(&self) -> TrackMetadata {
        let format_ctx = self.format_ctx.as_ref().unwrap();
        let duration_ms = format_ctx.duration() as u64 / 1000;
        
        TrackMetadata {
            duration_ms,
            sample_rate: self.target_sample_rate,
            channels: self.target_channels,
            ..Default::default()
        }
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

    pub fn decode_and_push(&mut self, producer: &mut HeapProd<f32>, cancel_flag: Arc<AtomicBool>) -> Result<(), ffmpeg_next::Error> {
        log_info!("=== decode_and_push START ===");
        log_info!("target_sample_rate={}, target_channels={}", self.target_sample_rate, self.target_channels);
        
        let format_ctx = self.format_ctx.as_mut().unwrap();
        
        let stream_index = match format_ctx.streams().best(ffmpeg_next::media::Type::Audio) {
            Some(s) => {
                log_info!("Found audio stream: index={}", s.index());
                s.index()
            },
            None => {
                log_error!("No audio stream found!");
                return Err(ffmpeg_next::Error::StreamNotFound);
            }
        };
        
        // 打印解码器信息
        log_info!("Decoder context: format={:?}, rate={}, channels={}, channel_layout={}", 
            self.decoder_ctx.format(), self.decoder_ctx.rate(), self.decoder_ctx.channels(), self.decoder_ctx.channel_layout().bits());
        
        let mut packets = format_ctx.packets();
        let mut packet_count: u64 = 0;
        let mut decoded_frame_count: u64 = 0;
        let mut skipped_packet_count: u64 = 0;
        let mut resample_error_count: u64 = 0;
        let mut total_samples_pushed: u64 = 0;

        log_info!("Starting packet loop...");

        while let Some((stream, packet)) = packets.next() {
            if cancel_flag.load(Ordering::Relaxed) { 
                log_info!("Cancel flag detected, breaking packet loop");
                break; 
            }
            
            packet_count += 1;
            
            if stream.index() == stream_index {
                if packet_count <= 10 || packet_count % 100 == 0 {
                    log_debug!("Packet #{}: size={} pts={:?}", packet_count, packet.size(), packet.pts());
                }
                
                if self.decoder_ctx.send_packet(&packet).is_err() {
                    skipped_packet_count += 1;
                    if skipped_packet_count <= 10 || skipped_packet_count % 50 == 0 {
                        log_warn!("send_packet failed for packet #{} (total skipped: {})", packet_count, skipped_packet_count);
                    }
                    continue;
                }

                let mut decoded = ffmpeg_next::frame::Audio::empty();
                
                while self.decoder_ctx.receive_frame(&mut decoded).is_ok() {
                    if cancel_flag.load(Ordering::Relaxed) { 
                        log_info!("Cancel flag detected in receive_frame loop");
                        return Ok(()); 
                    }

                    decoded_frame_count += 1;
                    
                    if decoded_frame_count <= 5 || decoded_frame_count % 100 == 0 {
                        log_info!("Decoded frame #{}: format={:?}, rate={}, channels={}, samples={}, channel_layout={}",
                            decoded_frame_count, decoded.format(), decoded.rate(), decoded.channels(), decoded.samples(), decoded.channel_layout().bits());
                    }

                    if self.resampler.is_none() {
                        log_info!("Initializing resampler (lazy init on first frame)...");
                        
                        let mut source_layout = decoded.channel_layout();
                        let channels = decoded.channels() as i32;
                        let rate = decoded.rate();

                        log_info!("Source frame info: format={:?}, rate={}, channels={}, layout={}", 
                            decoded.format(), rate, channels, source_layout.bits());

                        if source_layout.is_empty() {
                            source_layout = ffmpeg_next::channel_layout::ChannelLayout::default(if channels > 0 { channels } else { 2 });
                            log_info!("Source layout was empty, generated default: {}", source_layout.bits());
                        }
                        
                        let actual_rate = if rate > 0 { rate } else { 
                            log_warn!("Source rate was 0, using target rate: {}", self.target_sample_rate);
                            self.target_sample_rate 
                        };
                        let target_layout = ffmpeg_next::channel_layout::ChannelLayout::default(self.target_channels as i32);
                        
                        log_info!("Resampler params: src_format={:?}, src_layout={}, src_rate={}, dst_format=F32Packed, dst_layout={}, dst_rate={}",
                            decoded.format(), source_layout.bits(), actual_rate, target_layout.bits(), self.target_sample_rate);
                        
                        match ResamplerContext::get(
                            decoded.format(),
                            source_layout,
                            actual_rate,
                            ffmpeg_next::format::Sample::F32(ffmpeg_next::format::sample::Type::Packed),
                            target_layout,
                            self.target_sample_rate,
                        ) {
                            Ok(r) => {
                                log_info!("Resampler initialized successfully!");
                                self.resampler = Some(r);
                            },
                            Err(e) => {
                                log_error!("Resampler initialization failed: {:?}", e);
                                continue;
                            }
                        }
                    }

                    if let Some(resampler) = self.resampler.as_mut() {
                        let mut resampled = ffmpeg_next::frame::Audio::empty();
                        
                        if resampler.run(&decoded, &mut resampled).is_err() {
                            resample_error_count += 1;
                            log_warn!("resampler.run failed for frame #{} (total errors: {})", decoded_frame_count, resample_error_count);
                            continue;
                        }
                        
                        let nb_samples = resampled.samples();
                        let channels = resampled.channels();
                        let total_samples = nb_samples * channels as usize;
                        
                        if decoded_frame_count <= 5 || decoded_frame_count % 100 == 0 {
                            log_info!("Resampled frame #{}: samples={}, channels={}, total={}", 
                                decoded_frame_count, nb_samples, channels, total_samples);
                        }
                        
                        if total_samples > 0 {
                            let data = unsafe {
                                std::slice::from_raw_parts((*resampled.as_ptr()).data[0] as *const f32, total_samples)
                            };
                            
                            let mut remaining = data;
                            let mut push_attempts = 0;
                            while !remaining.is_empty() {
                                if cancel_flag.load(Ordering::Relaxed) { 
                                    log_info!("Cancel flag detected during push");
                                    return Ok(()); 
                                }
                                let pushed = producer.push_slice(remaining);
                                total_samples_pushed += pushed as u64;
                                remaining = &remaining[pushed..];
                                push_attempts += 1;
                                if !remaining.is_empty() {
                                    std::thread::sleep(std::time::Duration::from_millis(5));
                                }
                            }
                        }
                    }
                }
            }
        }
        
        log_info!("Packet loop ended. packets={}, decoded_frames={}, skipped={}, resample_errors={}, samples_pushed={}", 
            packet_count, decoded_frame_count, skipped_packet_count, resample_error_count, total_samples_pushed);
        
        if cancel_flag.load(Ordering::Relaxed) { 
            log_info!("Cancel flag detected before EOF processing");
            return Ok(()); 
        }
        
        log_info!("Sending EOF to decoder...");
        let _ = self.decoder_ctx.send_eof();
        
        let mut decoded = ffmpeg_next::frame::Audio::empty();
        let mut eof_frame_count = 0;
        while self.decoder_ctx.receive_frame(&mut decoded).is_ok() {
            eof_frame_count += 1;
            log_info!("EOF frame #{}: format={:?}, rate={}, channels={}, samples={}", 
                eof_frame_count, decoded.format(), decoded.rate(), decoded.channels(), decoded.samples());
            
            if let Some(resampler) = self.resampler.as_mut() {
                let mut resampled = ffmpeg_next::frame::Audio::empty();
                if resampler.run(&decoded, &mut resampled).is_ok() {
                    let nb_samples = resampled.samples();
                    let channels = resampled.channels();
                    let total_samples = nb_samples * channels as usize;
                    
                    log_info!("EOF resampled frame #{}: samples={}, channels={}, total={}", eof_frame_count, nb_samples, channels, total_samples);
                    
                    if total_samples > 0 {
                        let data = unsafe {
                            std::slice::from_raw_parts((*resampled.as_ptr()).data[0] as *const f32, total_samples)
                        };
                        
                        let mut remaining = data;
                        while !remaining.is_empty() {
                            if cancel_flag.load(Ordering::Relaxed) { 
                                log_info!("Cancel flag detected during EOF push");
                                return Ok(()); 
                            }
                            let pushed = producer.push_slice(remaining);
                            total_samples_pushed += pushed as u64;
                            remaining = &remaining[pushed..];
                            if !remaining.is_empty() {
                                std::thread::yield_now();
                            }
                        }
                    }
                } else {
                    log_warn!("resampler.run failed for EOF frame #{}", eof_frame_count);
                }
            } else {
                log_warn!("No resampler available for EOF frame #{}", eof_frame_count);
            }
        }

        log_info!("=== decode_and_push END === packets={}, decoded_frames={}, eof_frames={}, skipped={}, resample_errors={}, total_samples_pushed={}", 
            packet_count, decoded_frame_count, eof_frame_count, skipped_packet_count, resample_error_count, total_samples_pushed);
        
        Ok(())
    }
}
