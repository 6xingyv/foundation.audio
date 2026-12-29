import java.io.File
import java.util.Properties
import javax.inject.Inject
import org.gradle.api.DefaultTask
import org.gradle.api.file.ConfigurableFileCollection
import org.gradle.api.file.DirectoryProperty
import org.gradle.api.file.RegularFileProperty
import org.gradle.api.provider.Property
import org.gradle.api.tasks.*
import org.gradle.process.ExecOperations

val zigVersion = file(".zig-version").readText().trim()
val localConfig = Properties().apply {
    val config = rootProject.file("local.properties")
    if (config.isFile) config.inputStream().use(::load)
}
fun config(name: String): String? = providers.gradleProperty(name).orNull ?: localConfig.getProperty(name)
val windows = System.getProperty("os.name").lowercase().contains("windows")
val defaultZig = if (windows) {
    File(System.getenv("LOCALAPPDATA") ?: error("LOCALAPPDATA is not set"),
        "Programs/Zig/$zigVersion/zig-x86_64-windows-$zigVersion/zig.exe").absolutePath
} else "zig"
val zigExecutable = config("zig.executable") ?: System.getenv("ZIG_EXE") ?: defaultZig
val sdkPath = config("sdk.dir") ?: System.getenv("ANDROID_HOME") ?: System.getenv("ANDROID_SDK_ROOT")
val ndkPath = config("ndk.dir") ?: System.getenv("ANDROID_NDK_HOME")
    ?: sdkPath?.let { "$it/ndk/29.0.14206865" } ?: "missing-android-ndk"
val ffmpegPath = config("ffmpeg.android.dir") ?: "ffmpeg-android-shared"

// Paths, old environment variables and a private evaluation checkout are
// never distribution authorization. Keep the mode in each ABI's cache key.
val jocMode = providers.gradleProperty("joc.mode").getOrElse("off")
val explicitAsset = providers.gradleProperty("joc.asset").orNull?.takeIf { it.isNotBlank() }
val selectedAsset: File? = when (jocMode) {
    "off" -> {
        require(explicitAsset == null) { "Pass -Pjoc.mode=evaluation or distribution with -Pjoc.asset" }
        null
    }
    "evaluation" -> {
        logger.warn("JOC evaluation build: do not distribute these libraries or their host APK.")
        val path = explicitAsset ?: providers.environmentVariable("FA_JOC_ASSET").orNull
            ?: localConfig.getProperty("joc.asset")
        if (path.isNullOrBlank()) file(".local-assets/joc/etsi.bin") else rootProject.file(path)
    }
    "distribution" -> {
        val asset = rootProject.file(requireNotNull(explicitAsset) {
            "Confirm redistribution rights and specify -Pjoc.asset for distribution"
        })
        require(!asset.canonicalFile.startsWith(file(".local-assets").canonicalFile)) {
            "Private .local-assets inputs are for evaluation only"
        }
        asset
    }
    else -> error("Expected -Pjoc.mode=off, evaluation or distribution")
}

