plugins {
    base
}

// FFmpeg is a separate, infrequent dependency build. Ordinary audio changes
// compile natively with Zig and consume the installed FFmpeg archives.
if (providers.gradleProperty("rebuildFfmpeg").isPresent) {
    apply(from = "gradle/ffmpeg.gradle.kts")
}
apply(from = "gradle/audio.gradle.kts")
