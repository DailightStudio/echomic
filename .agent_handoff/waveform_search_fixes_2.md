# Waveform search fixes 2 (review of a39d6d9: ship; these are cost/closeness items). Lines at a39d6d9.
Reviewer artifacts: .scratch/review-sf1/ (sweep30k.txt, out.sim.txt, src/SampleIndexPropertyTest.kt with session() sim and -Dtrace=, bench/Bench.kt).

1. Repeated astray (SampleIndex.kt:133 dropUsed, 263-279; MrTransport.kt:480): an unread copy past the target is never read
   by the redo, so the same seek rebuilds the same strong anchor and goes astray again (seed 682: 8 of 30 resumes; 2342: 6).
   Keep a per-index memory of seek times/runs known to land on a copy; clear it only when the index is cut back or grows
   past the copy. Add the session sim (index grows, redo from 0 after astray) as a test: astray repeats per shape <= 1.
2. refresh() cost (242-260): 8-16 ms per refresh with 64 anchors at MAX_SAMPLES. Scan only the part added since softSize
   ([softSize-RUN+1, size-RUN]). Test equality with the full scan on random growth.
3. Probes wasted on the same landing (282-410, used() at 361; SAME_US=10 ms vs one VBRI step ~0.5 s): seed 370 spends 32
   probes on 5 distinct samples; seeds 8618/8628 narrow an uninformative edge to one sample and never probe the gap holding
   the checkpoint. Treat a probe landing on hashes already read (an anchor or silent probe) as the same landing and bisect
   toward the target instead. Then narrow or remove the steps exemption; run 30k seeds and report P5 outside the exempt
   classes (was 14 per 30k; list in sweep30k.txt). Keep 0 soundness failures and probes <= 32, cursor <= 1024.
4. Provisional samples (142-155): after a checkpoint that is really an unread copy whose original ends at the end of the
   index, fed appends wrong-place samples that can never be caught (seed 65). Mark samples appended while checked == false as
   provisional; they must not back a strong anchor until a read from 0 confirms them. Test with seed 65's shape.
5. Test gap (SampleIndexPropertyTest.kt:403): also forbid aliasing once a past anchor exists below the landing, as asked in
   fixes 1.
New tests fail at a39d6d9 where applicable.
