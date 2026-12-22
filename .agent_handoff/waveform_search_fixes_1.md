# Waveform search redesign — fixes 1 (review of 7401bf5..40fb8d0; verdict: not yet). Lines at 40fb8d0.
Reviewer's repro scratch: .scratch/review-search/ (ZzReviewScratchTest.kt staleStrongAnchorAfterGrowth, ZzP5WideTest.kt,
mutate.sh). Turn what is useful into committed tests, then delete the folder.

1. Stale strong anchor after the index grows (SampleIndex.kt 232-248 dropSoft, 220-229 best, 184-185, 126-129):
   an anchor strong at creation stays strong after the run gets duplicated in the index (177/18000 resumes, each an
   astray + redo from 0, repeated forever). Fix: on size change re-check each strong anchor's run is still unique in
   hashes[0, size-RUN] and drop it if not; drop the anchor a resume used when astray fires.
2. Oracle weaknesses (SampleIndexPropertyTest.kt 318-328, 240-250): grow the index (read on from 0) between resumes
   and assert the run at the returned place is unique in the current index; cap the aliased count and forbid
   aliasing once a "past" anchor below exists; add a non-monotone map and a fake whose main extractor is off by one
   from the probe, asserting LOST/conflict clear the anchors. The reviewer's surviving mutations (unread=true removed,
   past() not converting, no clear on conflict :192, no clear on LOST :209, dropSoft removed, inLead removed, INF
   upper bound dropped) must each fail a test now.
3. Include `steps` maps in the closeness check P5 (test :110). Seed 370 (steps 50%, NOT_KNOWN with a checkpoint 2.43 s
   back): fix if small, otherwise exempt with a written reason and a counted ceiling.
4. Exempt class returning NOT_KNOWN (seed 432): accepted; state it in the test's exemption comment.
