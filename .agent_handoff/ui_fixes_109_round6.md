# UI fixes round 6 (re-review of dd36a1f, 12-22)

Goal: the Start/Stop/record button never moves under the thumb across Start, Stop, saved-card show/dismiss, at any text scale.

1. [Med, pre-existing] PinnedPlan.ladder/_FirstFit: idle pins with plan 0 (uncapped), live only with 1.3 cap -> Start->Stop moves button 108-171dp at 3.1x (S23, 360x640, SE, 411x914). Use the same deck scale in idle and live (deck capped <=1.3 in both, or choose the idle plan as the one live would also fit).
2. [Low] memo key includes viewport height; pill row appearing/disappearing changes height and clears _lastPinned -> Stop with saved take moves Start 55dp (S23/SE 2.0x). Key memo on height + pill height (pill-independent), or don't fall back to uncapped plan 0 right after a session.
3. [Low] status-bar tap while unpinned does nothing; should scroll to top (page max extent on reversed page). Fix + update test.
4. Tests: matrix cells for button position stability across Start, Stop, saved show/dismiss on all windows x scales (tolerance 1dp).
