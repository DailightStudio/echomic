# Waveform search fixes 12: a witness for files that are seeked before their length is known

The owner wants every known defect fixed (12-23). This is the last known way to hear the wrong part: F2 in
`waveform_search_fixes_6_plan.md` (:140, "Open decision" :447). Runs after the three UI deliveries of `ui_caption_hold_plan.md`.

- **What happens.** A source seeked with the extractor before its length is known has no witness, so the old provisional path
  applies. Six shapes of 60000 (seeds 26098, 39198, 39949, 50371, 52736, 57677) and 29 of the 15000 long copies then
  play the wrong part, in some for 39 to 60 s, until `MrTransport.endsShort` redoes the file at its end.
- **Change.** At the first plain seek leave the first extractor where it is, in order at the index end, as the witness, and seek a
  second one for the decoder. Never more than three open. Where the second cannot be opened, today's path stays.
- **Check first.** Read `MrTransport.kt:374` and `PcmDecoder` and write down when this path is taken for a real MR file and what
  the witness then has to read to reach the seek target (it reads forward itself: how long is that for a 4 minute MP3, and
  on which thread). If playback after a seek would wait for that read, stop and report with the numbers; do not ship it.
- **Tests first.** The six seeds and the 29 long copies played through this path: wrong part before, none after. Lifecycle: no double
  release, no leak on close during the first seek, at most three open.
- If no real path is left without a witness (only a failed open), say so and list what stays.

Accept: `:app:testDebugUnitTest` green; both 60000-seed halves and longSeeds=15000 with unsound 0 in the witness mode and the counts
of fixes 11 not worse. Append a "Results" section here.

## Decision after the measurement (12-23)

The design above (leave the witness, seek a second extractor, compare on the way) is dropped: once the length is known,
the seek would wait for up to the whole gap in extra witness reads (4 min MP3, JVM sample counts: 4095 extra reads for a
target at 120 s, 8651 at 239 s; about 38.3 samples per second of audio, on `mr-decode`).

Build the **takeover** instead: when the target is past the index end, the decoder reads on with the witness itself.

| Option | Unsound of 60000 shapes | Unsound of 15000 long copies | Extra reads during the seek |
|---|---|---|---|
| Before | 6 | 27 (29 in the fixes 6 count) | none |
| Compare on the way | 0 | 0 | up to the whole gap |
| Takeover | 0 | 0 | none when the target is past the index end |

Harness prototype of `SampleIndex` only; the wiring still has to be written and tested. The first plain seek opens one more
`MediaExtractor` (the first decode seek pays this today); its time on a device is not measured, so it is a device check.

## Results (b960320, 12-23)
246 JVM tests green (233 before). Pairs are seeds 1-30000 / 30001-60000.

| Check | Before | After |
|---|---|---|
| seek before the length is known: unsound shapes | 6 in total | 0 |
| long copies, same seek: unsound (15000 / 1500) | 29 / 5 | 0 / 0 |
| session, short play: wrong place, undetected | 334 / 368 | 72 / 72 |
| session, short play: astray (detected, redone) | 594 / 611 | 676 / 652 |
| session reading to the target: wrong place, undetected | 19 / 28 | 18 / 21 |
| session reading to the target: astray | 559 / 579 | 479 / 475 |

The "reading to the target" variant is not committed. The remaining undetected counts are not explained yet; the review of b960320 was asked to.
Not run on a device: PcmDecoder itself, and the time to open the second extractor on the first early seek.
