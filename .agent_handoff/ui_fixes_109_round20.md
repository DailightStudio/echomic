# UI fixes 1.0.9 — round 20 (review of b2d2738; verdict: not yet). Lines at b2d2738, lib/home_screen.dart.
Reviewer tests: .scratch/review-ui19/r19_attack_test.dart (A1, A2, A3, A5 fail; A4 passes) — reuse them.

1. (High) Lost-take notice hidden/replaced inside a settle window just returns (1112-1116): nothing owes the release and
   nothing watches the replacing snackbar. A1 (trial timer lapse 100 ms after a Stop tap) and A5 (the Stop tap's own
   lapse notice) leave captions none forever after the lapse notice is swiped. Never drop it: mark owed and settle at
   the next moment outside any tap (owed settles already exist), so a tap-caused replace settles after its window.
2. (Medium) Pointer-up settle on a disabled Record (1025-1033 with 2943-2948): onTap null so _markTap never runs and the
   release fires on lift; buttons jump 39 dp. Treat a pointer down on a take button (enabled or not) as a tap: mark the
   tap on pointer-up over Start/Stop or Record regardless of onTap, or don't settle for pointers that went down there.
3. (Medium) _settleOwedRelease after every record event (334-335) settles at the tap's own take end (byTap). Settle at a
   take end only when !byTap; otherwise leave the debt for the next non-tap moment (settle timer / next event).
4. (Low) round-17 sweep: keep the share mock, and add one sweep variant where the share fails and the test waits for its
   notice deterministically.
A1, A2, A3, A5 fail at b2d2738 and pass now; all sweeps max move 0.
