package com.mocharealm.foundation.audio

object AudioEngine {
    init {
        System.loadLibrary("jni_bridge")
    }

    /**
     * Initialize the audio engine. Should be called before any other methods.
     */
    external fun init()

    /**
     * Play an audio file from the given path.
     * @param path The absolute path to the audio file.
     */
    external fun play(path: String)

    /**
     * Pause the current playback.
     */
    external fun pause()

    /**
     * Resume the current playback if it's paused.
     */
    external fun resume()

    /**
     * Stop the current playback and clear the current track state.
     */
    external fun stop()

    /**
     * Add an audio file to the playback queue.
     * @param path The absolute path to the audio file.
     */
    external fun addToQueue(path: String)

    /**
     * Clear all pending items in the playback queue.
     */
    external fun clearQueue()

    /**
     * Set the crossfade duration in milliseconds between tracks.
     * @param durationMs the duration in ms.
     */
    external fun setCrossfadeDuration(durationMs: Int)

    /**
     * Set the play mode for the queue.
     * @param mode 1: ListLoop, 2: SingleLoop, 3: Shuffle, other: None
     */
    external fun setPlayMode(mode: Int)

    /**
     * Get the metadata of the currently playing track.
     * @return TrackMetadata object or null if none is playing.
     */
    external fun getMetadata(): TrackMetadata?

    /**
     * Get the current playback status.
     * @return PlaybackStatus object or null if there is no active output.
     */
    external fun getPlaybackStatus(): PlaybackStatus?
}
