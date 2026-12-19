// The compute budget: how many features and how often the filter updates, from what this device
// actually does (its frame interval, the measured cost of a frame, its thermal level). No device
// table and no absolute millisecond target.
// SPDX-License-Identifier: AGPL-3.0-or-later
#pragma once
#include <algorithm>
#include <cmath>
#include <cstdint>

namespace ag {

class BudgetController {
public:
    // share: the part of one frame interval the tracker may use at the nominal thermal level;
    // 0 keeps the default.
    void configure(int minFeatures, int maxFeatures, double share = 0) {
        min_ = std::max(8, minFeatures);
        max_ = std::max(min_, maxFeatures);
        scale_ = share > 0 ? share / kShare[0] : 1.0;
        reset();
    }
    void reset() {
        features_ = std::min(max_, std::max(min_, (min_ + max_) / 2));
        divisor_ = 1;
        costEma_ = 0;
        haveCost_ = false;
    }
    void setThermal(int level) { thermal_ = std::min(3, std::max(0, level)); }
    int thermal() const { return thermal_; }
    int features() const { return features_; }
    int divisor() const { return divisor_; }

    // The share of one frame interval the tracker may use, by thermal level.
    static double share(int thermal) { return kShare[std::min(3, std::max(0, thermal))]; }

    // costS: measured processing time of the last update. periodS: the estimated frame interval
    // (0 if unknown yet, in which case nothing changes).
    void report(double costS, double periodS) {
        if (!(costS >= 0) || !std::isfinite(costS) || !(periodS > 0)) return;
        costEma_ = haveCost_ ? costEma_ + 0.2 * (costS - costEma_) : costS;
        haveCost_ = true;
        // Updates run on every divisor-th frame, so the time available to one is divisor frames.
        double target = scale_ * share(thermal_) * periodS * double(divisor_);
        if (costEma_ > target) {
            if (features_ > min_) {
                features_ = std::max(min_, int(std::floor(double(features_) * 0.85)));
            } else if (divisor_ < kMaxDivisor) {
                ++divisor_;
            }
        } else if (costEma_ < 0.6 * target) {
            // Give back update rate first, but only if one frame fewer would still fit.
            if (divisor_ > 1 && costEma_ < 0.6 * scale_ * share(thermal_) * periodS * double(divisor_ - 1)) {
                --divisor_;
            } else if (divisor_ == 1 && features_ < max_) {
                features_ = std::min(max_, features_ + std::max(1, features_ / 16));
            }
        }
    }

private:
    static constexpr int kMaxDivisor = 4;
    static constexpr double kShare[4] = {0.35, 0.28, 0.17, 0.10};
    double scale_ = 1.0;
    int min_ = 40, max_ = 300, features_ = 170, divisor_ = 1, thermal_ = 0;
    double costEma_ = 0;
    bool haveCost_ = false;
};

}  // namespace ag
