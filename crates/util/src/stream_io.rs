//! Byte-stream AVIOContext for progressive/remote media.
//!
//! Unlike [`crate::fd_io`], this path never takes ownership of a file
//! descriptor. Callers supply a [`MediaByteSource`] (network pipe, memory
//! buffer, custom reader). FFmpeg demuxes through AVIO callbacks so remote
//! fabric streams can be decoded without materializing a local fd.

use ffmpeg_next::ffi::{
    AVFormatContext, AVIOContext, AVSEEK_FORCE, AVSEEK_SIZE, av_free, av_freep, av_malloc,
    avformat_alloc_context, avformat_close_input, avformat_find_stream_info, avformat_open_input,
    avio_alloc_context, avio_context_free,
};
use ffmpeg_next::format::context::Input;
use std::io::{self, SeekFrom};

/// Byte source for demuxing. Implemented by memory buffers, pipes, and
/// platform bridges that expose a fabric reliable stream as reads.
pub trait MediaByteSource: Send {
    fn read(&mut self, buf: &mut [u8]) -> io::Result<usize>;

    /// Seek when the underlying transport allows it. Progressive fabric media
    /// streams typically return an error and report `is_seekable() == false`.
    fn seek(&mut self, pos: SeekFrom) -> io::Result<u64>;

    fn is_seekable(&self) -> bool {
        false
    }

    /// Total length when known up front (enables better probing). Unknown
    /// progressive streams return `None`.
    fn byte_len(&self) -> Option<u64> {
        None
    }
}

impl MediaByteSource for io::Cursor<Vec<u8>> {
    fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
        io::Read::read(self, buf)
    }

    fn seek(&mut self, pos: SeekFrom) -> io::Result<u64> {
        io::Seek::seek(self, pos)
    }

    fn is_seekable(&self) -> bool {
        true
    }

    fn byte_len(&self) -> Option<u64> {
        Some(self.get_ref().len() as u64)
    }
}

impl MediaByteSource for io::Cursor<&[u8]> {
    fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
        io::Read::read(self, buf)
    }

    fn seek(&mut self, pos: SeekFrom) -> io::Result<u64> {
        io::Seek::seek(self, pos)
    }

    fn is_seekable(&self) -> bool {
        true
    }

    fn byte_len(&self) -> Option<u64> {
        Some(self.get_ref().len() as u64)
    }
}

/// Progressive reader over an owned POSIX file descriptor (pipe or file).
///
/// Used by Android fabric media streams: Hub hands a pipe fd, ability reads
/// compressed container bytes without treating the fd as a seekable local file.
pub struct OwnedFdByteSource {
    fd: i32,
    remaining: Option<u64>,
    seekable: bool,
}

impl OwnedFdByteSource {
    /// Takes ownership of `fd` (will be closed on drop).
    pub fn new(fd: i32) -> Self {
        Self {
            fd,
            remaining: None,
            seekable: false,
        }
    }

    /// Progressive object with known remaining length (after a framing header).
    pub fn with_byte_length(fd: i32, byte_length: u64) -> Self {
        Self {
            fd,
            remaining: (byte_length > 0).then_some(byte_length),
            seekable: false,
        }
    }

    pub fn fd(&self) -> i32 {
        self.fd
    }
}

impl Drop for OwnedFdByteSource {
    fn drop(&mut self) {
        if self.fd >= 0 {
            unsafe {
                libc::close(self.fd);
            }
            self.fd = -1;
        }
    }
}

// SAFETY: exclusive ownership of the fd; moved to one decoder thread.
unsafe impl Send for OwnedFdByteSource {}

