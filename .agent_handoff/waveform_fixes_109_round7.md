# Waveform / length fixes 1.0.9 — round 7 (review of 4da974c; reviewer verdict: shippable)

## 1. Seek-by-decoding: silent for the whole skip and restarts from 0 too often (Medium)
MrTransport.kt:394, :408-417, :444-449. Rewind test `counted > want` compares the decoder position (play +
read-ahead up to 2.97 s), so short forward seeks also restart from 0. 10-min file 0.5 s off: seek 9:00 reads
539 s; +1 s nudge rereads 543 s; -5 s rereads 538 s; ring empty (silence) the whole time.
Fix: checkpoints. While decoding (any decode, incl. the normal play pump and the skip), record every ~5 s a pair
(decoded frame count, extractor sample time in the container timeline). A seek-by-decoding resumes from the
nearest checkpoint <= target (extractor seekTo(sampleTime, SEEK_TO_CLOSEST_SYNC/PREVIOUS_SYNC); MP3 frames are
all sync — verify the landing by the sample time the extractor reports and fall back to 0 if it disagrees), then
skips the remainder. Checkpoints belong to the loaded source; cleared on load/unload. Bound memory (10 h at 5 s =
7200 pairs is fine; cap anyway). Tests (fake with the linear map): the three sequences above read < 6 s each after
a first pass; landing exact.

## 2. "Ended" exemption skips a queued seek (Low)
MrTransport.kt:317. Track "a seek was issued since the end" in the transport instead of reading native ENDED.
Test: 52/26 first load, song ends, seek 20 s, mrDuration arrives before an audio block -> re-seek happens; next
play lands at 20 s of audio.

## 3. iOS AudioChunk .failed branch untested (Low)
AudioEnginePlugin.swift:1938-1958: `audioAfter` reuses the handle that just threw; probe on a fresh handle.
Add an integration fixture with a corrupt middle frame (generate it in the test like the xing fixture): not stored
as the length; the 52/26 real-end case still .end.

## 4. iOS seek landing on an overstated MP3 (Low)
AudioEnginePlugin.swift:620-621. Add a simulator test that checks the AUDIO after a seek (e.g. fixture with a
distinct tone per second / marker), not only the position number. If it lands wrong, apply the Android approach.
