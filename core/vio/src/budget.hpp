// The compute budget: how many features, how often the filter updates and (for images) how much
// the image is reduced, from what this device actually does (its frame interval, the measured
// cost of a frame, its thermal level). No device table and no absolute millisecond target.
// SPDX-License-Identifier: AGPL-3.0-or-later
#pragma once
#include <algorithm>
#include <cmath>
#include <cstdint>

namespace ag {

class BudgetController {
public:
    // The widest working image the front-end is given while the budget is short: past this the
    // image is halved before features are given up (its precision is then still more than the
    // tracker uses). A cost and quality choice in image pixels, not a property of any device.
    static constexpr int kComfortWidth = 640;
    // The narrowest working image a reduction may produce (the front-end's sizes are written
    // for images from about this width up).
    static constexpr int kMinWidth = 320;
    static constexpr int kMaxReduction = 8;
    // The widest working image the front-end starts with: the widest the image suite renders
    // (core/vio README). An image-pixel bound, not a device's.
    static constexpr int kStartWidth = 1280;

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
        reduction_ = 1;
        costEma_ = 0;
        haveCost_ = false;
        settleS_ = 0;
        imageWidth_ = 0;
        started_ = false;
    }
    void setThermal(int level) { thermal_ = std::min(3, std::max(0, level)); }
    int thermal() const { return thermal_; }
    int features() const { return features_; }
    int divisor() const { return divisor_; }
    // The power-of-two reduction the front-end applies to the image it is given (1: none).
    int reduction() const { return reduction_; }
    // The width of the images the front-end is given (before reduction); 0 when there are none.
    void setImageWidth(int width) {
        imageWidth_ = std::max(0, width);
        // A smaller image than before (or a new stream): never reduce below the floor.
        while (reduction_ > 1 && imageWidth_ / reduction_ < kMinWidth) reduction_ /= 2;
        // Before any cost is measured, an image wider than kStartWidth starts halved (until it
        // is not): the first second is then not spent at a size the cost has not been seen at,
        // and resolution is given back only when the measured cost leaves room for it.
        if (!haveCost_ && !started_) {
            while (imageWidth_ / reduction_ > kStartWidth && reduction_ < kMaxReduction) reduction_ *= 2;
        }
        if (imageWidth_ > 0) started_ = true;
    }

    // The share of one frame interval the tracker may use, by thermal level.
    static double share(int thermal) { return kShare[std::min(3, std::max(0, thermal))]; }

    // costS: measured processing time of the last update. periodS: the estimated frame interval
    // (0 if unknown yet, in which case nothing changes). perFrame: costS is reported for every
    // frame, skipped by the divisor or not (images: the front-end runs on all of them), so its
    // average is already per frame and is held against one frame's share; otherwise it is the
    // cost of an update that runs on every divisor-th frame only.
    void report(double costS, double periodS, bool perFrame = false) {
        if (!(costS >= 0) || !std::isfinite(costS) || !(periodS > 0)) return;
        // After the image size changed, the cost is measured afresh for a while: the average of
        // the old size says nothing about the new one.
        if (settleS_ > 0) {
            settleS_ -= periodS * (perFrame ? 1.0 : double(divisor_));
            costEma_ = haveCost_ ? costEma_ + 0.5 * (costS - costEma_) : costS;
            haveCost_ = true;
            return;
        }
        // Per frame the average runs over divisor frames' worth of reports.
        const double k = perFrame ? 0.2 / double(divisor_) : 0.2;
        costEma_ = haveCost_ ? costEma_ + k * (costS - costEma_) : costS;
        haveCost_ = true;
        // Updates run on every divisor-th frame, so the time available to one is divisor frames.
        // A per-frame average is held against one frame's share.
        double avail = scale_ * share(thermal_) * periodS;
        double target = perFrame ? avail : avail * double(divisor_);
        const int working = imageWidth_ > 0 ? imageWidth_ / reduction_ : 0;
        if (costEma_ > target) {
            if (working >= 2 * kComfortWidth && reduction_ < kMaxReduction) {
                changeReduction(2);               // a large image: halve it before anything else
            } else if (features_ > min_) {
                features_ = std::max(min_, int(std::floor(double(features_) * 0.85)));
            } else if (working >= 2 * kMinWidth && reduction_ < kMaxReduction) {
                changeReduction(2);
            } else if (divisor_ < kMaxDivisor) {
                ++divisor_;
            }
        } else if (costEma_ < 0.6 * target) {
            // Give back in the reverse order: update rate, features, then image size, each only
            // if it would still fit. A doubled image costs up to four times as much.
            // Per frame: with one divisor less, at most every cost scales by d / (d - 1) (the
            // front-end's part does not grow at all), so that bound must still fit.
            const bool fewer = perFrame ? costEma_ * double(divisor_) / double(std::max(1, divisor_ - 1)) < 0.6 * avail
                                        : costEma_ < 0.6 * avail * double(divisor_ - 1);
            if (divisor_ > 1 && fewer) {
                --divisor_;
            } else if (divisor_ == 1 && features_ < max_) {
                features_ = std::min(max_, features_ + std::max(1, features_ / 16));
            } else if (divisor_ == 1 && reduction_ > 1 && costEma_ < 0.2 * target) {
                changeReduction(-2);
            }
        }
    }

private:
    void changeReduction(int how) {
        reduction_ = how > 0 ? reduction_ * 2 : std::max(1, reduction_ / 2);
        // Measure the new size for about a second (in frame intervals actually delivered).
        settleS_ = 1.0;
        haveCost_ = false;
    }
    static constexpr int kMaxDivisor = 4;
    static constexpr double kShare[4] = {0.35, 0.28, 0.17, 0.10};
    double scale_ = 1.0;
    int min_ = 40, max_ = 300, features_ = 170, divisor_ = 1, thermal_ = 0, reduction_ = 1, imageWidth_ = 0;
    double costEma_ = 0, settleS_ = 0;
    bool haveCost_ = false;
    bool started_ = false;
};

}  // namespace ag