impl MediaByteSource for OwnedFdByteSource {
    fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
        if buf.is_empty() {
            return Ok(0);
        }
        if let Some(0) = self.remaining {
            return Ok(0);
        }
        let max = match self.remaining {
            Some(left) => usize::try_from(left).unwrap_or(buf.len()).min(buf.len()),
            None => buf.len(),
        };
        loop {
            // Windows CRT `read` takes `c_uint`; Unix takes `size_t`.
            #[cfg(windows)]
            let count = max as u32;
            #[cfg(not(windows))]
            let count = max as libc::size_t;
            let n = unsafe {
                libc::read(self.fd, buf.as_mut_ptr() as *mut libc::c_void, count)
            };
            if n < 0 {
                let err = io::Error::last_os_error();
                if err.kind() == io::ErrorKind::Interrupted {
                    continue;
                }
                return Err(err);
            }
            let n = n as usize;
            if let Some(left) = self.remaining.as_mut() {
                *left = left.saturating_sub(n as u64);
            }
            return Ok(n);
        }
    }

    fn seek(&mut self, _pos: SeekFrom) -> io::Result<u64> {
        Err(io::Error::new(
            io::ErrorKind::Unsupported,
            "progressive fabric fd stream is not seekable",
        ))
    }

    fn is_seekable(&self) -> bool {
        self.seekable
    }

    fn byte_len(&self) -> Option<u64> {
        self.remaining
    }
}

struct StreamIoContext {
    source: Box<dyn MediaByteSource>,
    position: u64,
    file_size: i64,
    seekable: bool,
}

/// Owns FFmpeg allocations for a stream-backed `Input`.
///
/// Drop order: `Input` first, then AVIO, then the byte source.
pub struct StreamFormatHandle {
    input: Option<Input>,
    avio_ctx: *mut AVIOContext,
    io_ctx: *mut StreamIoContext,
}

// SAFETY: exclusive ownership; moved to a single decoder thread.
unsafe impl Send for StreamFormatHandle {}

impl StreamFormatHandle {
    pub fn open(source: Box<dyn MediaByteSource>) -> Result<Self, ffmpeg_next::Error> {
        ffmpeg_next::init()?;
        let seekable = source.is_seekable();
        let file_size = source
            .byte_len()
            .map(|len| i64::try_from(len).unwrap_or(-1))
            .unwrap_or(-1);

        unsafe {
            let io_box = Box::new(StreamIoContext {
                source,
                position: 0,
                file_size,
                seekable,
            });
            let io_ctx = Box::into_raw(io_box);

            let avio_buffer_size = 32_768i32;
            let avio_buffer = av_malloc(avio_buffer_size as usize) as *mut u8;
            if avio_buffer.is_null() {
                drop(Box::from_raw(io_ctx));
                return Err(ffmpeg_next::Error::Bug);
            }

            let seek_cb = if seekable {
                Some(stream_seek as _)
            } else {
                None
            };
            let avio_ctx = avio_alloc_context(
                avio_buffer,
                avio_buffer_size,
                0,
                io_ctx as *mut std::ffi::c_void,
                Some(stream_read_packet),
                None,
                seek_cb,
            );
            if avio_ctx.is_null() {
                av_free(avio_buffer as *mut std::ffi::c_void);
                drop(Box::from_raw(io_ctx));
                return Err(ffmpeg_next::Error::Bug);
            }
            (*avio_ctx).seekable = if seekable { 1 } else { 0 };

            let mut fmt: *mut AVFormatContext = avformat_alloc_context();
            if fmt.is_null() {
                free_avio(avio_ctx);
                drop(Box::from_raw(io_ctx));
                return Err(ffmpeg_next::Error::Bug);
            }
            (*fmt).pb = avio_ctx;
            // AVFMT_FLAG_CUSTOM_IO
            (*fmt).flags |= 0x0080;
            (*fmt).probesize = 32 * 1024 * 1024;

            if avformat_open_input(
                &mut fmt,
                std::ptr::null(),
                std::ptr::null_mut(),
                std::ptr::null_mut(),
            ) < 0
            {
                free_avio(avio_ctx);
                drop(Box::from_raw(io_ctx));
                return Err(ffmpeg_next::Error::InvalidData);
            }

            if avformat_find_stream_info(fmt, std::ptr::null_mut()) < 0 {
                avformat_close_input(&mut fmt);
                free_avio(avio_ctx);
                drop(Box::from_raw(io_ctx));
                return Err(ffmpeg_next::Error::InvalidData);
            }

            Ok(Self {
                input: Some(Input::wrap(fmt)),
                avio_ctx,
                io_ctx,
            })
        }
    }

