# Plan: real waveform for the MR card and the file echo sheet (1.0.9)

Goal: replace the thin seek slider on the MR card (em91) and the 56 dp range bar on the file echo sheet
(em96) with bars drawn from real peak data, with a played/unplayed split and a playhead. The current
slider / bar stays as the fallback while peaks load or when they fail.

Hard limits: no change to the realtime audio path (C++ engine, `MrTransport`, `MrController.kt`,
iOS `AudioEngine.swift`, the iOS MR decode queue) and no change to MR transport timing. Peaks run on
their own low-priority thread with their own decoder instance.

## Design summary

- **One new method channel** `com.dailightstudio.echomic/peaks`, implemented on Android by a new
  `PeaksPlugin` and on iOS by a `PeaksPlugin` class appended to `ios/Runner/AudioEnginePlugin.swift`
  (same file as `MrImportPlugin` / `FileEchoPlugin`, so `project.pbxproj` is not edited).
  - `peaks {path: String, count: int}`: an MR file, which must be a direct child of the MR dir
    (`filesDir/mr` on Android, `Application Support/mr` on iOS). Cached on disk.
  - `peaks {uri: String, count: int}`: the file echo pick (`content://` on Android, a `file://` temp
    copy on iOS). Never cached on disk: the pick is one-shot, and a `content://` URI has no reliable
    mtime.
  - Reply (the `runOn` convention of `MrImportPlugin.kt:209-223`: a map, errors in the map, not
    PlatformExceptions): `{peaks: Uint8List(count), durationMs: int, cached: bool}` or
    `{error: bad_args | unreadable | cancelled | timeout}`.
  - `cancel {key}` where key is the `path` or `uri` of a request -> null. The running job stops at its
    next chunk and answers `{error: cancelled}`. A queued job for the key answers the same without decoding.
- **Compute** (identical in Kotlin and Swift): decode with the existing decoder (Android `PcmDecoder`,
  iOS `AVAudioFile` chunk reads in the float processing format as `FileEchoPlugin.runRender` does). An
  accumulator takes the max-abs over all channels per block of `blockFrames` frames (starts at 256). It holds
  at most 4096 blocks. When full, it merges neighbour pairs (max) and doubles `blockFrames`. At the end it
  reduces to `count` buckets: each bucket is the max over its block range. It then normalizes to the file's
  loudest bucket and quantizes to 0..255. No audio at all gives `unreadable`. This does not depend on the
  container duration, which Android's `durationUs` may leave at 0. Memory is one decode chunk
  (4096 frames x channels floats) plus 16 KB of blocks.
- **Budgets**: 20 s wall clock per job, then `timeout`. Fallback UI stays, nothing is cached. The
  Android thread runs at `THREAD_PRIORITY_BACKGROUND`, while the MR decode thread runs at `THREAD_PRIORITY_AUDIO`
  (`MrTransport.kt:202`). The iOS queue uses QoS `.utility`, while the MR queue uses `.userInitiated`
  (`AudioEnginePlugin.swift:384`). Requests run one at a time per platform (single-thread executor / serial queue).
  Dart asks only after `mrLoad` answered ok, so the MR prebuffer is never racing the peaks decoder.
- **Disk cache** (MR only): `cacheDir/peaks/<sha1(canonical path)>.pk` on Android,
  `Library/Caches/peaks/<sha1(path)>.pk` on iOS. Binary header: magic `EMPK`, version 1, source
  size (i64), source mtime ms (i64), durationMs (i64), count (i32), then `count` bytes. A read is
  valid only if the magic, version, size, mtime and count all match, so the effective key is
  path + size + mtime, with one file per path and no orphans on re-analysis. Writes go to `.tmp` and are then
  renamed. One lock serializes write and drop. A write inside the lock is skipped if the job was cancelled or the
  source no longer exists.
- **Delete durability**: the native MR `delete` (Android `MrImportPlugin.deleteFile`, iOS
  `MrImportPlugin.deleteFile`) also drops the peaks cache file. Both Dart paths that remove an MR go
  through that native call: `MrController._deleteFile` (commit) and `_finishPendingDeletes` (a
  `mrPendingDelete` left by a killed app, `lib/mr.dart:548-563`). So a single hook per platform covers
  both. Dart additionally forgets its memory copy in `_deleteFile`.
