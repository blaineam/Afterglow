// The first baseline tracker: gravity alignment from the accelerometer, then open-loop
// integration of gyro and accelerometer. It has no bias, vision or time-offset estimate, so it
// drifts without bound; it exists so the simulator, trace, replay and scorer run end to end and
// every later tracker has a number to beat.
// SPDX-License-Identifier: AGPL-3.0-or-later
#pragma once
#include <array>
#include <cstdint>

#include "ag_vio.h"
#include "math.hpp"

namespace ag {

class DeadReckoning {
public:
    void reset();
    // False for a sample that is refused (time not advancing, or a non-finite value).
    bool pushImu(int64_t t_ns, Vec3 gyro, Vec3 accel);
    void poseAt(int64_t t_ns, ag_pose *out) const;

private:
    struct State {
        int64_t t = 0;
        Vec3 p, v, w;
        Quat q;
    };
    static constexpr int kHistory = 2048;
    static constexpr int64_t kInitWindowNs = 250000000;  // gravity is averaged over this long
    static constexpr int kInitMinSamples = 5;
    static constexpr double kMaxExtrapolationS = 0.1;

    void store(const State &s);
    const State &at(int back) const;  // 0 = newest

    std::array<State, kHistory> hist_{};
    int head_ = 0, count_ = 0;
    bool haveSample_ = false, initialised_ = false;
    int64_t firstT_ = 0, lastT_ = 0;
    Vec3 lastGyro_, lastAccel_, accelSum_;
    int initSamples_ = 0;
    double gravity_ = 9.80665;
    int64_t initT_ = 0;
    State cur_;
};

}  // namespace ag
