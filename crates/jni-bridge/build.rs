fn main() {
    // Link zlib for FFmpeg
    println!("cargo:rustc-link-lib=z");
    
    // Link Android log library for __android_log_print
    println!("cargo:rustc-link-lib=log");
    
    // If using pre-built FFmpeg, specify the library path
    if let Ok(ffmpeg_dir) = std::env::var("FFMPEG_DIR") {
        println!("cargo:rustc-link-search=native={}/lib", ffmpeg_dir);
    }
}
