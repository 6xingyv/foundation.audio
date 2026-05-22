use engine::PlaybackEngine;
use std::path::PathBuf;
use std::thread;
use std::time::Duration;

fn main() {
    let files: Vec<PathBuf> = std::env::args().skip(1).map(PathBuf::from).collect();
    if files.is_empty() {
        eprintln!("Usage: cli-player <file1> [file2 ...]");
        return;
    }

    let engine = PlaybackEngine::new();
    for f in &files {
        engine.add_to_queue_path(f.to_string_lossy().to_string());
    }

    engine.set_queue_index(0);

    let total_ms: u64 = 60 * 60 * 1000; // wait up to 1h
    thread::sleep(Duration::from_millis(total_ms));
}