abstract class ZigAudioTask @Inject constructor(private val execOperations: ExecOperations) : DefaultTask() {
    @get:Input abstract val compiler: Property<String>
    @get:Input abstract val version: Property<String>
    @get:Input abstract val target: Property<String>
    @get:Input abstract val cpu: Property<String>
    @get:Input abstract val coefficientMode: Property<String>
    @get:Input abstract val ndk: Property<String>
    @get:InputFiles @get:PathSensitive(PathSensitivity.RELATIVE)
    abstract val sources: ConfigurableFileCollection
    @get:InputDirectory @get:PathSensitive(PathSensitivity.RELATIVE)
    abstract val ffmpeg: DirectoryProperty
    @get:Optional @get:InputFile @get:PathSensitive(PathSensitivity.NONE)
    abstract val jocAsset: RegularFileProperty
    @get:OutputFile abstract val library: RegularFileProperty
    @get:OutputFiles abstract val runtimeLibraries: ConfigurableFileCollection
    @get:Internal abstract val projectDirectory: DirectoryProperty
    @get:LocalState abstract val intermediate: DirectoryProperty
    @TaskAction fun compile() {
        val output = java.io.ByteArrayOutputStream()
        execOperations.exec { commandLine(compiler.get(), "version"); standardOutput = output }
        require(output.toString().trim() == version.get()) { "Expected Zig ${version.get()}, got $output" }
        val root = projectDirectory.get().asFile
        val configs = ffmpeg.get().dir("licenses").asFile.listFiles { f -> f.name.startsWith("config-") && f.extension == "mak" } ?: emptyArray()
        require(configs.isNotEmpty()) { "FFmpeg build provenance is missing (licenses/config-*.mak)" }
        for (file in configs) {
            val config = file.readText()
            require(Regex("(?m)^CONFIG_SHARED=yes$").containsMatchIn(config)) { "FFmpeg must be shared" }
            for (flag in listOf("GPL", "NONFREE", "VERSION3", "STATIC")) {
                require(Regex("(?m)^!CONFIG_${flag}=yes$").containsMatchIn(config)) { "FFmpeg $flag must be explicitly disabled" }
            }
        }
        require(File(ndk.get(), "source.properties").isFile) { "Android NDK missing: ${ndk.get()}" }
        for (name in listOf("avformat", "avcodec", "swresample", "avutil")) {
            require(ffmpeg.get().file("lib/lib$name.so").asFile.isFile) {
                "FFmpeg $name shared library missing. Provision LGPL shared FFmpeg or run with -PrebuildFfmpeg. Static archives are not accepted."
            }
        }
        val libraryDir = ffmpeg.get().dir("lib").asFile
        val provenanceDir = ffmpeg.get().dir("licenses").asFile
        require(File(provenanceDir, "source-tree.txt").readText().trim().matches(Regex("[0-9a-f]{40}")))
        val hasBridge = File(libraryDir, "libavcodec.so").readBytes()
            .toString(Charsets.ISO_8859_1).contains("mocharealm.eac3.skip.v1\u0000")
        require(hasBridge) { "Missing FFmpeg JOC skip fields; rebuild with -PrebuildFfmpeg" }
        execOperations.exec {
            workingDir = root
            commandLine(compiler.get(), "build", "-Dtarget=${target.get()}", "-Dcpu=${cpu.get()}",
                "-Dndk=${File(ndk.get()).absolutePath}", "-Dffmpeg=${ffmpeg.get().asFile.absolutePath}",
                "-Doptimize=ReleaseSafe", "-Dstrip=true", "--prefix", intermediate.get().asFile.absolutePath)
            args("-Djoc-mode=${coefficientMode.get()}")
            jocAsset.orNull?.asFile?.let { args("-Djoc-asset=${it.absolutePath}") }
        }
        val built = intermediate.get().file("lib/libjni_bridge.so").asFile
        require(built.isFile) { "Zig did not produce $built" }
        val destination = library.get().asFile
        destination.parentFile.mkdirs()
        built.copyTo(destination, overwrite = true)
        for (name in listOf("avformat", "avcodec", "swresample", "avutil")) {
            ffmpeg.get().file("lib/lib$name.so").asFile.copyTo(File(destination.parentFile, "lib$name.so"), overwrite = true)
        }
    }
}
val abis = mapOf(
    "arm64-v8a" to Pair("aarch64-linux-android", "baseline"),
    "armeabi-v7a" to Pair("arm-linux-androideabi", "cortex_a7"),
    "x86_64" to Pair("x86_64-linux-android", "baseline"),
)
val nativeTasks = abis.map { (abi, platform) ->
    tasks.register<ZigAudioTask>("buildAudioZig" + abi.replace("-", "").replace("_", "")) {
        group = "build"
        description = "Compile foundation.audio with Zig for $abi"
        compiler.set(zigExecutable); version.set(zigVersion)
        target.set(platform.first); cpu.set(platform.second); ndk.set(ndkPath)
        projectDirectory.set(layout.projectDirectory)
        sources.from(fileTree(layout.projectDirectory) { include("build.zig", "build.zig.zon", ".zig-version", "zig/src/**", "zig/include/**", "zig/vendor/**", "zig/device.c", "zig/exports.map") })
        ffmpeg.set(layout.projectDirectory.dir("$ffmpegPath/$abi"))
        coefficientMode.set(jocMode)
        selectedAsset?.let { jocAsset.set(it) }
        intermediate.set(layout.buildDirectory.dir("zig/$abi"))
        library.set(layout.projectDirectory.file("jniLibs/$abi/libjni_bridge.so"))
        runtimeLibraries.from(listOf("avformat", "avcodec", "swresample", "avutil").map { layout.projectDirectory.file("jniLibs/$abi/lib$it.so") })
        if (providers.gradleProperty("rebuildFfmpeg").isPresent) dependsOn("buildFfmpegAndroid")
    }
}
tasks.register("buildAudioJniAndroid") { group = "build"; dependsOn(nativeTasks) }
tasks.register("buildAndroidNative") { group = "build"; dependsOn("buildAudioJniAndroid") }
tasks.named("assemble") { dependsOn("buildAudioJniAndroid") }
tasks.named<Delete>("clean") { delete(layout.projectDirectory.dir("jniLibs")) }

