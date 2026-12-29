package com.mocharealm.foundation.audio

import android.content.Context
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.nio.charset.StandardCharsets

/** Process-wide entry point for the native playback engine. */
object AudioEngine {
    private const val METADATA_MAGIC = 0x3144464D
    private val playbackStatusBuffer = ThreadLocal.withInitial {
        ByteBuffer.allocateDirect(32).order(ByteOrder.LITTLE_ENDIAN)
    }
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

    external fun prepareSource(source: Source, seekable: Boolean, durationMs: Long): Boolean
    external fun prepareTransitionSource(source: Source, seekable: Boolean, durationMs: Long, id: Long, hints: IntArray?): Boolean
    external fun prepareTransitionPath(path: String, id: Long, hints: IntArray?): Boolean
    external fun cancelPreparedTransition(id: Long): Boolean
    external fun getPresentedTransition(): Long

    interface StemInference {
        fun infer(input: ByteBuffer, output: ByteBuffer, reset: Boolean): Boolean
        fun close()
    }

    external fun setStemSeparator(inference: StemInference?): Boolean
    external fun setAutoMixSeparator(lane: Int, inference: StemInference?): Boolean
    external fun setSingPitch(semitones: Int): Boolean
    external fun setStemGain(stem: Int, gain: Float): Boolean
    external fun setMixHints(hints: IntArray?): Boolean
    external fun getPresentationClock(output: ByteBuffer): Boolean

    external fun playPath(path: String, paused: Boolean): Boolean

    external fun playSource(
        source: Source,
        seekable: Boolean,
        startMs: Long,
        seekMs: Long,
        durationMs: Long,
        paused: Boolean,
    ): Boolean

    /**
     * Opt in only with a process-resident source whose resources remain
     * valid until Source.close, even after stop or another track.
     * True transfers ownership; on false the caller must close it.
     */
    external fun playRetainedSource(
        source: Source,
        seekable: Boolean,
        startMs: Long,
        seekMs: Long,
        durationMs: Long,
        paused: Boolean,
    ): Boolean

    /** Same ownership as playRetainedSource, for a prepared transition. */
    external fun prepareRetainedTransitionSource(
        source: Source,
        seekable: Boolean,
        durationMs: Long,
        id: Long,
        hints: IntArray?,
    ): Boolean

    external fun sourceFailed(): Boolean

    /** Callbacks must not synchronously reenter engine control APIs. */
    interface Source {
        /** Positive byte count, zero at EOF, negative on error. Do not retain [buffer]. */
        fun readAt(offset: Long, buffer: ByteBuffer): Int

        /** Length in bytes, or -1 when unknown. */
        fun getSize(): Long

        /**
         * May run concurrently with [readAt] or [getSize]. Signal cancellation
         * and wake them promptly. Must be thread-safe and nonblocking; do not
         * wait for the read, or acquire a lock held across its blocking I/O.
         */
        fun cancel()

        /** Resources are released after the outstanding reads have returned. */
        fun close()
    }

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

    /** Move a queued item without interrupting the current stream. */
    external fun moveQueueItem(fromIndex: Int, toIndex: Int): Boolean

    /** Seek to an absolute position. Positions beyond the duration are clamped. */
    external fun seekTo(positionMs: Long): Boolean

    external fun skipToNext(): Boolean
    external fun skipToPrevious(): Boolean

    /** Configure crossfade duration; valid values are 0..60,000 ms. */
    external fun setCrossfadeDuration(durationMs: Int): Boolean

    external fun setEqualizer(settings: Int)

    external fun setAlbumReplayGain(album: Boolean)

    /**
     * When enabled, track-to-track crossfades use vocal-mask + Mid/Side
     * soundstage automation (outgoing vocals duck while residual retreats;
     * incoming Mid rises in place and Side approaches from far).
     */
    external fun setSoundstageCrossfade(enabled: Boolean)

    /**
     * Enable/disable karaoke vocal suppression. Enabling prepares then ramps
     * mask α 0→1; disabling ramps 1→0.
     */
    external fun setKaraokeEnabled(enabled: Boolean)

