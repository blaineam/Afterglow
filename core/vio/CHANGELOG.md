# Changelog: core/vio

## 2026-12-18, stage 1 (foundation)

- Portable C++17 core behind a flat C ABI (`include/ag_vio.h`, ABI version 1): camera models (radial-tangential, Kannala-Brandt), rate, jitter and drop estimation from timestamps, adaptive compute budget, dead-reckoning baseline tracker.
- Seeded visual-inertial simulator with exact ground truth and a random device per run.
- `afterglow-trace/1` slice `vio`, deterministic replay, golden trace.
- Metrics, 14-scenario suite, baseline and regression gate; `Tools/vio_score.sh`, `Tools/test_vio_core.sh`.
- Baseline written for the dead-reckoning tracker, seeds 1 to 5 (first baseline; nothing to compare with).
