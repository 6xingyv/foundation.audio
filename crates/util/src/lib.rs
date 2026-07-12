//! Cross-crate utilities: logging macros + fd-based AVIO adapter.

#[cfg(target_os = "android")]
#[macro_export]
macro_rules! log_d {
    ($tag:expr, $($arg:tt)*) => {{
        $crate::__android::write(3, $tag, &format!($($arg)*));
    }};
}

#[cfg(target_os = "android")]
#[macro_export]
macro_rules! log_i {
    ($tag:expr, $($arg:tt)*) => {{
        $crate::__android::write(4, $tag, &format!($($arg)*));
    }};
}

#[cfg(target_os = "android")]
#[macro_export]
macro_rules! log_w {
    ($tag:expr, $($arg:tt)*) => {{
        $crate::__android::write(5, $tag, &format!($($arg)*));
    }};
}

#[cfg(target_os = "android")]
#[macro_export]
macro_rules! log_e {
    ($tag:expr, $($arg:tt)*) => {{
        $crate::__android::write(6, $tag, &format!($($arg)*));
    }};
}

#[cfg(not(target_os = "android"))]
#[macro_export]
macro_rules! log_d { ($tag:expr, $($arg:tt)*) => { eprintln!("[{}][D] {}", $tag, format!($($arg)*)); }; }
#[cfg(not(target_os = "android"))]
#[macro_export]
macro_rules! log_i { ($tag:expr, $($arg:tt)*) => { eprintln!("[{}][I] {}", $tag, format!($($arg)*)); }; }
#[cfg(not(target_os = "android"))]
#[macro_export]
macro_rules! log_w { ($tag:expr, $($arg:tt)*) => { eprintln!("[{}][W] {}", $tag, format!($($arg)*)); }; }
#[cfg(not(target_os = "android"))]
#[macro_export]
macro_rules! log_e { ($tag:expr, $($arg:tt)*) => { eprintln!("[{}][E] {}", $tag, format!($($arg)*)); }; }

#[cfg(target_os = "android")]
pub mod __android {
    use std::os::raw::{c_char, c_int};
    unsafe extern "C" {
        fn __android_log_print(prio: c_int, tag: *const c_char, fmt: *const c_char, ...) -> c_int;
    }

    pub fn write(priority: c_int, tag: &str, message: &str) {
        let message = std::ffi::CString::new(message).unwrap_or_default();
        let tag = std::ffi::CString::new(tag).unwrap_or_default();
        // SAFETY: both pointers are valid NUL-terminated strings for the
        // duration of the call. The message is passed as data, not a format.
        unsafe {
            __android_log_print(priority, tag.as_ptr(), c"%s".as_ptr(), message.as_ptr());
        }
    }
}

pub mod fd_io;
