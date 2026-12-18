# Hand solver changelog

Behaviour changes to `AfterglowTrackingCore` (the hand tracker's pure core), newest first. Every M2 entry
(docs/plans/hand-tracking.md, section 5) names its target metric on the held-out seeds 101-104 and says
what the scorer is: "optimistic detector v0", unfitted to real traces, so a number here is direction-only
evidence until recorded phone traces agree.

## Unreleased

- **Same-side tie-break by spatial order (half of M2 fix 7).** When both hands are tracked and seen at this image and both
  read as the same side, the one further left in the camera's view (at least 8 cm apart) is turned to the left hand.
  Held-out seeds 101-104: clasp_overlap (LiDAR) handedness correct 0.946 to 0.972, false pinches 1.58 to 1.06, F1 0.76 to 0.77;
  nothing regresses. The evidence is weak and mixed: on the baseline seeds clasp moves +0.002, pinch_hidden_behind_hand
  0.978 to 0.967 and two_hand_cross 0.997 to 0.994 (all inside tolerance). **The evidence-weighted half did not land:** the sim's
  chirality errors are drawn independently of every confidence the solver can read, so a weighting by evidence cannot show a
  win or a loss there; it needs recorded traces.

- **Slots are paired by least total distance on the predicted wrist (M2 fix 2).** Hands seen are matched to slots
  together (every pairing tried, two of each at most; more pairs beat fewer; the 0.4-width gate stays) with cost =
  image distance from the slot's wrist moved on to the image's time, plus 0.03 of the image's width for a hand
  Vision calls the other side to the slot's settled handedness. Before, each hand took its nearest slot in turn,
  so two hands close together swapped when the first one's nearest slot was the second's. Held-out seeds 101-104,
  slot swaps: clasp_overlap 3.8 to 1.5 (LiDAR) and 4.0 to 0.7 (no depth); pinch_hidden_behind_hand 3.0 to 0 and 1.7 to 0;
  two_hand_cross stays 0. Baseline (seeds 11-44): clasp 3.7 and 5.7 to 1.8 and 1.8; handedness correct in clasp
  0.75 to 0.98, pinch F1 0.61 to 0.76. Nothing regresses past tolerance. The 0.03 side weight was picked from
  {0, 0.03, 0.1}: 0 swaps least on the baseline seeds but adds one false pinch in a held-out clasp run (past tolerance),
  0.1 adds a swap in crossing; the choice looked at the held-out guard, so the held-out numbers are a little optimistic.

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
