# Hand solver changelog

Behaviour changes to `AfterglowTrackingCore` (the hand tracker's pure core), newest first. Every M2 entry
(docs/plans/hand-tracking.md, section 5) names its target metric on the held-out seeds 101-104 and says
what the scorer is: "optimistic detector v0", unfitted to real traces, so a number here is direction-only
evidence until recorded phone traces agree.

## Unreleased

- **A moving hand is drawn evenly between the detector's results, and followed more closely (2027-01-01).** Nothing measured how a
  *moving* hand is drawn: `jitterMm` leaves out anything over 3 cm/s. Two metrics were added. `shakeMm` is the change of each joint's
  step from one drawn frame to the next, against the hand's own; `trailMs` is how long ago the hand was where it is drawn. The first
  showed what people call shaky: twenty times a second the result corrected the guess the hand had been moved on by, all in one frame
  (22 mm RMS over the moving rows, 17 mm on two hands sweeping at 0.7 m/s). What changed:
  1. *The correction is eased.* `ingest(shownAt:)` takes the time the hands were last drawn for; what was drawn then stays put, and the
     difference fades over about 60 ms (critically damped, 12 ms). It is passed in and stored in the trace (`sh`), not noted when the
     hands are read, so a recording still replays exactly. The pinch is judged on the detector's own landmarks, as before.
  2. *The palm and the hand's shape have a filter each* (`palmFilter` 1.2 Hz / beta 40, `shapeFilters` 0.8 Hz / beta 8), where each joint
     had one in the world: the sweep is followed closely while the fingers are held steady.
  3. *The palm's speed comes from where the palm was placed*, not from the smoothed joints, with the part along the line of sight (mostly
     depth noise) trusted less, and under about 4 cm/s it fades out. This is what M2 fix 5 wanted and could not have without 1 and 2.
  Seeds 701-704, never looked at before and read once, old solver to new, mean change over the rows: **shake -62 %** (22.4 to 8.0 mm;
  every moving row between -55 and -70 %), **still-hand jitter -25 %** (every row lower, by 8 to 49 %), **trail 91 to 82 ms**, joint error
  unchanged (P50 +0.3 %, P95 -1.6 %), pinch F1, false pinches, onset and release unchanged. The same shape holds with twice the
  noise, with a 50 or 120 ms delay, and at 10 and 30 results a second. **Worse:** a hand waved at 1.7 m/s is 7 % further off at the
  median (131 to 141 mm), and `edge_on_pitch` without depth is called lost more often (its error sits at 290 mm, on the scorer's
  300 mm match limit). `lagMs` moved both ways (two hands sweeping 146 to 72 ms; a hand leaving the picture "0" to about 45): it lines up
  steps, and a jump onto the hand read as no lag; `trailMs` has neither fault and is gated now. Same caveat as always: this is the
  simulator ("optimistic detector v0"), nothing here ran on a phone, and dropouts are the detector's, which no solver change moves.

- **`TraceStore.latestSession`:** the newest finished recording's parts, in order, for the app's "Send hand trace to developer".

- **`ImageCadence`: the detector gets the images a second it is asked for.** "Not before the last one plus 50 ms" asked three 60 Hz
  images to take at least 50 ms, which hangs on a hair: a recording a tester sent has an image every 16.673 ms (the third at 50.019 ms,
  taken), and a camera 0.06 % quicker than 60 would have had its third refused and given 15 a second instead of 20. It also gave 20 for 25, and
  15 for 20 when a warm phone's camera drops to 30. An image is now taken when it is the nearest to its turn, and turns keep their own beat.
  What 15 instead of 20 cost, in the simulator: shake +22 %, trail +11 ms, a pinch 47 ms later. `handeval heldout --hz 15` shows it.

- **`HandStartGate`: no camera image goes to the hand tracker until ARKit first reports normal tracking, or 5 s have passed.** A
  mitigation for the App Store abort in ARKit's semantic segmentation set-up, which in 9 of 13 logs ran alongside Vision loading
  the hand-pose model. Not proven to be the cause; nothing here ran on a phone. The solver is unchanged.