- **Dart** `lib/waveform.dart`:
  - `PeaksClient`, a singleton with an injectable channel. It keeps an in-memory LRU of 8 entries keyed by
    path or uri, dedupes in-flight requests, and never throws: `MissingPluginException`,
    `PlatformException`, `TypeError` and error maps all give null.
  - `barsFor(Uint8List peaks, int bars)` is pure. It takes the max over each range and renormalizes to 0..1
    with a floor of 0.08 so silent parts still show a dot.
  - `WaveformPainter`.
  - `MrController` owns the peaks of the loaded song.
- **UI**: the MR card keeps its `Slider` as the gesture and semantics layer, with transparent tracks and no
  thumb, stacked over the `WaveformPainter` in the same 9 dp horizontal inset. Tap and drag seek, the
  `Semantics(label: '재생 위치', value: ...)` wrapper, 48 dp+ touch height, and the existing tests that
  find `Slider` all keep working unchanged. When peaks are null, the current slider renders exactly as
  today. File echo: `_RangeBar` draws the same painter with `progress = covered fraction`, so the free or
  premium range is lit and a playhead line sits at the cap. It falls back to the current gradient bar.

## Steps

Each step is one coder session and one commit. Run `flutter analyze` and `flutter test` for every
step. Also run `cd android && ./gradlew :app:testDebugUnitTest` for steps 1-2.

### Step 1: Kotlin peaks core plus JVM tests (no Android APIs)

New file `android/app/src/main/kotlin/com/dailightstudio/echomic/Peaks.kt` (java.io / java.security only,
so it runs in JVM tests like `FileEchoRender.kt`):
- `internal class PeakAccumulator(initialBlockFrames: Int = 256, cap: Int = 4096)`:
  - `add(buf: FloatArray, frames: Int, channels: Int)`.
  - `finish(count: Int): ByteArray?` returns null when no frame was added.
  - Merge and reduce as described in the design summary. When `blocks < count`, bucket i uses block
    `i * blocks / count`.
- `internal class PeaksJob { fun cancel(); val isCancelled }`, using an AtomicBoolean as `FileEchoJob` does
  (`FileEchoRender.kt:37-45`).
- `internal object PeaksCompute { fun run(openSource: () -> PcmSource, count: Int, job: PeaksJob, budgetMs: Long = 20_000, now: () -> Long = System::currentTimeMillis): PeaksOutcome }`.
  - It reads chunks of `4096 * channels` with `PcmSource.read` (interface at `PcmDecoder.kt:13-24`).
  - It checks `job.isCancelled` and the budget before each chunk.
  - It always closes the source.
  - `IOException` or any other exception gives `unreadable`.
  - `durationMs` comes from frames read / sampleRate.
  - `PeaksOutcome(code: String?, peaks: ByteArray?, durationMs: Long)`.
- `internal object PeaksCache`:
  - `file(dir: File, path: String): File` (sha1 hex of the canonical path).
  - `@Synchronized read(dir, src: File, count): Pair<ByteArray, Long>?`.
  - `@Synchronized write(dir, src: File, peaks, durationMs, job): Boolean`. It skips when
    `job.isCancelled || !src.exists()` and writes to tmp, then renames.
  - `@Synchronized drop(dir, path)`.

New test `android/app/src/test/kotlin/com/dailightstudio/echomic/PeaksTest.kt` (JUnit 4 and `TemporaryFolder`
as in `FileEchoRenderTest.kt:1-22`; copy its `FakeSource` pattern from lines 24-45). Tests:
1. A spike at a known frame of a 10.6 M frame stereo source lands in the expected bucket of 160. After merges,
   `blockFrames` is a power of two and there are at most 4096 blocks.
2. A source shorter than `count` blocks gives `count` bytes with no exception, and the loudest bucket is 255.
3. A source with no frames gives `unreadable`.
4. Cancel from `onRead` after N chunks gives `cancelled`, and the source is closed.
5. A fake clock past the budget gives `timeout`.
6. A throwing source gives `unreadable`, and the source is closed.
7. A cache round trip works. Changing the source size or mtime (`setLastModified`) makes `read` return null.
   A count mismatch also returns null.
