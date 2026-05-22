//! fd-based AVIOContext adapter shared by decoder probing + streaming.
//!
//! Creates an FFmpeg AVIOContext that reads/seeks an already-open file
//! descriptor (Android ParcelFileDescriptor's detached fd). The caller
//! retains ownership of the fd — this module will NOT close it; use
//! `FdFormatHandle::drop` to release only the ffmpeg side.

use ffmpeg_next::ffi::{
    avformat_alloc_context, avformat_close_input, avformat_find_stream_info,
    avformat_open_input, avio_alloc_context, avio_context_free, av_free, av_freep, av_malloc,
    AVFormatContext, AVIOContext, AVSEEK_FORCE, AVSEEK_SIZE,
};
use ffmpeg_next::format::context::Input;

#[repr(C)]
pub struct FdIOContext {
    pub fd: i32,
    pub file_size: i64,
    pub start_pos: i64,
}

fn errno() -> i32 {
    std::io::Error::last_os_error().raw_os_error().unwrap_or(0)
}

unsafe extern "C" fn fd_read_packet(
    opaque: *mut std::ffi::c_void,
    buf: *mut u8,
    buf_size: i32,
) -> i32 {
    let ctx = unsafe { &*(opaque as *const FdIOContext) };
    loop {
        let n = unsafe { libc::read(ctx.fd, buf as *mut libc::c_void, buf_size as usize) };
        if n < 0 {
            let err = errno();
            if err == libc::EINTR { continue; }
            return -err;
        }
        if n == 0 {
            return ffmpeg_next::ffi::AVERROR_EOF;
        }
        return n as i32;
    }
}

unsafe extern "C" fn fd_seek(opaque: *mut std::ffi::c_void, offset: i64, whence: i32) -> i64 {
    let ctx = unsafe { &*(opaque as *const FdIOContext) };

    if whence == AVSEEK_SIZE {
        return if ctx.file_size >= 0 { ctx.file_size - ctx.start_pos } else { -1 };
    }
    if ctx.file_size < 0 { return -1; }

    let safe_whence = whence & !AVSEEK_FORCE;
    let target = match safe_whence {
        libc::SEEK_SET => offset,
        libc::SEEK_CUR => {
            let cur = unsafe { libc::lseek64(ctx.fd, 0, libc::SEEK_CUR) };
            if cur < 0 { return -1; }
            cur + offset
        }
        libc::SEEK_END => ctx.file_size + offset,
        _ => return -1,
    };

    let final_pos = ctx.start_pos + target;
    let res = unsafe { libc::lseek64(ctx.fd, final_pos, libc::SEEK_SET) };
    if res < 0 {
        return -(errno() as i64);
    }
    res - ctx.start_pos
}

/// Owns the ffmpeg-side allocations for a fd-backed Input.
/// Drop order matters: close Input first, then free avio_ctx, then free io_ctx.
pub struct FdFormatHandle {
    pub input: Option<Input>,
    avio_ctx: *mut AVIOContext,
    io_ctx: *mut FdIOContext,
}

unsafe impl Send for FdFormatHandle {}

impl FdFormatHandle {
    /// Open an FFmpeg Input on `fd`. The fd is not owned/closed here.
    pub fn open(fd: i32) -> Result<Self, ffmpeg_next::Error> {
        unsafe {
            ffmpeg_next::init()?;

            let cur = libc::lseek64(fd, 0, libc::SEEK_CUR).max(0);
            let size = libc::lseek64(fd, 0, libc::SEEK_END);
            if size >= 0 {
                libc::lseek64(fd, cur, libc::SEEK_SET);
            }

            let io_ctx = libc::malloc(std::mem::size_of::<FdIOContext>()) as *mut FdIOContext;
            if io_ctx.is_null() {
                return Err(ffmpeg_next::Error::Bug);
            }
            (*io_ctx).fd = fd;
            (*io_ctx).file_size = size;
            (*io_ctx).start_pos = cur;

            let avio_buffer_size = 32768i32;
            let avio_buffer = av_malloc(avio_buffer_size as usize) as *mut u8;
            if avio_buffer.is_null() {
                libc::free(io_ctx as *mut libc::c_void);
                return Err(ffmpeg_next::Error::Bug);
            }

            let avio_ctx = avio_alloc_context(
                avio_buffer,
                avio_buffer_size,
                0,
                io_ctx as *mut std::ffi::c_void,
                Some(fd_read_packet),
                None,
                Some(fd_seek),
            );
            if avio_ctx.is_null() {
                av_free(avio_buffer as *mut std::ffi::c_void);
                libc::free(io_ctx as *mut libc::c_void);
                return Err(ffmpeg_next::Error::Bug);
            }

            let mut fmt: *mut AVFormatContext = avformat_alloc_context();
            (*fmt).pb = avio_ctx;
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
                libc::free(io_ctx as *mut libc::c_void);
                return Err(ffmpeg_next::Error::InvalidData);
            }

            if avformat_find_stream_info(fmt, std::ptr::null_mut()) < 0 {
                avformat_close_input(&mut fmt);
                free_avio(avio_ctx);
                libc::free(io_ctx as *mut libc::c_void);
                return Err(ffmpeg_next::Error::InvalidData);
            }

            Ok(Self {
                input: Some(Input::wrap(fmt)),
                avio_ctx,
                io_ctx,
            })
        }
    }

    pub fn input(&self) -> &Input { self.input.as_ref().unwrap() }
    pub fn input_mut(&mut self) -> &mut Input { self.input.as_mut().unwrap() }
    pub fn take_input(&mut self) -> Option<Input> { self.input.take() }
}

unsafe fn free_avio(avio_ctx: *mut AVIOContext) {
    if avio_ctx.is_null() { return; }
    av_freep(&mut (*avio_ctx).buffer as *mut _ as *mut std::ffi::c_void);
    let mut c = avio_ctx;
    avio_context_free(&mut c);
}

impl Drop for FdFormatHandle {
    fn drop(&mut self) {
        self.input.take();
        unsafe {
            free_avio(self.avio_ctx);
            if !self.io_ctx.is_null() {
                libc::free(self.io_ctx as *mut libc::c_void);
            }
        }
    }
}