    /** Karaoke α ramp duration in milliseconds (50..10_000). */
    external fun setKaraokeFadeMs(fadeMs: Int)

    /**
     * Karaoke status: [state] is 0=Off, 1=Preparing, 2=Active, 3=FadingOut;
     * [alpha] is the current wet mix in 0..1.
     */
    data class KaraokeStatus(val state: Int, val alpha: Float)

    fun getKaraokeStatus(): KaraokeStatus {
        val buffer = ByteBuffer.allocateDirect(8).order(ByteOrder.LITTLE_ENDIAN)
        if (!getKaraokeStatusDirect(buffer)) {
            return KaraokeStatus(0, 0f)
        }
        buffer.rewind()
        val state = buffer.int
        val alpha = buffer.float
        return KaraokeStatus(state, alpha)
    }

    private external fun getKaraokeStatusDirect(buffer: ByteBuffer): Boolean

    /** Enable or disable EBU R128 gain normalization. */
    external fun setEbuR128Enabled(enabled: Boolean)

    /**
     * Backward-compatible alias for [setEbuR128Enabled]. New code should use
     * the EBU R128 name.
     */
    @Deprecated("Use setEbuR128Enabled")
    fun setReplayGainEnabled(enabled: Boolean) = setEbuR128Enabled(enabled)

    /** Set or clear the calculated EBU R128 gain for one queued item. */
    external fun setQueueEbuR128Gain(index: Int, gainDb: Float): Boolean

    /** Backward-compatible alias for [setQueueEbuR128Gain]. */
    @Deprecated("Use setQueueEbuR128Gain")
    fun setQueueReplayGain(index: Int, gainDb: Float) =
        setQueueEbuR128Gain(index, gainDb)

    /** Returns track gains followed by the jointly-gated EBU R128 album gain. */
    external fun calculateEbuR128Album(fds: IntArray): FloatArray?

    /** Backward-compatible alias for [calculateEbuR128Album]. */
    @Deprecated("Use calculateEbuR128Album")
    fun calculateReplayGainAlbum(fds: IntArray) = calculateEbuR128Album(fds)

    /**
     * Provides eighteen native-owned, 16 kHz mono YAMNet windows to [block]. The
     * PCM data should be consumed within the callback.
     */
    fun <T> withMusicAnalysisPcm(fd: Int, block: (ByteBuffer) -> T): T? {
        val buffer = decodeMusicAnalysisPcm(fd) ?: return null
        return try {
            buffer.order(ByteOrder.nativeOrder())
            block(buffer)
        } finally {
            releaseMusicAnalysisPcm(buffer)
        }
    }

    /** Prefer this typed overload in application code. */
    fun setPlayMode(mode: PlayMode) = setPlayMode(mode.nativeValue)

    /** Native compatibility entry point. Unknown values are rejected. */
    external fun setPlayMode(mode: Int): Boolean

    external fun getMetadata(): TrackMetadata?
    external fun getDiagnosticLog(): String
    fun getPlaybackStatus(): PlaybackStatus? {
        val buffer = requireNotNull(playbackStatusBuffer.get())
        buffer.clear()
        buffer.order(ByteOrder.LITTLE_ENDIAN)
        if (!getPlaybackStatusDirect(buffer)) return null
        buffer.rewind()
        return PlaybackStatus(
            currentMs = buffer.long,
            durationMs = buffer.long,
            isPaused = buffer.int != 0,
            speed = buffer.float,
            playbackGeneration = buffer.long,
        )
    }

    private val spectrumBuffer=ThreadLocal.withInitial {ByteBuffer.allocateDirect(16).order(ByteOrder.LITTLE_ENDIAN)}
    /** Linear three-band energy of samples actually submitted to the output device. */
    fun readSpectrumPower(output:FloatArray):Boolean {
        require(output.size>=3)
        val buffer=requireNotNull(spectrumBuffer.get())
        buffer.clear()
        if(!getSpectrumPowerDirect(buffer)){output.fill(0f);return false}
        buffer.rewind()
        for(index in 0..2)output[index]=buffer.float
        return true
    }
    private external fun getSpectrumPowerDirect(buffer:ByteBuffer):Boolean

