import android.content.Context
import com.mocharealm.foundation.audio.AudioEngine
import com.mocharealm.foundation.audio.AudioEngine.OutputChannel
import com.mocharealm.foundation.audio.AudioEngine.OutputLayout
import com.mocharealm.foundation.audio.AudioEngine.OutputEncoding
import com.mocharealm.foundation.audio.AudioEngine.OutputDeviceKind
import com.mocharealm.foundation.audio.AudioEngine.OutputLayoutChoice
import com.mocharealm.foundation.audio.AudioEngine.HeadPoseRoute
import com.mocharealm.foundation.audio.HeadTrackerSamples
import kotlin.math.PI
import kotlin.math.abs
import java.nio.ByteBuffer
import java.nio.ByteOrder

private fun checkHeadTrackerTransform() {
    val samples = HeadTrackerSamples()
    val zero = floatArrayOf(0f, 0f, 0f)
    val halfPi = (PI / 2).toFloat()
    val root = .70710678f
    fun close(a: Float, b: Float) = abs(a - b) < 1e-5f

    check(samples.read(zero, 90, 100, 50) == 40L)
    check(samples.read(zero, 90, 100, 51) == null)
    check(samples.read(zero, 110, 100, 51) == null)
    check(samples.read(zero, 91, 400_000_000, 500_000_000) == null)
    check(samples.read(floatArrayOf(Float.NaN, 0f, 0f), 91, 100, 51) == null)
    check(samples.read(floatArrayOf(0f, 0f, -halfPi), 95, 100, 51) != null)
    check(close(samples.w, root) && close(samples.z, root))
    check(samples.read(floatArrayOf(halfPi, 0f, 0f), 96, 100, 52) != null)
    check(close(samples.y, root))
    check(samples.read(floatArrayOf(0f, halfPi, 0f), 97, 100, 53) != null)
    check(close(samples.x, -root))
    samples.reset()
    check(samples.read(floatArrayOf(halfPi, 0f, 0f), 98, 100, 54) != null)
    check(close(samples.w, 1f) && close(samples.y, 0f))
    check(samples.read(zero, 99, 100, 55) != null)
    check(close(samples.w, root) && close(samples.y, -root))
}

// Host JVM, actual JNI and Miniaudio null output only. Never calls Android services.
fun main() = with(AudioEngine) {
    checkHeadTrackerTransform()
    check(outputInfo() == null)
    check(headPoseCapabilities() == 0)
    init(Context())
    val first = checkNotNull(outputInfo())
    check(first.backendName == "Null")
    check(first.deviceName.isNotEmpty())
    check(first.presentationDelayNs == null)
    check(checkNotNull(first.advertisedFormats).single().pcm.channelMap == null)
    check(!prepareJocAsset(ByteBuffer.allocate(4896)))
    check(!prepareJocAsset(ByteBuffer.allocateDirect(4896)))
    check(prepareJocAsset(null))
    System.getenv("FA_JOC_ANNEX_ASSET")?.let { filename ->
        val asset = java.io.File(filename).readBytes()
        val direct = ByteBuffer.allocateDirect(asset.size + 4)
        direct.position(4)
        direct.put(asset)
        direct.position(4)
        check(prepareJocAsset(direct))
        check(direct.position() == 4)
        check(prepareJocAsset(null))
        println("Optional JOC coefficient admission passed.")
    }
    check(first.callback.encoding == OutputEncoding.Float32)
    check(first.callback.channelMap == listOf(OutputChannel.FrontLeft, OutputChannel.FrontRight))
    check(first.deviceKind == OutputDeviceKind.Virtual)
    check(first.verifiedEndpoint == null && first.systemMix == null)
    check(first.layoutChoice == OutputLayoutChoice.StereoFallback)
    check(unspatializedAndroidRouteId() == 0)
    check(!prewarmAndroidHeadphoneHrir())
    check(!configureAndroidHeadphoneRoute(7, false))
    check(outputInfo() == first)  // null/desktop fallback remains unchanged
    check(!setOutputLayout(OutputLayout.Automatic, 48000))
    check(!setOutputLayout(OutputLayout.Stereo, -1))
    check(!setOutputChannels(listOf(OutputChannel.FrontRight, OutputChannel.FrontRight)))
    check(!setOutputChannels(listOf(OutputChannel.Unknown)))
    check(outputInfo() == first)
    check(setOutputLayout(OutputLayout.Surround714))
    val surround = checkNotNull(outputInfo())
    check(surround.routeGeneration != first.routeGeneration)
    check(surround.callback.channelCount == 12)
    check(surround.callback.channelMap?.last() == OutputChannel.TopBackRight)
    check(surround.layoutChoice == OutputLayoutChoice.Explicit)
    val map = listOf(OutputChannel.FrontRight, OutputChannel.FrontLeft)
    check(setOutputChannels(map))
    check(outputInfo()?.callback?.channelMap == map)
    check(setOutputLayout(OutputLayout.Automatic))
    check(!useBuiltinHeadphoneHrir())
    check(!configureHeadPose(HeadPoseRoute.SystemSpatialized, true))
    check(configureHeadPose(HeadPoseRoute.SoftwareHeadphones, true))
    check(useBuiltinHeadphoneHrir())
    setRoomTailStrength(0.5f)
    setRoomTailStrength(0f)
    val ns = headPoseMonotonicNs()
    check(pushHeadPose(ns, 1f, 0f, 0f, 0f))
    check(!pushHeadPose(ns, 1f, 0f, 0f, 0f))
    check(headPoseCapabilities() and HEAD_POSE_CAP_FRESH != 0)
    check(recenterHeadPose())
    clearHeadPose()
    check(headPoseCapabilities() and HEAD_POSE_CAP_FRESH == 0)
    check(!setHeadphoneHrir(ByteBuffer.allocate(60)))
    check(!setHeadphoneHrir(ByteBuffer.allocateDirect(60)))
    // A two-direction unit-test impulse bank with non-zero position and a bounded limit.
    val bank = ByteBuffer.allocateDirect(128).order(ByteOrder.LITTLE_ENDIAN)
    bank.position(4)
    bank.put("FAHRIR01".toByteArray()).putInt(first.callback.sampleRate).putInt(2).putInt(1)
    for (f in floatArrayOf(.8660254f, .5f, 0f, .75f, 0f, .8660254f, -.5f, 0f, .75f, 0f)) bank.putFloat(f)
    bank.limit(bank.position())
    bank.position(4)
    check(setHeadphoneHrir(bank))
    check(bank.position() == 4)
    check(setHeadphoneHrir(null))
    check(setOutputLayout(OutputLayout.Stereo))
    check(headPoseCapabilities() and HEAD_POSE_CAP_SOFTWARE_HEADPHONES == 0)
    check(!useBuiltinHeadphoneHrir())
    check(!setHeadphoneHrir(bank))
    println("Native output, HRIR and pose JNI checks passed.")
}
