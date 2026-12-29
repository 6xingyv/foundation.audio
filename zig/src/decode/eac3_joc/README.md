# E-AC-3 JOC: opt-in ordinary-carrier subset

Ordinary playback remains FFmpeg PCM by default. This code does **not** advertise broad Atmos support or recover original authoring identities. Its narrow production gate is separate from the more permissive diagnostic readers.

## Activation

The optional asset contains numeric Huffman trees and the QMF prototype from [ETSI TS 103 420 v1.2.1, Annex A.1](https://www.etsi.org/deliver/etsi_ts/103400_103499/103420/01.02.01_60/ts_103420v010201p0.zip). Check rights to use that companion archive before preparing it. The source tree does not contain it and the build never fetches it.

```sh
mkdir -p "$JOC_DIR"
python3 tools/pack_joc_etsi_tables.py ts_103420v010201p0.zip "$JOC_DIR/etsi.bin"
```

The offline packer verifies the archive and sole C member. The runtime checks the 4,896-byte asset SHA-256 `328db7a2580a0278e22305591101a6efab13c1ebefcbad7c7a442049b4305794` before preparing any tables. Before opening tracks, call `Engine.prepareJocAsset(bytes)`, C `fa_engine_prepare_joc_asset`, or Android `AudioEngine.prepareJocAsset`. The Engine owns the prepared data, rejects replacement with active decoders, and accepts null to disable it while idle. Direct decoder users must keep their own `tables.Asset` alive and immobile after successful `load`, call `Decoder.enableJoc(&asset)` **before** the first read, and consume `readBlock()` on success. A declined probe leaves its packet intact for ordinary FFmpeg reads. Do not alternate read APIs once decoding has started.

### Bundle in a build

The default `off` build never scans the checkout or the environment for
coefficients. Runtime injection remains available. Passing a build asset
requires a mode. Use the following only when authorized:

- **Private evaluation:** `zig build -Djoc-mode=evaluation` or
  `gradlew buildAndroidNative "-Pjoc.mode=evaluation"` uses
  `.local-assets/joc/etsi.bin` in this checkout. To override, pass
  `-Djoc-asset=/absolute/path/etsi.bin` (Zig) or
  `"-Pjoc.asset=/absolute/path/etsi.bin"` (Gradle). Evaluation also accepts
  `FA_JOC_ASSET` or `joc.asset` in local.properties as fallbacks.
  Keep the libraries and the resulting application private. Gradle refuses
  an evaluation distribution ZIP. See the evaluation checkout's
  `.local-assets/joc/NOTICE.md`.
- **Distribution with separately established redistribution rights:**
  use `-Djoc-mode=distribution -Djoc-asset=/absolute/path/etsi.bin` or
  `gradlew packageAudioDistribution "-Pjoc.mode=distribution" "-Pjoc.asset=/absolute/path/etsi.bin"`.
  The Gradle path must be outside the private asset directory. No evaluation
  fallback is permitted. This declaration records a build decision, not
  a license. Satisfy any additional notice and distribution terms separately.

Gradle records the mode and, if embedded, the standard revision and packed
digest in `assets/licenses/openjoc/joc.properties`. Never persist authorization
flags in global Gradle properties. Rebuild native outputs with no flags before
assembling a normal host APK: a host reusing prebuilt libraries does not run
the foundation.audio distribution guard.

The native build rejects invalid data. Engine creation prepares the built-in
asset before starting its worker; users of that binary do not import anything
or need a network request. Without a build input, existing runtime injection is
still available; otherwise JOC falls back to base PCM. Explicitly clearing the
asset disables it for that Engine instance, including for bundled builds.
Bundling does not extend the supported carrier or profiles.

## Admission and lifetime

- `carrier.zig` validates a single independent ID-0 48 kHz 6-block 5.1 E-AC-3 frame per packet, bsid 16, CRC2, no optional compression, mix or info BSI, two addbsi bytes (01 and the total population), and same-group normative JOC and OAMD in the declared auxiliary field. No skip-field carry, dependent substreams, or search for magic bytes in audio. The independent header, CRC, packet/AVFrame timestamp and native FLTP channel layout must still be valid for compatible 5.1 bed fallback. EMDF protection bytes are opaque, not an authentication check.
- `matrix.zig` and `reconstruction.zig` implement entropy decoding, coefficient timing and the 64-band reconstruction. Only Table 47 index 0, 1 or 15 full-band coarse full-matrix rows with one steep update at slot 1, unity clip gain and no extensions enter the scene path. Other coefficient modes are diagnostic, not a claim of support. `ffmpeg_bridge.zig` uses native FFmpeg PCM with target-level adjustment, DRC and heavy compression disabled on a **dedicated** decode context. It validates speaker identities rather than guessing from count. No access to FFmpeg-private transform coefficients is needed for this subset.
- `oamd.zig` retains raw room coordinates, gain, priority, size and timing. Admission requires version 0, one dynamic-only element with leading active 0 dB Base LFE followed by exactly one dynamic entry per row, all active, one immediate update at the AU origin, and isotropic size. Unsupported render semantics, undefined center directions and population mismatches are rejected. Only on a proven same-AU match does row `j` map to carrier-local decoded OAMD index `j+1`. Objects use front/left/up axes `(1-2y, 1-2x, z)` and linear amplitude gain.
- `backend.zig` runs on the decoder worker, not the audio callback. Two per-track slots assemble the 959 usable samples from one AU and 577 delayed samples from the next. A terminal zero-input QMF drain supplies the last 577 samples without extending media duration. Base LFE and metadata remain at their media times. Sequence gaps drain the previous history and reset reconstruction. Seek clears codec/filter state, reconstructs pre-roll and trims the first returned block. Raw E-AC-3 without a seek table uses origin replay, potentially slow for long tracks. No packet or AVFrame storage escapes; native blocks are borrowed only until the next read/seek/close and the scene queue copies them before publication.
- The fixed named bed order is FL FR FC LFE SL SR. With JOC only the Base LFE channel is populated. If a later intact, same-format packet lacks supported scene metadata, the pending JOC tail drains first. The dedicated FFmpeg context then supplies the **actual six-channel bed**, zero object planes, for the rest of that sequence. CRC corruption, incompatible PCM, missing/invalid clocks, skip-samples edits and unsupported carrier topology are explicit errors, not silent frame substitution. No asset or unsupported initial profile retains the normal PCM path. The live route currently requires 48 kHz.

## Reproducible differential check

An external [OpenJOC 0.22.1](https://github.com/chyinan/OpenJOC/releases/tag/v0.22.1) CLI is used only as a test oracle; it is not linked, invoked by Bell, or required to build. Prepare the asset as above and run from the foundation-audio root with FFmpeg's E-AC-3 encoder and the reference CLI on PATH:

```sh
python3 tools/make_joc_synthetic_fixture.py "$JOC_DIR/etsi.bin" "$JOC_DIR/test1.ec3" \
  --motion "$JOC_DIR/motion.ec3" --base "$JOC_DIR/synthetic-base.ec3" --mixed "$JOC_DIR/mixed.ec3" --prefix "$JOC_DIR/prefix.ec3"
python3 tools/make_joc_synthetic_fixture.py "$JOC_DIR/etsi.bin" "$JOC_DIR/test15.ec3" --rows 15
for rows in 1 15; do
  openjoc decode "$JOC_DIR/test$rows.ec3" --internal-base --validation-profile etsi-strict \
    --drc disabled --output-format f64 -o "$JOC_DIR/oracle$rows"
done
openjoc decode "$JOC_DIR/motion.ec3" --internal-base --validation-profile etsi-strict \
  --drc disabled --output-format f64 -o "$JOC_DIR/motion_oracle"
FA_JOC_CONFORMANCE_DIR="$JOC_DIR" zig build integration -Dffmpeg="$FFMPEG_DIR" --summary all
```

These are synthetic, real-encoded 5.1(side) carriers, **not independently authored commercial bitstreams**. The oracle reported normative compliance, positive LFE and dynamic binding for both populations. For seven 1,536-frame packets per stream the tests compare all overlapping samples of each row after the 577-sample shift and all LFE samples against the independent internal-base reference (relative RMS error below 1e-4 and maximum absolute error below 2e-4). The diagnostic WAV omits the flushed tail; a separate prefix-vs-midstream test checks draining and subsequent exact core PCM. A separate moving-object stream compares every sample timestamp, decoded object ID, three-axis position, gain and uniform size to the oracle JSON timeline. Tests also cover first-packet preservation, a 100 ms seek, EOF, idle-only asset replacement, and headless scheduled playback. Missing fixtures skip these integration tests. No commercial-media conformance, listening, device or performance claim is implied.

### Real-stream negative test: Apple developer HLS

The public [Apple advanced Dolby Vision / Atmos HLS example](https://developer.apple.com/streaming/examples/advanced-stream-dv-atmos.html) has an English 16/JOC, 768 kbit/s rendition. To repeat the optional check where permitted, use its first clear audio initialization section plus the first media segment, remux just the E-AC-3 elementary stream without re-encoding, and save it as `$JOC_DIR/apple.ec3`. Only the exact 5.984 s extract (SHA-256 `1c160d80a40f0fb4c65473c8275b230958c7965ed2a4666de82e30b4edb80069`) is the tested vector. The build neither downloads nor distributes any of that media.

On this extract OpenJOC 0.22.1 reports 187 independent AUs, 15 dynamic rows plus Base LFE, all 187 EMDF carriers in audio-block skip fields and none in frame-end auxiliary data. It requires its observed-vendor profile (absent codec data, unaligned OAMD); the events also use 1,536-sample ramps. The pinned FFmpeg `libavcodec/ac3dec.c` reads the block skip length then discards the field, with no public AVFrame payload carrying its verified boundaries. Scanning coded audio for an EMDF sync pattern is not a safe substitute for traversing the audio blocks. The native scene probe therefore **must decline** this stream. The test compares every interleaved sample byte against unprobed FFmpeg 5.1(side) playback in the same build: 187 × 1,536 = 287,232 media frames, identical from the first packet through EOF, all six lanes non-silent and finite. This verifies fallback only, not vendor-profile spatial reconstruction.

## Sources and licensing

Independent Zig implementation referencing ETSI TS 102 366 Annex H, ETSI TS 103 420 §§5–7 and Annex A.1, and [OpenJOC at 366fc10](https://github.com/chyinan/OpenJOC/tree/366fc10a744cb4244b66611d295758832ec3fa19), particularly its E-AC-3, EMDF, OAMD, scene binding, JOC and QMF logic. OpenJOC contributors' source is [Apache-2.0](https://github.com/chyinan/OpenJOC/blob/366fc10a744cb4244b66611d295758832ec3fa19/LICENSE); a license copy is included alongside this file. No OpenJOC executable, third-party HRTF data, commercial media or ETSI tables are included in the source tree. Source licensing is not a grant of external data redistribution rights or codec patent clearance.

## Observed 5.X + Phase Signaling block-skip profile

The repository's FFmpeg working tree (libavcodec/ac3dec.c) reports the decoder-traversed bit ranges as frame metadata. No
new FFmpeg symbols are required, and unmodified FFmpeg retains PCM fallback.
Foundation requires a complete single independent 48 kHz 5.1 AU with valid
CRC, same-frame addbsi, safely bounded skip fragments and no competing AUX
scene. There is no coded-frame signature scan.

With a verified Annex asset, the compatible receiver admits a specifically
validated shape: downmix index 3, 15 dynamic rows plus a decoded Base LFE,
an ordinary OAMD element with one zero-offset 1,536-sample ramp, and either
the legacy one-byte vendor marker or default/disabled trim flags without
explicit speaker gain or balance adjustments. A centre point keeps radius
zero and uses a symmetric forward HRIR. The object renderer retains the
normalized room radius through interpolation and scales the early send only. It preserves original
carrier-local ordinal IDs, target geometry, gain and cross-AU ramp endpoints.
The marker is unresolved and is not applied (the OpenJOC oracle likewise
exports no trim events for this stream). The observed matrix timing is
separate from ETSI AUX timing. This implements the tested OpenJOC-equivalent
reconstruction path, not generic phase or trim effects or Dolby renderer
equivalence. Other or unverified layouts continue on the existing PCM path.

Local media is never downloaded or packaged. To repeat the PS5 tests, provide
`$FA_JOC_CONFORMANCE_DIR/ps5.mp4` containing the authorized 32–50.048 s
excerpt remuxed without re-encoding, and `ps5-short.mp4` containing the first
63 identical AUs. Decode the corresponding short raw E-AC-3 with the patched
pinned FFmpeg, disable DRC/heavy compression/target level, and save its
FL FR FC SL SR (no LFE) as a float WAV. Use OpenJOC 0.22.1
`decode --downmix` with that WAV, `--validation-profile observed-vendor-compat
--output-format f64`, to generate `ps5_oracle`. The LFE WAV comes from a
separate OpenJOC `decode --internal-base --drc disabled` run on the same AUs.
Enable `FA_EXPECT_JOC_SKIP_FIELDS=1` and run `zig build integration` with
that patched FFmpeg. Without the marker the optional test verifies the
original decoder's byte-identical PCM fallback; the base build needs none
of the local media, oracle, or ETSI data.