    /** Three FFT levels followed by the window sequence encoded as raw bits. */
    fun readVisualSpectrum(output: FloatArray): Boolean {
        require(output.size >= 4)
        val buffer = requireNotNull(spectrumBuffer.get())
        buffer.clear()
        if (!getVisualSpectrumDirect(buffer)) {
            output.fill(0f)
            return false
        }
        buffer.rewind()
        for (index in 0..2) output[index] = buffer.float
        output[3] = Float.fromBits(buffer.int)
        return true
    }

    private external fun getVisualSpectrumDirect(buffer: ByteBuffer): Boolean

    enum class OutputLayout(internal val nativeId: Int) {
        Automatic(0), Mono(1), Stereo(2), Surround51(3), Surround71(4), Surround514(5), Surround714(6),
    }

    enum class OutputChannel(internal val nativeId: Int) {
        Unknown(0), Mono(1), FrontLeft(2), FrontRight(3), FrontCenter(4), Lfe(5),
        BackLeft(6), BackRight(7), FrontLeftOfCenter(8), FrontRightOfCenter(9), BackCenter(10),
        SideLeft(11), SideRight(12), TopCenter(13), TopFrontLeft(14), TopFrontCenter(15),
        TopFrontRight(16), TopBackLeft(17), TopBackCenter(18), TopBackRight(19),
    }

    enum class OutputEncoding { Unknown, Unsigned8, Signed16, Signed24, Signed32, Float32 }
    enum class OutputDeviceKind { Unknown, Virtual, Speakers, Headphones, Digital, Line }
    enum class OutputLayoutChoice { Explicit, VerifiedEndpoint, StereoFallback }

    data class OutputPcm(
        val sampleRate: Int,
        val channelCount: Int,
        val encoding: OutputEncoding,
        /** Null means that positions were not verified for this particular format. */
        val channelMap: List<OutputChannel>?,
    )

    data class AdvertisedOutputFormat(val pcm: OutputPcm, val exclusive: Boolean)

    data class OutputInfo(
        val presentationDelayNs: Long?,
        val routeGeneration: Long,
        val deviceKind: OutputDeviceKind,
        val layoutChoice: OutputLayoutChoice?,
        val callback: OutputPcm,
        val backendStream: OutputPcm,
        val systemMix: OutputPcm?,
        val verifiedEndpoint: OutputPcm?,
        /** A known empty list differs from a backend without a capability query. */
        val advertisedFormats: List<AdvertisedOutputFormat>?,
        val backendName: String,
        val deviceName: String,
    )

    private val outputInfoBuffer = ThreadLocal.withInitial {
        ByteBuffer.allocateDirect(3840).order(ByteOrder.nativeOrder())
    }

    /** Snapshot of the negotiated endpoint, or null until initialized/after an unconfirmed route change. */
    fun outputInfo(): OutputInfo? {
        val buffer = requireNotNull(outputInfoBuffer.get())
        if (!outputInfoDirect(buffer)) return null
        fun pcm(offset: Int): OutputPcm {
            val count = buffer.getInt(offset + 4)
            val map = if (buffer.getInt(offset + 12) != 0 && count in 1..32) {
                List(count) { index ->
                    OutputChannel.entries.getOrNull(buffer.get(offset + 16 + index).toInt() and 0xff)
                        ?: OutputChannel.Unknown
                }
            } else null
            return OutputPcm(
                buffer.getInt(offset),
                count,
                OutputEncoding.entries.getOrNull(buffer.getInt(offset + 8)) ?: OutputEncoding.Unknown,
                map,
            )
        }
        fun name(offset: Int, capacity: Int): String {
            val bytes = ByteArray(capacity) { buffer.get(offset + it) }
            val end = bytes.indexOf(0)
            return String(bytes, 0, if (end >= 0) end else capacity, StandardCharsets.UTF_8)
        }
        val flags = buffer.getInt(20)
        val formatCount = buffer.getInt(24)
        return OutputInfo(
            buffer.getLong(0).takeIf { it >= 0L },
            buffer.getInt(8).toLong() and 0xffff_ffffL,
            OutputDeviceKind.entries.getOrNull(buffer.getInt(12)) ?: OutputDeviceKind.Unknown,
            OutputLayoutChoice.entries.getOrNull(buffer.getInt(16)),
            pcm(32), pcm(80),
            if (flags and 1 != 0) pcm(128) else null,
            if (flags and 2 != 0) pcm(176) else null,
            if (flags and 4 != 0 && formatCount in 0..64) List(formatCount) { index ->
                val offset = 224 + index * 52
                AdvertisedOutputFormat(pcm(offset), buffer.getInt(offset + 48) != 0)
            } else null,
            name(3552, 32), name(3584, 256),
        )
    }

