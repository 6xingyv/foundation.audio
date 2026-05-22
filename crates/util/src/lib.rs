//! Cross-crate utilities: logging macros + fd-based AVIO adapter.

#[cfg(target_os = "android")]
#[macro_export]
macro_rules! log_d {
    ($tag:expr, $($arg:tt)*) => {{
        let msg = std::ffi::CString::new(format!($($arg)*)).unwrap_or_default();
        let tag = std::ffi::CString::new($tag).unwrap_or_default();
        unsafe {
            $crate::__android::__android_log_print(3, tag.as_ptr(), msg.as_ptr());
        }
    }};
}

#[cfg(target_os = "android")]
#[macro_export]
macro_rules! log_i {
    ($tag:expr, $($arg:tt)*) => {{
        let msg = std::ffi::CString::new(format!($($arg)*)).unwrap_or_default();
        let tag = std::ffi::CString::new($tag).unwrap_or_default();
        unsafe {
            $crate::__android::__android_log_print(4, tag.as_ptr(), msg.as_ptr());
        }
    }};
}

#[cfg(target_os = "android")]
#[macro_export]
macro_rules! log_w {
    ($tag:expr, $($arg:tt)*) => {{
        let msg = std::ffi::CString::new(format!($($arg)*)).unwrap_or_default();
        let tag = std::ffi::CString::new($tag).unwrap_or_default();
        unsafe {
            $crate::__android::__android_log_print(5, tag.as_ptr(), msg.as_ptr());
        }
    }};
}

#[cfg(target_os = "android")]
#[macro_export]
macro_rules! log_e {
    ($tag:expr, $($arg:tt)*) => {{
        let msg = std::ffi::CString::new(format!($($arg)*)).unwrap_or_default();
        let tag = std::ffi::CString::new($tag).unwrap_or_default();
        unsafe {
            $crate::__android::__android_log_print(6, tag.as_ptr(), msg.as_ptr());
        }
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
        pub fn __android_log_print(prio: c_int, tag: *const c_char, fmt: *const c_char, ...) -> c_int;
    }
}

pub mod fd_io;