- **M2b D is held: WebXR again asks the extra start result of every close, as before it (owner's guard, 2026-11-07).** D let
  the tips in contact (under 1.5 cm) start a WebXR pinch at the native 0.1 s and kept the 0.15 s only for a close between 1.5
  and 2 cm. Review found that the sim has none of the page's hover-and-select noise the guard exists for, so the loss of
  protection could not be measured, and a deliberate owner decision is not relaxed on that. The detector is back to what it was
  before D (the contact shortcut is removed, not switched off); the baseline's four WebXR pinch rows are back at their pre-D
  figures exactly (`pinch_hold_drag` onset 266 / 292 ms no depth / LiDAR, `static_hold` 219 / 233 ms; D had them at 239 / 239
  and 208 / 213 on seeds 11-44), nothing else in it moves, and the golden replay is unchanged. Kept from D: the five
  false-prone scenarios scored in WebXR (10 baseline rows) and the tripwire test on them; the unit tests now pin that contact
  also waits the four results and that the extra result costs about 50 ms of onset. **D's measured sim numbers, as a note for
  when it is judged:** seeds 401-404, WebXR onset `pinch_hold_drag` 238-256 to 218-229 ms (native 188-202), `static_hold`
  217-243 to 206-221 ms, F1 +0.004 to +0.014, false pinches unchanged in the five rows. **It returns only when a recorded WebXR
  session (hover and select on a real page) shows the false selects do not come back.** Nothing here ran on a phone.

- **M2b F (weakest rows against the targets): no solver change; the scorer gains `heldout --hz` (10, 20, 30, 60).** No clear solver
  bug was found: plain-pinch F1 0.80-0.93 is the 80 ms pipeline delay plus the 100 ms debounce, clasp recall 0.58 is a pinch
  hidden for over a second, the slow-pinch false pinches are tips at 1.5-2 cm against the 2 cm threshold, the no-depth error is the
  palm size. A higher prediction gain buys wave lag for jitter (1.0: +6 % jitter, nine regressions). The solver is rate-tolerant,
  not rate-neutral: seeds 201-204 at 30 / 60 Hz against 20 Hz, jitter -7 / -12 %, lag -8 / -33 %, F1 +1 / +2 %, but false pinches
  -10 % at 30 Hz and +20 % at 60 Hz. Final read on untouched seeds 501-504
  (pre-M2 solver to now) is in docs/plans/hand-tracking.md, M2b status.

- **A lag guard for two slots (M2b E, scorer only, no solver change).** The clasp rows have no lag figure (their hands swap slots,
  which the lag metric leaves out), so a change that slowed two-hand tracking could pass the gate. New scenario `two_hands_sweep`
  (two hands sweeping side by side at 0.9 Hz, 32 cm apart, one pinch, never touching): 0 slot swaps, lag 151 / 143 ms
  (LiDAR / no depth) on seeds 11-44, 154 / 143 on 201-204, 152 / 144 on 401-404, so the figure is stable and now in the baseline
  and gated (25 % plus 20 ms). A unit test pins that the lag is present with no swaps.

- **[Held, see the entry at the top: not in the solver.] WebXR's extra result is asked of a marginal close only (M2b D, direction-only evidence).** The WebXR profile starts a pinch
  after 0.15 s (four results) where native takes 0.1 s, the owner's guard against pages acting on every select. The tips in
  contact (under 1.5 cm, a person's meaning of a pinch, the scorer's own truth distance) for the native 0.1 s now start a pinch
  at any setting; a close between 1.5 and 2 cm still waits the longer time, and the guard's reason, the marginal hover, is what is
  left of it. The evidence is the solver's own tip distance, nothing new. Seeds 401-404 (the only clean set: nothing was chosen on it; 201-204 were used to choose among B-E, so they are a read, not evidence),
  WebXR onset latency `pinch_hold_drag` 238-256 to 218-229 ms (native 188-202), `static_hold` 217-243 to 206-221 ms, F1 +0.004
  to +0.014, recall up; every other row unchanged, and the false pinches per minute in WebXR of the five rows prone to them
  (`wave_no_pinch`, both edge-on, `slow_hesitant_pinch`, `c_shape_false_pinch`, now also scored in WebXR, so the baseline gains
  10 rows) are identical before and after (the unit test pins WebXR at or under native, but those rows were identical before, so the test is a tripwire for a future change, not evidence that the guard holds). **What the sim cannot say:** it has no
  hover-and-select noise like the page's, so it cannot show whether the guard still protects; the marginal-close part of the guard
  is unchanged, the contact part is relaxed on the argument that a real contact is not a marginal hover. A recorded WebXR session
  decides it. The 120 ms target needs the 80 ms pipeline delay down.

- **M2b B (C-shape false pinches without a depth cue) was tried and not landed; M2b C: a 0.4 mm output deadband lands a small jitter
  win (direction-only evidence).** *C:* each axis of a joint now moves only once the smoothed value is more than 0.4 mm past the
  shown one, then follows it 0.4 mm behind (a deadband on the output, after the One Euro stage, so the velocity read from it sees
  a still hand as still). The shown pose is within 0.4 mm per axis of the smoothed one, against a 7-12 mm median error. Static
  jitter falls 5-6 % on average over the 34 rows (the LiDAR rows with a still hand fall 11-22 %: `edge_on_pitch` 0.79 to 0.65 mm,
  `two_hand_cross` 0.94 to 0.84, `slow_hesitant_pinch` 0.76 to 0.63) with no gated regression on any of four seed sets (11-44,
  101-104, 201-204, 301-304); no gated regression, but two rows moved the wrong way inside tolerance and were baked into the rewritten baseline: `clasp_overlap|lidar|native` slotSwaps 1.83 to 2.17 (+0.33 against an absolute slack of 0.34) and `edge_on_pitch|none|native` lostRunMeanMs 100.6 to 119.1 ms (inside 25 % and 20 ms). The 5-6 % mean jitter fall is under the scorer's own 25 % jitter band, no per-row paired count was made, and a deadband lowers the jitter figure partly by construction (quantised output); 0.4 mm was picked against the 11-44 gate, not against fresh seeds. Read it as direction only. The plan's target (jitter -40 %) is far from
  met: it was swept first on the knobs and every one trades jitter against error and lag: the joint One Euro cutoff (1.5 to 1.0
  Hz: -5 % jitter, a regression in a moving row), the derivative cutoff, beta, the depth filter (0.6 Hz: -5 %, P95 +9 % in
  `head_motion`), prediction gain and blend (0.6 gain: -4 %, 14 regressions), and an adaptive blend of the speed estimate
  (speed-gated, 0.1-0.2 at rest to 0.5 at speed: no jitter win, 3-11 regressions). Larger deadbands buy more jitter and pay for it
  (1 mm: -8 % and four regressions, P50 +0.6 mm; 2 mm: -11 % to -12 % and six to eight). A deadband of 0.5 to 0.7 mm gave 0 regressions on three sets and one on 11-44
  (`edge_on_pitch` no-depth lost-run mean, a metric that flips by seed), which would fail the baseline check, so 0.4 mm. Why jitter
  is stubborn: with the smoothing pushed absurdly far (cutoff 0.3 Hz, no prediction) the still-hand rows only fall to about 60-80 %,
  because the metric also counts the fingers' own motion in a pinch (only the wrist has to be still), so the floor is not noise.
  Golden replay regenerated (the output changed by design). Baseline rewritten for this improvement.
  *B:* the C-shaped hand's tips are 1.1 cm apart in the image and 2.5 cm in space; its distance falls from 2.1 cm to 1.1 cm over
  0.6 s as the hand turns and then stays, the same image a pinch gives. Kinematic evidence tried: a start also needs a closing speed
  of 8 cm/s over 0.05-0.15 s inside the last 0.5 s. On seeds 201-204 it cut the C-shape's stuck time only from 3.2 / 3.5 s to
  2.6 s (false pinches stayed 15 a minute: the turn passes 5 cm/s, a slow deliberate pinch 3-4 cm/s), added 25-60 ms to every onset
  (`pinch_hold_drag` 202 to 243 ms, P95 233 to 354 ms) and lost recall in `slow_hesitant_pinch` (0.99 to 0.90, onset 22 to 286 ms).
  A rule that needs the hand to have been open recently (approach profile) would stop this scenario only because it starts in the C,
  and so is a scenario hack; contact depth (the tips' confidence drop) separates a pinch only if real pinches always hide a tip,
  which the owner's log says they do not (a quarter start at 2.2-3 cm, both tips seen). The C-shape stays a pinned failure.

- **Fresh-seed validation of M2 fixes 2, 3, 4 and 7 (M2b A; no solver change, direction-only evidence).** `handeval heldout --seeds
  201,202,203,204` runs any seed set (the seed ledger is in `HandScorer`). Pre-M2 solver (ab94748) against each M2 commit, each
  with today's scorer, on seeds 201-204 that no change was tuned on: **fix 3 holds** (`pinch_hidden_behind_hand` F1 0.54 to 0.82,
  release latency 1700 to 283 ms, stuck 1.2 to 0 s, both depth modes). **Fix 2 holds** (clasp slot swaps 4.8 / 6.5 to 1.8,
  handedness 0.76 to 0.95-0.96, P95 error 102 / 126 to 50 / 71 mm, jitter 5.0 / 4.4 to 2.8 / 1.7 mm, false pinches 1.1 / 1.6 to
  0 / 0.5 a minute, F1 0.58 / 0.59 to 0.69 / 0.70, tracked fraction 0.911 to 0.925, `pinch_hidden` and `two_hand_cross` swaps 0).
  Against the pre-M2 solver the gate does flag clasp `pinchPrecision` (0.97 to 0.89), `releaseLatencyMeanMs` (0 to 227 ms) and
  `lostRunMeanMs` (570 to 880 ms): these are measurement artefacts of the old solver, which lost the pinch in half of the clasp
  (recall 0.42 to 0.58, so its "release" was already over at the event, 0 ms; the late release is the normal one) and had short
  lost runs from slot swaps that now do not occur, leaving fewer, longer runs while the tracked fraction rose. **Fix 4 holds**
  (`edge_on_false_pinch` 12 to 0 a minute, stuck 2.9 to 0 s, both depth modes) with a small cost: `slow_hesitant_pinch`
  onset 17 to 22 ms (LiDAR) and `pinch_with_depth_offset` release 276 to 290 ms (no depth), inside tolerance. **Fix 7 does not
  show a measurable win**: its commit moved nothing past tolerance on 201-204 (clasp handedness 0.952 to 0.945 LiDAR, 0.958 to
  0.952 none, because of the both-left bug); with the both-left correction it ends +0.01 clasp and +0.01 `two_hand_cross`
  handedness over fix 2 alone, no false-pinch change. Kept (no regression, the rule is sound), not counted as a win.

- **Same-side tie-break fixed for two left hands (review of M2 fix 7, direction-only evidence).** Two hands both read left had
  the leftmost one turned over, making the leftmost read right, the reverse of the rule; now the rightmost is turned. Exactly
  0.5 (both read right, a flip to 0.5 changed nothing) is put just across the middle. The forced re-ordering has its own
  counter (log: "same-side orderings") and no longer inflates "handedness swaps". The edge-on guard's aspect ceiling and
  decay are per 50 ms of image time, not per result. Held-out seeds 101-104: no metric moves (`heldout --against`, no
  regression); the both-left case is covered by new unit tests, not by the sim.

- **M2 fix 5 (velocity from the raw palm, one smoothing stage) was tried and not landed.** Raw-palm velocity raises LiDAR
  static jitter 10-60 %; with a 3 cm/s deadband jitter falls in 21 of 25 rows but joint error rises (P95 +30 % in clasp with
  LiDAR); dropping the solver's depth filter raises LiDAR jitter 40-250 %. Detail in docs/plans/hand-tracking.md (M2 status).

- **Dead code out, docs corrected (M2 fix 8).** Removed `indexBent` (always true), the unused `tipGaps` and its `levelResults`
  window, `maxTipDepthGap` and a discarded `maxStraightCurl` read; the ablation is the held-out table byte-identical before and
  after (the baseline, too). Kept: the tip depth gap's four reads and the curl, which only feed the pinch log line, because the
  trace format and its "the list of depth questions is complete" test are built on those reads (dropping them is a trace
  format change, for a later version). `resume` (a hand back in view) now judges its pinch with the same tip distance as the
  rest. Docs: the pinch's close distance is 2 cm (README, `HandTracker`, `PinchDetector` still said the Unity app's 2.5), the
  edge-on guard's threshold is 40 % (README said 60 %), the hold after a miss is 0.6 s (the `HandTracker` doc said 0.3), and
  KNOWN_ISSUES no longer names a `HandGeometry.LiftedShape` that never existed (the code lifts each joint along its pixel's ray,
  `placeJoints`, on a flat shape).