    /** Reopen output on the control thread. Zero rate preserves the existing callback rate. */
    fun setOutputLayout(layout: OutputLayout, requestedRate: Int = 0): Boolean =
        setOutputLayoutDirect(layout.nativeId, requestedRate)

    /** Reopen with the explicitly specified PCM order; invalid or unsupported requests fail. */
    fun setOutputChannels(layout: List<OutputChannel>, requestedRate: Int = 0): Boolean =
        layout.size in 1..32 && setOutputChannelsDirect(ByteArray(layout.size) { layout[it].nativeId.toByte() }, requestedRate)

    /** A direct buffer containing the offline FAHRIR01 bank, or null to disable. */
    fun setHeadphoneHrir(bank: ByteBuffer?): Boolean {
        if (bank != null && !bank.isDirect) return false
        return setHeadphoneHrirDirect(bank?.slice())
    }

    /** Select the built-in compact measured HRTF on an approved software-headphone route. */
    external fun useBuiltinHeadphoneHrir(): Boolean

    /** Prepare the built-in HRIR on a stopped and verified dry AAudio stereo stream.
     *  Does not authorize a headphone route or enable spatial rendering. */
    external fun prewarmAndroidHeadphoneHrir(): Boolean

    /** Software binaural room return only. Clamped to 0..1; non-finite or zero disables it. */
    external fun setRoomTailStrength(strength: Float)

    /**
     * Prepare the checked offline Annex A.1 coefficients before opening tracks.
     * Pass a direct buffer, or null to clear. Fails while a decoder borrows them.
     * Success does not imply that the current stream can render as objects.
     */
    fun prepareJocAsset(asset: ByteBuffer?): Boolean {
        if (asset != null && !asset.isDirect) return false
        return prepareJocAssetDirect(asset?.slice())
    }

    private external fun prepareJocAssetDirect(asset: ByteBuffer?): Boolean
    private external fun outputInfoDirect(output: ByteBuffer): Boolean
    private external fun setOutputLayoutDirect(layout: Int, requestedRate: Int): Boolean
    private external fun setOutputChannelsDirect(layout: ByteArray, requestedRate: Int): Boolean
    private external fun setHeadphoneHrirDirect(bank: ByteBuffer?): Boolean

    /** Legacy capability check; the native stream policy does not reopen or change here. */
    @Deprecated("Use unspatializedAndroidRouteId() to verify the actual stream")
    external fun prepareAndroidSoftwareSpatialRoute(enabled: Boolean): Boolean

    /** Actual AAudio device ID only when its stream explicitly opts out of system spatialization. */
    external fun unspatializedAndroidRouteId(): Int

    /** After the host verifies a media headset, authorize its exact dry
     *  AAudio device ID without opening or restarting the output device. */
    external fun configureAndroidHeadphoneRoute(expectedId: Int, external: Boolean): Boolean

    enum class HeadPoseRoute(internal val nativeId: Int) {
        Unclassified(0),
        SystemSpatialized(1),
        SoftwareHeadphones(2),
    }

    const val HEAD_POSE_CAP_EXTERNAL = 1
    const val HEAD_POSE_CAP_FRESH = 1 shl 3
    const val HEAD_POSE_CAP_SOFTWARE_HEADPHONES = 1 shl 4