    pub fn take_input(&mut self) -> Result<Input, ffmpeg_next::Error> {
        self.input.take().ok_or(ffmpeg_next::Error::Bug)
    }
}

fn free_avio(avio_ctx: *mut AVIOContext) {
    if avio_ctx.is_null() {
        return;
    }
    unsafe {
        av_freep(&mut (*avio_ctx).buffer as *mut _ as *mut std::ffi::c_void);
        let mut context = avio_ctx;
        avio_context_free(&mut context);
    }
}

impl Drop for StreamFormatHandle {
    fn drop(&mut self) {
        self.input.take();
        unsafe {
            free_avio(self.avio_ctx);
            if !self.io_ctx.is_null() {
                drop(Box::from_raw(self.io_ctx));
            }
        }
    }
}

unsafe extern "C" fn stream_read_packet(
    opaque: *mut std::ffi::c_void,
    buf: *mut u8,
    buf_size: i32,
) -> i32 {
    if opaque.is_null() || buf.is_null() || buf_size <= 0 {
        return -libc::EINVAL;
    }
    let ctx = unsafe { &mut *(opaque as *mut StreamIoContext) };
    let slice = unsafe { std::slice::from_raw_parts_mut(buf, buf_size as usize) };
    match ctx.source.read(slice) {
        Ok(0) => ffmpeg_next::ffi::AVERROR_EOF,
        Ok(n) => {
            ctx.position = ctx.position.saturating_add(n as u64);
            n as i32
        }
        Err(error) if error.kind() == io::ErrorKind::Interrupted => {
            // Retry once from FFmpeg's perspective by reporting EINTR.
            -libc::EINTR
        }
        Err(error) => {
            let code = error.raw_os_error().unwrap_or(libc::EIO);
            -code
        }
    }
}

unsafe extern "C" fn stream_seek(
    opaque: *mut std::ffi::c_void,
    offset: i64,
    whence: i32,
) -> i64 {
    if opaque.is_null() {
        return -(libc::EINVAL as i64);
    }
    let ctx = unsafe { &mut *(opaque as *mut StreamIoContext) };
    if !ctx.seekable {
        return -(libc::ENOSYS as i64);
    }

    if whence == AVSEEK_SIZE {
        return if ctx.file_size >= 0 {
            ctx.file_size
        } else {
            -(libc::ENOSYS as i64)
        };
    }

    let safe_whence = whence & !AVSEEK_FORCE;
    let target = match safe_whence {
        libc::SEEK_SET => offset,
        libc::SEEK_CUR => {
            let Ok(pos) = i64::try_from(ctx.position) else {
                return -(libc::EOVERFLOW as i64);
            };
            match pos.checked_add(offset) {
                Some(v) => v,
                None => return -(libc::EOVERFLOW as i64),
            }
        }
        libc::SEEK_END => {
            if ctx.file_size < 0 {
                return -(libc::ENOSYS as i64);
            }
            match ctx.file_size.checked_add(offset) {
                Some(v) => v,
                None => return -(libc::EOVERFLOW as i64),
            }
        }
        _ => return -(libc::EINVAL as i64),
    };
    if target < 0 {
        return -(libc::EINVAL as i64);
    }
    let Ok(abs) = u64::try_from(target) else {
        return -(libc::EINVAL as i64);
    };
    match ctx.source.seek(SeekFrom::Start(abs)) {
        Ok(new_pos) => {
            ctx.position = new_pos;
            target
        }
        Err(_) => -(libc::EIO as i64),
    }
}