8. `write` after the source was deleted, or after cancel, writes nothing.
9. `drop` removes the file.

Commit: `feat(android): peaks accumulator, compute and cache (JVM tested)`.

### Step 2: Android `PeaksPlugin` and the delete hook

- New `android/app/src/main/kotlin/com/dailightstudio/echomic/PeaksPlugin.kt`:
  - `FlutterPlugin` plus `MethodCallHandler` on `com.dailightstudio.echomic/peaks`.
  - One single-thread executor. Each task first calls
    `android.os.Process.setThreadPriority(THREAD_PRIORITY_BACKGROUND)` in try/catch (pattern: `MrTransport.kt:200-205`).
  - It keeps `ConcurrentHashMap<String, PeaksJob>` keyed by path or uri.
  - Replies go to the main thread via `Handler(Looper.getMainLooper())` as `MrImportPlugin.runOn` does
    (`MrImportPlugin.kt:209-223`).
  - `path`: canonical file must have `parentFile == File(filesDir, "mr").canonicalFile`, else `bad_args`
    (same rule as `MrImportPlugin.kt:629-635`). Try `PeaksCache.read` first (`cached: true`), else
    `PeaksCompute.run({ PcmDecoder(path) }, ...)` then `PeaksCache.write`.
  - `uri`: scheme must be `content`, then `PcmDecoder(appContext, Uri.parse(uri))` with no cache.
  - Clamp `count` to 16..512.
  - Log `Log.d(TAG, "peaks ${ms} ms cached=$c")` per job. This is the device measurement for the budget.
  - `onDetachedFromEngine`: cancel every job, then `shutdownNow` the executor.
- `MainActivity.kt:11`: after `flutterEngine.plugins.add(FileEchoPlugin())`, add
  `flutterEngine.plugins.add(PeaksPlugin())`.
- `MrImportPlugin.kt:629-635`, current code:
  ```kotlin
  private fun deleteFile(path: String): Boolean {
      val f = File(path).canonicalFile
      val dir = mrDir().canonicalFile
      if (f.parentFile != dir || !isMedia(f)) return false
      File(dir, f.nameWithoutExtension + ".json").delete()
      return f.delete()
  }
  ```
  After the guard, add `PeaksCache.drop(File(appContext.cacheDir, "peaks"), f.path)`. Expose the dir as
  `PeaksCache.dir(context)` in a small Android-side helper in `PeaksPlugin.kt` so both files use one definition.
  The canonical path must be the same string the plugin hashes: hash `File(path).canonicalPath` in both places.
- No change to `MrController.kt`, `MrTransport.kt`, `FileEchoPlugin.kt` or `PcmDecoder.kt`.

Commit: `feat(android): peaks channel, cache dropped with the MR file`.

### Step 3: iOS `PeaksPlugin`, delete hook and simulator tests

- Append to `ios/Runner/AudioEnginePlugin.swift` after the last `}` (line 1590):
  - `final class PeaksPlugin` with `static func register(with:)` as `FileEchoPlugin` does
    (`AudioEnginePlugin.swift:1297`), `DispatchQueue(label: "peaks", qos: .utility)`, and an
    NSLock-guarded `[String: PeaksJob]`. Replies go through `DispatchQueue.main.async`.
  - A Swift `PeakAccumulator` and the compute loop mirroring step 1. Open with
    `AVAudioFile(forReading:commonFormat: .pcmFormatFloat32, interleaved: true)` and read 4096-frame chunks
    with `buffer.floatChannelData?[0]` (interleaved), as `runRender` does (`AudioEnginePlugin.swift:1423-1465`).
  - `path` must satisfy the parent check of `MrImportPlugin.deleteFile` (`1142-1146`) against `MrImportPlugin.mrDir()`.
  - `uri` goes through the same rules as `FileEchoPlugin.fileURL` (`1522-1526`); that helper is private, so
    copy or widen it. Wrap the read in `startAccessingSecurityScopedResource` as at `1413`. Do not
    delete the picked copy: `discardPicked` / render own it.
  - Peaks cache: `PeaksCache` with static `dir()` (`.cachesDirectory/peaks`, created on demand) and
    `read`, `write` and `drop` under a static NSLock. Size and mtime come from
    `resourceValues([.fileSizeKey, .contentModificationDateKey])`. Use sha1 via `CommonCrypto`
    `CC_SHA1` (add `import CommonCrypto` at the top of the file). Alternatively, a stable FNV-1a 64 hex of
    the path is acceptable if `CommonCrypto` is unwanted; either way, Swift and the drop call must use the same function.
  - `NSLog("peaks %d ms cached=%d", ...)`.