    /** Returns capability bits after engine initialization. Raw platform headset poses are not assumed. */
    external fun headPoseCapabilities(): Int

    /** Monotonic epoch for translating external measurement timestamps. */
    external fun headPoseMonotonicNs(): Long

    /**
     * Configure after initialization on a non-audio thread. Select SoftwareHeadphones
     * only when the host confirms a headphone route with OS spatialization disabled.
     * Unclassified or SystemSpatialized with externalInput=true is rejected.
     * Reconfigure on route changes; otherwise the renderer uses fixed or stale fallback.
     */
    fun configureHeadPose(route: HeadPoseRoute, externalInput: Boolean): Boolean =
        configureHeadPoseDirect(route.nativeId, externalInput)

    private external fun configureHeadPoseDirect(route: Int, externalInput: Boolean): Boolean

    /** External SOFA head-to-world quaternion (X forward, Y left, Z up), measured in the engine epoch. */
    external fun pushHeadPose(timestampNs: Long, w: Float, x: Float, y: Float, z: Float): Boolean

    external fun recenterHeadPose(): Boolean
    external fun clearHeadPose()


    /** Read tags and optional embedded cover art without starting playback. */
    external fun extractMetadataFd(fd: Int, tags: MutableMap<String, String>): ByteArray?

    /** Decode metadata; read-only cover views retain their backing memory if kept. */
    fun <T> withExtractedMetadataFd(
        fd: Int,
        block: (tags: Map<String, String>, cover: ByteBuffer?) -> T,
    ): T? {
        val buffer = extractMetadataFdDirect(fd) ?: return null
        return try {
            val metadata = decodeMetadata(buffer) ?: return null
            block(metadata.tags, metadata.cover)
        } finally {
            releaseMetadataBuffer(buffer)
        }
    }

    private class DecodedMetadata(val tags: Map<String, String>, val cover: ByteBuffer?)

    private fun decodeMetadata(buffer: ByteBuffer): DecodedMetadata? {
        buffer.order(ByteOrder.LITTLE_ENDIAN)
        if (buffer.remaining() < 2 * Int.SIZE_BYTES || buffer.int != METADATA_MAGIC) return null
        val tagCount = buffer.readCount() ?: return null
        // A cover length and two length fields per key/value pair must fit.
        val tagBytes = buffer.remaining() - Int.SIZE_BYTES
        if (tagBytes < 0 || tagCount > tagBytes / (2 * Int.SIZE_BYTES)) return null
        val tags = LinkedHashMap<String, String>(tagCount)
        repeat(tagCount) {
            val key = buffer.readString() ?: return null
            val value = buffer.readString() ?: return null
            tags[key] = value
        }
        if (buffer.remaining() < Int.SIZE_BYTES) return null
        val coverLength = buffer.int
        if (coverLength < 0 || coverLength > buffer.remaining()) return null
        val cover = if (coverLength > 0) {
            buffer.slice().apply { limit(coverLength) }.asReadOnlyBuffer()
        } else null
        return DecodedMetadata(tags, cover)
    }

    private fun ByteBuffer.readCount(): Int? =
        if (remaining() < Int.SIZE_BYTES) null else int.takeIf { it in 0..1_000_000 }

    private fun ByteBuffer.readString(): String? {
        val length = readCount() ?: return null
        if (length > remaining()) return null
        val value = slice().apply { limit(length) }
        position(position() + length)
        return StandardCharsets.UTF_8.decode(value).toString()
    }

    /** Optional v1 overlap telemetry; allocates no objects on the render thread. */
    external fun getPresentedOverlapV1(buffer: ByteBuffer): Boolean

    private external fun getPlaybackStatusDirect(buffer: ByteBuffer): Boolean
    private external fun extractMetadataFdDirect(fd: Int): ByteBuffer?
    private external fun releaseMetadataBuffer(buffer: ByteBuffer)
    private external fun decodeMusicAnalysisPcm(fd: Int): ByteBuffer?
    private external fun releaseMusicAnalysisPcm(buffer: ByteBuffer)
}
