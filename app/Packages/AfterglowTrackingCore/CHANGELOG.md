# Hand solver changelog

Behaviour changes to `AfterglowTrackingCore` (the hand tracker's pure core), newest first. Every M2 entry
(docs/plans/hand-tracking.md, section 5) names its target metric on the held-out seeds 101-104 and says
what the scorer is: "optimistic detector v0", unfitted to real traces, so a number here is direction-only
evidence until recorded phone traces agree.

## Unreleased

- **Overlap hold keeps position, not the pinch (M2 fix 3).** A hand Vision stops reporting while beside the
  other hand is still shown where it was for up to 2 s, but no longer as pinching; when it is seen again its
  pinch is judged from the tips at once. Held-out `pinch_hidden_behind_hand`: release latency 1700 to 283 ms,
  stuck pinch 1.20 to 0.00 s, pinch F1 0.54 to 0.83 (no depth and LiDAR alike). A pinch that really goes on
  behind the other hand now drops after the 0.6 s grace instead of surviving the hold.
- `handeval heldout --json <file>` saves every held-out metric; `heldout --against <file>` lists what moved
  and exits 1 on a regression past the scorer's tolerances.
