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
