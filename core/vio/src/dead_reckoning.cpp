// SPDX-License-Identifier: AGPL-3.0-or-later
#include "dead_reckoning.hpp"

#include <cmath>

namespace ag {

void DeadReckoning::reset() { *this = DeadReckoning(); }

void DeadReckoning::store(const State &s) {
    hist_[size_t(head_)] = s;
    head_ = (head_ + 1) % kHistory;
    if (count_ < kHistory) ++count_;
}

const DeadReckoning::State &DeadReckoning::at(int back) const {
    return hist_[size_t((head_ - 1 - back + 2 * kHistory) % kHistory)];
}

bool DeadReckoning::pushImu(int64_t t_ns, Vec3 gyro, Vec3 accel) {
    if (!finite(gyro) || !finite(accel)) return false;
    if (haveSample_ && t_ns <= lastT_) return false;
    if (!haveSample_) {
        haveSample_ = true;
        firstT_ = t_ns;
    }
    if (!initialised_) {
        accelSum_ = accelSum_ + accel;
        ++initSamples_;
        if (t_ns - firstT_ >= kInitWindowNs && initSamples_ >= kInitMinSamples) {
            Vec3 mean = accelSum_ * (1.0 / double(initSamples_));
            double g = norm(mean);
            if (g > 1.0) {
                // At rest the accelerometer reads the reaction to gravity: straight up.
                gravity_ = g;
                cur_ = State();
                cur_.t = t_ns;
                cur_.q = between(mean * (1.0 / g), Vec3{0, 0, 1});
                cur_.w = gyro;
                initialised_ = true;
                initT_ = t_ns;
                store(cur_);
            } else {
                // Free fall or a dead sensor: start the window again.
                accelSum_ = Vec3();
                initSamples_ = 0;
                firstT_ = t_ns;
            }
        }
    } else {
        double dt = double(t_ns - lastT_) * 1e-9;
        Quat q0 = cur_.q;
        Vec3 wMid = (lastGyro_ + gyro) * 0.5;
        Quat q1 = normalized(q0 * expq(wMid * dt));
        Vec3 up{0, 0, gravity_};
        Vec3 a0 = rotate(q0, lastAccel_) - up, a1 = rotate(q1, accel) - up;
        Vec3 a = (a0 + a1) * 0.5;
        cur_.p = cur_.p + cur_.v * dt + a * (0.5 * dt * dt);
        cur_.v = cur_.v + a * dt;
        cur_.q = q1;
        cur_.w = gyro;
        cur_.t = t_ns;
        store(cur_);
    }
    lastT_ = t_ns;
    lastGyro_ = gyro;
    lastAccel_ = accel;
    return true;
}

void DeadReckoning::poseAt(int64_t t_ns, ag_pose *out) const {
    *out = ag_pose();
    out->t_ns = t_ns;
    out->q[3] = 1;
    out->health = AG_HEALTH_INITIALISING;
    if (!initialised_ || count_ == 0) return;

    State s;
    const State &newest = at(0);
    if (t_ns >= newest.t) {
        double dt = std::fmin(double(t_ns - newest.t) * 1e-9, kMaxExtrapolationS);
        s = newest;
        s.p = newest.p + newest.v * dt;
        s.q = normalized(newest.q * expq(newest.w * dt));
    } else if (t_ns <= at(count_ - 1).t) {
        s = at(count_ - 1);
    } else {
        // Binary search the ring for the two states around t.
        int lo = 0, hi = count_ - 1;  // at(lo).t >= t > at(hi).t ... narrow to neighbours
        while (hi - lo > 1) {
            int mid = (lo + hi) / 2;
            if (at(mid).t >= t_ns) lo = mid; else hi = mid;
        }
        const State &b = at(lo), &a = at(hi);
        double f = double(t_ns - a.t) / double(b.t - a.t);
        s.p = a.p + (b.p - a.p) * f;
        s.v = a.v + (b.v - a.v) * f;
        s.w = a.w + (b.w - a.w) * f;
        s.q = slerp(a.q, b.q, f);
    }
    out->p[0] = s.p.x; out->p[1] = s.p.y; out->p[2] = s.p.z;
    out->q[0] = s.q.x; out->q[1] = s.q.y; out->q[2] = s.q.z; out->q[3] = s.q.w;
    out->v[0] = s.v.x; out->v[1] = s.v.y; out->v[2] = s.v.z;
    out->w[0] = s.w.x; out->w[1] = s.w.y; out->w[2] = s.w.z;
    // An honest, crude uncertainty: open-loop drift grows with time since alignment. These are
    // not calibrated to any sensor; they only say "do not trust this for long".
    double age = std::fmax(0.0, double(t_ns - initT_) * 1e-9);
    double rotSd = 0.02 + 0.01 * age;            // rad
    double posSd = 0.01 + 0.5 * 0.1 * age * age; // m
    for (int i = 0; i < 3; ++i) {
        out->cov[i * 6 + i] = rotSd * rotSd;
        out->cov[(i + 3) * 6 + (i + 3)] = posSd * posSd;
    }
    // Inertial-only is never "good": the app must not treat this as a 6DoF fix.
    out->health = AG_HEALTH_DEGRADED;
}

}  // namespace ag