- `ios/Runner/SceneDelegate.swift:22-24`: after the `FileEchoPlugin` registrar block, add the same block for
  `"PeaksPlugin"` / `PeaksPlugin.register(with:)`.
- `AudioEnginePlugin.swift:1142-1150` (`MrImportPlugin.deleteFile`): after the guard at 1145-1146, add
  `PeaksCache.drop(path: f.path)`. Use the same path string the plugin hashes, i.e.
  `resolvingSymlinksInPath().path` in both places.
- `integration_test/ios_native_test.dart`: add `group('peaks', ...)` before the closing `}` at line 514.
  Call the channel directly (`MethodChannel('com.dailightstudio.echomic/peaks')`), as the MR group does with `audio` (`282`):
  1. Build a 240 s, 44.1 kHz stereo WAV in `_mrDir` with `wavHeader` from `wav_util.dart`: 120 s of silence,
     then 120 s of a sine. Request `count: 160`. Expect 160 bytes, buckets 0-70 all lower than buckets 90-159, and
     `durationMs` within 50 ms of 240000. Print `RESULT peaks cold <ms>`.
  2. Repeat the request and expect `cached == true`. Print `RESULT peaks warm <ms>`.
  3. Call `mr_import` `delete {file}`. Then expect no `*.pk` left in `$_container/Library/Caches/peaks`.
  4. Make a path outside `mr/`, then call `peaks`. Expect `{error: bad_args}`.
  5. Start a request on a fresh 240 s file and immediately call `cancel {key: path}`. Expect `{error: cancelled}`,
     or a valid result if it already finished. Accept both and print which one happened.
  6. With `_m4aFixture` set, request `uri: Uri.file(fixture)` and expect a non-null result. Print `RESULT peaks m4a <ms>`.
- iOS verification: the `ios-sim-test.yml` workflow (`flutter test integration_test -d $SIM_UDID`)
  runs this group. The `RESULT peaks cold` line gives the measured cost on the runner for a 240 s WAV, and
  `RESULT peaks m4a` gives the AAC path on the 3 s fixture. No local macOS step is needed.

Commit: `feat(ios): peaks channel, cache dropped with the MR file, sim tests`.

### Step 4: Dart client, bucketing and MrController wiring

- New `lib/waveform.dart`:
  - `const int kPeakCount = 160;`
  - `class Peaks { final Uint8List values; final int durationMs; }`
  - `class PeaksClient { PeaksClient({MethodChannel? channel}); static final instance = PeaksClient(); Future<Peaks?> forFile(String path); Future<Peaks?> forUri(String uri); Future<void> cancel(String key); void forget(String key); }`.
    It uses an 8-entry LRU (`LinkedHashMap`) and an in-flight `Map<String, Future<Peaks?>>`. `cancel`
    removes the in-flight entry and calls native `cancel`. A null result is not cached.
  - `List<double> barsFor(Uint8List peaks, int bars)` with the rules from the design summary. `bars <= 0`
    or empty peaks give an empty list.