// Share the exact same asset tree between a consuming APK and the ZIP.
// The decoder checks the fixed digest at compile time (eac3_joc/tables.zig).
val jocProvenance = tasks.register<WriteProperties>("writeJocProvenance") {
    destinationFile.set(layout.buildDirectory.file("audio-provenance/joc.properties"))
    property("mode", jocMode)
    if (selectedAsset != null) {
        property("source", "ETSI TS 103 420 V1.2.1 Annex A.1")
        property("sha256", "328db7a2580a0278e22305591101a6efab13c1ebefcbad7c7a442049b4305794")
    }
}
val notices = mapOf(
    "miniaudio" to listOf("zig/vendor/MINIAUDIO-LICENSE"),
    "truehd" to listOf("NOTICE", "LICENSE-APACHE", "LICENSE-LIBTRUEHD").map { "zig/src/decode/truehd/$it" },
    "openjoc" to listOf("NOTICE", "LICENSE-OpenJOC.txt").map { "zig/src/decode/eac3_joc/$it" },
    "sadie-ii-model" to listOf("NOTICE", "LICENSE").map { "third_party/sadie-ii-model/$it" },
)
fun ffmpegProvenance(abi: String) = layout.projectDirectory.dir("$ffmpegPath/$abi/licenses")
fun verifyMatchingFfmpegProvenance(): String {
    val base = ffmpegProvenance("arm64-v8a")
    val commit = base.file("source-commit.txt").asFile.readText().trim()
    require(commit.matches(Regex("[0-9a-f]{40}"))) { "Missing exact FFmpeg source commit" }
    val tree = base.file("source-tree.txt").asFile.readText().trim()
    require(tree.matches(Regex("[0-9a-f]{40}")))
    abis.keys.forEach { abi ->
        val provenance = ffmpegProvenance(abi)
        require(provenance.file("source-commit.txt").asFile.readText().trim() == commit) { "FFmpeg ABI source revisions differ" }
        require(provenance.file("source-tree.txt").asFile.readText().trim() == tree) { "FFmpeg ABI source trees differ" }
    }
    return tree
}

val copyFfmpegNotices = tasks.register<Sync>("copyFfmpegNotices") {
    group = "build"
    dependsOn(nativeTasks)
    doFirst { verifyMatchingFfmpegProvenance() }
    duplicatesStrategy = DuplicatesStrategy.EXCLUDE
    into("ffmpeg") {
        abis.keys.forEach { abi ->
            from(ffmpegProvenance(abi)) {
                include("COPYING.LGPLv2.1", "LICENSE.md", "config-*.mak", "configure-*.txt", "source-commit.txt", "source-tree.txt")
            }
        }
        from(layout.projectDirectory.file("zig/FFMPEG-NOTICE.txt"))
    }
    notices.forEach { (component, paths) ->
        paths.forEach { path ->
            val notice = layout.projectDirectory.file(path)
            inputs.file(notice) // a missing license must not be silently skipped by Sync
            from(notice) { into(component) }
        }
    }
    from(jocProvenance) { into("openjoc") }
    into(layout.buildDirectory.dir("generated/audioAssets/licenses"))
}
tasks.named("buildAudioJniAndroid") { dependsOn(copyFfmpegNotices) }

val verifyNative = tasks.register<Exec>("verifyAudioDistribution") {
    group = "verification"
    dependsOn(copyFfmpegNotices)
    commandLine(config("python.executable") ?: if (windows) "python" else "python3",
        "tools/verify-native.py", "--ndk", ndkPath, "--ffmpeg", ffmpegPath, "--release", jocMode)
}

val ffmpegSourceArchive = tasks.register<Exec>("archiveFfmpegSource") {
    group = "distribution"
    dependsOn(copyFfmpegNotices)
    val output = layout.buildDirectory.file("ffmpeg-distribution/ffmpeg-source.tar.gz")
    inputs.file("tools/ffmpeg_worktree.py")
    outputs.upToDateWhen { false }
    abis.keys.forEach { abi -> inputs.dir(ffmpegProvenance(abi)) }
    outputs.file(output)
    doFirst {
        val tree = verifyMatchingFfmpegProvenance()
        output.get().asFile.parentFile.mkdirs()
        commandLine(config("python.executable") ?: if (windows) "py" else "python3",
            "-B", "tools/ffmpeg_worktree.py", tree, output.get().asFile.absolutePath)
    }
}
tasks.register<Zip>("packageAudioDistribution") {
    group = "distribution"
    description = "Package JNI, separate LGPL FFmpeg shared objects, notices and matching FFmpeg source"
    require(jocMode != "evaluation") { "Cannot package a private JOC evaluation build" }
    dependsOn(ffmpegSourceArchive, verifyNative)
    archiveFileName.set("foundation-audio-zig-android.zip")
    destinationDirectory.set(layout.buildDirectory.dir("distributions"))
    from(layout.projectDirectory.dir("jniLibs")) {
        abis.keys.forEach { abi ->
            listOf("jni_bridge", "avformat", "avcodec", "swresample", "avutil").forEach { include("$abi/lib$it.so") }
        }
        into("jniLibs")
    }
    from(copyFfmpegNotices) { into("assets/licenses") }
    from(ffmpegSourceArchive) { into("sources") }
    from(layout.projectDirectory.file("zig/FFMPEG-NOTICE.txt"))
    from(layout.projectDirectory.file("zig/vendor/MINIAUDIO-LICENSE")) { into("licenses/miniaudio") }
}
