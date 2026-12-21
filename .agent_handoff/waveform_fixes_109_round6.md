# Waveform / length fixes 1.0.9 — round 6 (review of 50675d1)

## 1. Android seek after correction lands at the wrong place (High) — DECISION: decode-and-skip
MrTransport.kt:340-358 doSeek clamps in decoded time but calls src.seekTo(T) in the container timeline.
52/26 fixture: seek 20000 lands at 10000, position runs past the end; 58/66: seeks >58000 hit EOS, last 8 s unreachable.
Fix: when the decoded length is known and |decoded - claimed| > 300 ms, seek by decoding: call beginSeek(target)
first, then skip forward from the current decode position (restart from 0 only for backward seeks), checking
generation/queue inside the loop so a later seek/load/unload cancels it; set `counted` to the target frames.
Otherwise keep the extractor seek. Tests must assert where the AUDIO lands (fake with the linear map), not only
the beginSeek value. No scaled seek (depends on the extractor's map).

## 2. Reload forgets the decoded length (Medium)
lib/mr.dart:496-497, MrTransport.kt:298-338. Store a "decoded" flag with the length in the library/sidecar
(both platforms). On load, a decoded length is passed to the transport as authoritative (endKnown) and the card
uses it; container length only when nothing decoded is stored.

## 3. Position not re-clamped when the length shrinks (Low)
lib/mr.dart:526-533, MrTransport.kt:283-286. When the length changes and the position exceeds it, or the last
native seek was made under the old map, re-seek to the clamped position (one place, in Dart's _setLength or the
transport — pick one, not both).

## 4. Render progress jumps 0.89 -> 0.99 (Low-Med) — rule
FileEchoRender.kt:70/220/228 and Swift progress(fed:claim:cap:). If the claim is a decoded length (pass it from
FileEchoLength / complete peaks), run linear to 0.99 with no reserve. Otherwise share 0.97 then the existing log
scale to the cap. One function per platform, same rule.

## 5. Space asked for the cap refuses short clips (Low-Med)
FileEchoRender.kt:181 (+ Swift). Ask for the decoded length when known, else min(cap, claim x 1.5); the
existing write-failure -> no_space mapping covers the rest.

## 6. iOS peaks cache entries from before the fix become the permanent length (Medium)
AudioEnginePlugin.swift:1891 `version: UInt32 = 1` -> bump to 2 so entries computed with the old file.length stop are
dropped. Check the Android cache too: if any old Android entry could be truncated at the container length,
bump it as well.

## 7. iOS: deterministic mid-file decode error stored as the length (Low)
AudioEnginePlugin.swift:1836-1863 AudioChunk.next: "throws on both handles and nothing after" is .failed
unless the position >= file.length (then .end).

## 8. iOS seek past the container length blocks the decode queue (Low)
~:586-610 doSeek: mr_begin_seek first, check the generation inside the read-forward loop, report the reached
position on an early end/failure. Mirror the Android item 1 structure.

## 9. Failed sidecar write never retried (Low)
lib/mr.dart:528-532: only mark the length as written after setDuration succeeds (or retry on next set).
