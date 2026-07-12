package com.mocharealm.foundation.audio

import android.content.Context

/** Process-wide entry point for the native playback engine. */
object AudioEngine {
    init {
        System.loadLibrary("jni_bridge")
    }

    /** Initialize Android audio services. Safe to call more than once. */
    external fun init(context: Context)

    /** Replace the queue with [path] and begin playback. */
    external fun play(path: String): Boolean

    /**
     * Replace the queue with an audio file descriptor and begin playback.
     * The engine duplicates [fd]; the caller retains ownership of the original.
     */
    external fun playFd(fd: Int): Boolean

    external fun pause()
    external fun resume()

    /** Stop playback without clearing the pending queue. */
    external fun stop()

    /** Add a path to the end of the queue. */
    external fun addToQueue(path: String): Boolean

    /**
     * Add a file descriptor to the queue. The engine duplicates [fd]; the
     * caller may close the original after this method returns.
     */
    external fun addToQueueFd(fd: Int): Boolean

    /** Clear all queued items. The current track continues until stopped. */
    external fun clearQueue()

    /** Select and play a zero-based queue item. */
    external fun setQueueIndex(index: Int): Boolean

    /** Current zero-based queue item, or `-1` when no item is selected. */
    external fun getQueueIndex(): Int

    /** Seek to an absolute position. Positions beyond the duration are clamped. */
    external fun seekTo(positionMs: Long): Boolean

    external fun skipToNext(): Boolean
    external fun skipToPrevious(): Boolean

    /** Configure crossfade duration; valid values are 0..60,000 ms. */
    external fun setCrossfadeDuration(durationMs: Int): Boolean

    external fun setAnalysisEnabled(enabled: Boolean)
    external fun setReplayGainEnabled(enabled: Boolean)

    /** Prefer this typed overload in application code. */
    fun setPlayMode(mode: PlayMode) = setPlayMode(mode.nativeValue)

    /** Native compatibility entry point. Unknown values are rejected. */
    external fun setPlayMode(mode: Int): Boolean

    external fun getMetadata(): TrackMetadata?
    external fun getPlaybackStatus(): PlaybackStatus?

    /** Read tags and optional embedded cover art without starting playback. */
    external fun extractMetadataFd(fd: Int, tags: MutableMap<String, String>): ByteArray?
}