- `lib/mr.dart`:
  - Constructor at `259-262`, current code:
    `MrController({MrLibrary? library, MrPlayer? player, MrImport? importer})`. Add
    `PeaksClient? peaks` and `_peaks = peaks ?? PeaksClient.instance`. Add the field
    `Uint8List? peaks;` next to `loaded` (line 272).
  - `_load` (`439-463`): at the start, if `loaded != null && loaded!.file != item.file`, call
    `_peaks.cancel(loaded!.file)` and set `peaks = null`. After `await library.touch(item.file);` (457),
    call `unawaited(_fetchPeaks(item))`. `_fetchPeaks` awaits `_peaks.forFile(item.file)` and sets `peaks`
    plus `notifyListeners()` only if `identical(loaded, item)` and not `_disposed`.
  - `_clearLoaded` (`423-428`): before `loaded = null`, add
    `final l = loaded; if (l != null) unawaited(_peaks.cancel(l.file)); peaks = null;`.
  - `_deleteFile` (`581-585`): add `_peaks.forget(item.file);`. The native delete drops the disk cache.
  - `dispose` (`339-343`): cancel the loaded file's peaks.
- Tests:
  - New `test/waveform_test.dart`:
    - `barsFor` cases: downsample keeps the max, upsample repeats, renormalizes to 1.0, floor 0.08, empty input.
    - `PeaksClient` with a mocked channel: a second call is served from memory (one native call), concurrent
      calls dedupe, `forget` forces a new call, an error map gives null and is not cached,
      `MissingPluginException` gives null, and `cancel` sends `{key}`.
  - `test/mr_test.dart`: add a mock for the peaks channel and these cases:
    - After a load, `c.peaks` is set.
    - After `close`, it is null and a `cancel` with the file path was sent.
    - A late reply for an unloaded song is ignored.
    - Commit-deleting an item calls `forget` (a following `forFile` hits native again).
    - Existing tests need no change, because an unmocked channel gives null.

Commit: `feat(mr): peaks client with memory cache, loaded MR keeps its peaks`.

### Step 5: MR card waveform

- `lib/waveform.dart`: add `class WaveformPainter extends CustomPainter`.
  - Parameters: `peaks`, `progress` (0..1), `played` gradient colours, `unplayed`, `playhead`,
    `barWidth = 3`, `gap = 2`.
  - Bar count is `((w + gap) / (barWidth + gap)).floor()`. Each bar is a rounded vertical line centred on the
    middle, with height `h * barsFor(...)[i]`.
  - Played bars (centre x <= progress * w) get a `LinearGradient(kNeonGradient)` shader over the played span.
    Unplayed bars get `unplayed`.
  - Draw a 2 dp playhead line, full height, at `progress * w`.
  - `shouldRepaint` compares peaks identity, progress and colours.
- `lib/mr_card.dart:215-240`, current code: `Semantics(label: '재생 위치', value: ..., child: SizedBox(height: 48, child: SliderTheme(data: ...trackHeight: 4, child: Slider(... padding: EdgeInsets.symmetric(horizontal: 9) ...))))`.
  Change it to keep the same `Semantics` wrapper around
  `SizedBox(height: 56, child: Stack(children: [ if (_c.peaks != null) Positioned.fill(child: ExcludeSemantics(child: Padding(padding: EdgeInsets.symmetric(horizontal: 9), child: CustomPaint(painter: WaveformPainter(peaks: _c.peaks!, progress: pos / max, unplayed: kTrackOff, playhead: Colors.white, ...))))), Positioned.fill(child: SliderTheme(...)) ]))`.
  - When peaks exist, the `SliderThemeData` uses `activeTrackColor: Colors.transparent`,
    `inactiveTrackColor: Colors.transparent`, `thumbShape: SliderComponentShape.noThumb`,
    `overlayShape: SliderComponentShape.noOverlay`, and `trackHeight: 56`, so a tap anywhere in the height
    seeks. Otherwise it stays as today (`trackHeight: 4`).
  - The Slider args (value, onChanged, onChangeEnd, drag bookkeeping) stay untouched.
  - `kTrackOff` / `kNeonGradient` come from `ui_colors.dart`, already imported by `home_screen.dart:32`.
    Add `import 'waveform.dart';` to `lib/home_screen.dart` (imports 12-33; `mr_card.dart` is `part of` it).
