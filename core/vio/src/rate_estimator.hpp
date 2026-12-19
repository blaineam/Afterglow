// Sample rate, jitter and drops of a stream, from its timestamps alone. The tracker is told no
// rate by anyone: this is how it learns the IMU and frame rates of whatever device it runs on.
// SPDX-License-Identifier: AGPL-3.0-or-later
#pragma once
#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>

namespace ag {

class RateEstimator {
public:
    void reset() { *this = RateEstimator(); }

    // Returns false (and changes nothing) for a stamp that does not advance.
    bool push(int64_t t_ns) {
        if (!started_) { started_ = true; last_ = t_ns; return true; }
        if (t_ns <= last_) return false;
        double dt = double(t_ns - last_) * 1e-9;
        last_ = t_ns;
        ring_[size_t(head_)] = dt;
        head_ = (head_ + 1) % kWindow;
        if (count_ < kWindow) ++count_;
        ++intervals_;
        update(dt);
        return true;
    }

    bool known() const { return count_ >= kMinIntervals; }
    double rateHz() const { return known() ? rate_ : 0; }
    double periodS() const { return known() && rate_ > 0 ? 1.0 / rate_ : 0; }
    double jitterS() const { return known() ? jitter_ : 0; }
    double dropFraction() const {
        double total = double(intervals_) + double(dropped_);
        return total > 0 ? double(dropped_) / total : 0;
    }

private:
    static constexpr int kWindow = 63;
    static constexpr int kMinIntervals = 5;

    static double median(std::array<double, kWindow> &a, int n) {
        std::nth_element(a.begin(), a.begin() + n / 2, a.begin() + n);
        return a[size_t(n / 2)];
    }

    void update(double newest) {
        if (count_ < kMinIntervals) return;
        std::array<double, kWindow> tmp = ring_;
        double med = median(tmp, count_);
        // An interval that spans k periods (k - 1 samples were dropped) counts as k.
        double span = 0, periods = 0;
        for (int i = 0; i < count_; ++i) {
            double k = std::max(1.0, std::round(ring_[size_t(i)] / med));
            span += ring_[size_t(i)];
            periods += k;
        }
        rate_ = periods / span;
        double period = span / periods;
        for (int i = 0; i < count_; ++i) {
            double k = std::max(1.0, std::round(ring_[size_t(i)] / med));
            tmp[size_t(i)] = std::fabs(ring_[size_t(i)] / k - period);
        }
        jitter_ = median(tmp, count_);
        double k = std::round(newest / med);
        if (k > 1) dropped_ += int64_t(k) - 1;
    }

    std::array<double, kWindow> ring_{};
    int head_ = 0, count_ = 0;
    bool started_ = false;
    int64_t last_ = 0, intervals_ = 0, dropped_ = 0;
    double rate_ = 0, jitter_ = 0;
};

}  // namespace ag
