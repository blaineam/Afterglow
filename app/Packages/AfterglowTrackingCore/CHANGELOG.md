# Hand solver changelog

Behaviour changes to `AfterglowTrackingCore` (the hand tracker's pure core), newest first. Every M2 entry
(docs/plans/hand-tracking.md, section 5) names its target metric on the held-out seeds 101-104 and says
what the scorer is: "optimistic detector v0", unfitted to real traces, so a number here is direction-only
evidence until recorded phone traces agree.

## Unreleased

- **Scorer: no lag for a hand whose slot swapped.** A swap puts the output on the hand at once, which reads as no
  lag: the clasp rows' 10-15 ms became 35-55 ms (the filters' real lag, with the same output between swaps) when a
  fix stopped the slots swapping. Such a hand is not given a lag; the clasp rows have none now.

- **Scorer: a lag figure needs a lag to find.** The lag is the shift (in frames) that best lines the output's
  frame-to-frame motion up with the truth's. When the curve is flat across the shifts (best within 15% of the
  worst: a hand that only briefly moves, or is tracked in pieces) the minimum lands anywhere in the noise: in
  clasp_overlap a change that left the hand-1 output the same moved the figure from 25 to 58 ms. Such runs
  report no lag now. Baseline rewritten for the same solver: two rows lost a lag of about 300 ms that was
  noise, one moved 15.28 to 15.15. The shifts are also scored on the same frames each (those within 18 frames after the
  truth moved over 0.1 m/s): frames of a standing hand added the same idle jitter to every shift and a shift-dependent
  edge, which let the minimum wander. Baseline rewritten again; lag moves under 10 ms in every row.

- **Scorer: truth-to-output pairing is the least total distance (found while fixing slot assignment).**
  `HandEval.match` paired the single closest truth/output first, so with two hands a centimetre apart it
  could hand a tracker's correct slots to the wrong truths and count slot swaps and false pinches that
  were not there (seed 101, clasp, no depth: the output of the hand 0.045 m nearer was closer to the
  other truth). It now takes the most pairs within 0.3 m and, among those, the least total wrist
  distance. Not a solver change: the baseline is rewritten for the same solver (clasp_overlap, no depth:
  false pinches 5.28 to 0.53 /min, F1 0.50 to 0.62, slot swaps 7.8 to 5.7).

- **Overlap hold keeps position, not the pinch (M2 fix 3).** A hand Vision stops reporting while beside the
  other hand is still shown where it was for up to 2 s, but no longer as pinching; when it is seen again its
  pinch is judged from the tips at once. Held-out `pinch_hidden_behind_hand`: release latency 1700 to 283 ms,
  stuck pinch 1.20 to 0.00 s, pinch F1 0.54 to 0.83 (no depth and LiDAR alike). A pinch that really goes on
  behind the other hand now drops after the 0.6 s grace instead of surviving the hold.
- `handeval heldout --json <file>` saves every held-out metric; `heldout --against <file>` lists what moved
  and exits 1 on a regression past the scorer's tolerances.