- Tests in `test/mr_test.dart`, using the peaks mock from step 4:
  - With peaks, a `CustomPaint` with a `WaveformPainter` is shown, and one `Slider` remains.
    `find.bySemanticsLabel('재생 위치')` finds it, and its height is >= 48.
  - Tap at 75% of the waveform width calls `mrSeek` with about 75% of the duration.
  - While peaks are pending (a Completer that is never completed), no `WaveformPainter` is present and the
    plain slider shows.
  - With an error reply, the slider stays.
  - The existing `a seek drag does not outlive its song` test still passes unchanged.
  - In `test/waveform_test.dart`, a painter golden is not required. Instead, unit-test `shouldRepaint`, and use
    a `PictureRecorder` smoke paint at 300x56 with no exception.

Commit: `feat(ui): MR card waveform with playhead, slider fallback`.

### Step 6: file echo sheet waveform

- `lib/file_echo.dart`:
  - `FileEchoSheet` (`343-359`): add optional `this.uri` and `this.peaks` (`PeaksClient?`).
  - In `_FileEchoSheetState` (`361`), add `Uint8List? _peaks`. `initState` calls
    `(widget.peaks ?? PeaksClient.instance).forUri(uri)` when `uri != null`, then `setState` if mounted.
    `dispose` calls `cancel(uri)`.
  - `addEchoToFile` builder at `213-218`, current code:
    `FileEchoSheet(name: picked.name, durationMs: picked.durationMs, presets: presets, selected: selected)`.
    Add `uri: picked.uri`.
  - `_RangeBar` (`522-552`): add `final Uint8List? peaks`. When non-null, keep `ExcludeSemantics` and
    `ClipRRect(12)` / height 56, but draw a `ColoredBox(kTrackOff @ 0.35)` background, a
    `FractionallySizedBox(widthFactor: fraction)` tint with `kNeonA @ 0.18` (em96 highlighted range), and
    `CustomPaint(WaveformPainter(peaks, progress: fraction, unplayed: kTrackOff, playhead: Colors.white))`
    with 8 dp horizontal padding. When null, render the current code unchanged.
  - Call site `439`: `_RangeBar(fraction: _covered(dur, max), peaks: _peaks)`. If `dur == null` but peaks
    arrived with `durationMs > 0`, keep the current behaviour: the bar shows only when `dur != null`.
  - Add `import 'waveform.dart';`.
- Tests in `test/file_echo_test.dart`:
  - Pump `FileEchoSheet(uri: 'content://x', peaks: fakeClient, durationMs: 204000, ...)`. A
    `WaveformPainter` appears with `progress` about `60000/204000` for a free user, and about 1.0 for premium
    (600 s >= 204 s).
  - Without `uri`, there is no painter and the gradient bar shows.
  - Closing the sheet sends `cancel {key: 'content://x'}`.
  - The existing `addEchoToFile` flow tests still pass. The peaks channel is unmocked there, so the result is
    null and the bar shows.

Commit: `feat(ui): file echo sheet waveform with the free range lit`.

## Decode cost per 4-minute song (estimate, not measured in this repo)

A 240 s, 44.1 kHz stereo file is 10.6 M frames and 21.2 M samples: about 10,300 AAC frames or about 9,200 MP3 frames.

- **Decode**: software AAC and MP3 decoders usually run at roughly 50-100x realtime on a low-end ARM core
  (Cortex-A53/A55) and 200-400x on recent big cores or Apple silicon. That gives about **2.5-5 s on a low-end
  Android phone and about 0.6-1.2 s on a recent phone**, on one background core, once per song.
- **Conversion and max-abs**: `PcmDecoder.read` converts per sample through `ByteBuffer.getShort` or
  `getFloat`. At roughly 3-10 ns per sample under ART, 21 M samples is about 0.1-0.2 s.
- **Memory**: one 4096-frame chunk (32 KB stereo float), the 16 KB block array and MediaCodec's own
  buffers. Disk: 160 B plus a 36 B header per song.
- **Repeat loads**: one small file read, well under 10 ms.

The basis is general codec throughput figures, not a measurement here. `.agent_handoff` has no recorded decode
timings for `PcmDecoder` or the file echo render. The 20 s budget leaves about 4x headroom over the low-end
estimate. Steps 2 and 3 add the real measurements: the Android `Log.d` per job, and `RESULT peaks cold/warm/m4a`
in the iOS simulator CI log.