- **Scale-free pinch with a debounce in time (M2 fix 4).** (a) The pinch's input is the tips' distance in the image over the
  knuckle line's width, in the metres a typical hand's knuckles make (0.055 x 1.075), where it was the 3D distance at a guessed
  palm size (5.5 cm; subjects are 5-7) or a measured depth. The knuckle line turns with the palm as the tips' separation across
  it does, so a hand turned to the side keeps its ratio; and with a measured depth the metric distance is a second check (a pinch
  needs both close, either far ends it). A palm turned to under 0.4 of its learned width-to-length ratio starts no pinch, with or
  without depth (the old guard needed LiDAR). (b) The debounce counts time: each result adds the time since the one before it
  (at most 0.075 s), so 0.1 s to start or release and 0.2 s of waiting through unclear results at any detector rate; at 20 Hz it
  is the old three results and four, so the scorer does not move from this part alone (a test checks 20, 30, 60 and 120 Hz).
  `pinchStartResults` (and the trace header) keep counting results at 20 Hz: 4 for WebXR is 0.15 s. Held-out seeds 101-104:
  edge_on_false_pinch false pinches 12 to 0 a minute and stuck pinch 2.9 to 0 s, with and without depth. **Not won:**
  c_shape_false_pinch stays at 15 a minute (its tips are 2.5 cm apart in space, at the close ratio in the image at any turn: only a
  depth cue tells it from a pinch, and the owner took that out on 2026-11-07), and the WebXR onset latency is unchanged (the extra
  50 ms was the owner's guard against pages acting on every select; the sim has no such false positive to judge it with).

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
