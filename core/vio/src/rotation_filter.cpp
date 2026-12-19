// SPDX-License-Identifier: AGPL-3.0-or-later
#include "rotation_filter.hpp"

#include <algorithm>
#include <cmath>

#include "small_linalg.hpp"

namespace ag {
namespace {

// Every constant is a time, an angle, a fraction or a noise density meant to cover phone-grade
// sensors in general; none was measured on a device, and none is a sample count tied to a rate.
const int64_t kInitWindowNs = 250000000;       // gravity is averaged over this long before the first pose
const int kInitMinSamples = 5;
const double kGyroNoise = 1e-3;                // rad/s/sqrt(Hz), a generous bound (covers integration error too)
const double kBiasWalk = 5e-5;                 // rad/s^2/sqrt(Hz)
const double kTdWalk = 2e-5;                   // s/sqrt(s): the offset is nearly constant
const double kExtrinsicWalk = 2e-5;            // rad/sqrt(s)
const double kInitLevelSd = 0.1, kInitAttitudeSd = 1e-3, kInitBiasSd = 0.02, kInitTdSd = 0.03, kInitExtrinsicSd = 0.05;
const double kAccelSd = 0.03;                  // rad: how far specific force strays from "up" in gentle use
const double kAccelCorrS = 2.0;                // s: that error is slow, not white
const double kLevelWalkHeld = 2e-4;            // rad/sqrt(s): how fast the map may tilt while the camera holds it
const double kLevelWalkFree = 5e-3;            // rad/sqrt(s): and while only the gyro does
const double kAnchorSd = 5e-4;                 // rad: how well a frozen keyframe is known
const double kScaleSd = 0.06;                  // the camera's rotations against the gyro's: relative error, one sigma
const double kScaleWalk = 2e-3;                // 1/sqrt(s): how fast it wanders (it follows scene depth)
const double kCalibrationSd = 0.01;            // what is left after it, relative (distortion, depth structure)
const double kWhiteFloor = 1e-4;                // rad: white noise floor of one relative rotation
const double kMaxParallax = 0.12;               // translation over scene depth beyond which a keyframe is somewhere else
const double kParallaxSd = 0.05;               // rad of rotation error per unit of that ratio
const int64_t kDisplacedNs = 500000000;        // a keyframe found displaced is left alone this long
const double kTdMinRate = 0.15;                // rad/s: below it the time offset is not observable
const double kGate = 25.0;                     // chi-square bound on a visual innovation (3 degrees of freedom)
const int kMinShared = 10;                     // pairs needed for a relative rotation
const int kMinKeyframeFeatures = 15;
const double kNewKeyframeFov = 0.15, kMaxKeyframeFov = 0.35;  // of the smaller field of view
const int64_t kRetryNs = 250000000;            // between attempts to re-find one keyframe by geometry
const int64_t kKeyframeCooldownNs = 300000000; // between keyframes made because nothing matched
const int64_t kRejectNs = 1000000000;          // of refused visual updates before the filter starts over
const int64_t kGoodNs = 1000000000;            // a pose is "good" this long after a visual update
const double kMaxExtrapolationS = 0.1;
const double kPi = 3.14159265358979323846;
const double kDeg = kPi / 180.0;
const uint8_t kStrikesOut = 3;

uint64_t mix(int64_t id) {
    uint64_t x = uint64_t(id) * 0x9E3779B97F4A7C15ull;
    return x ^ (x >> 29);
}

}  // namespace

void RotationFilter::configure(const ag_camera &camera, Quat imuFromCamera, double tdGuessS) {
    camera_ = camera;
    qicConfig_ = normalized(imuFromCamera);
    tdConfig_ = tdGuessS;
    // The reported field of view sets how far apart keyframes may be.
    double fov[2] = {2 * std::atan(0.5 * camera.width / camera.fx), 2 * std::atan(0.5 * camera.height / camera.fy)};
    const double edge[4][2] = {{0, camera.cy}, {double(camera.width), camera.cy}, {camera.cx, 0}, {camera.cx, double(camera.height)}};
    for (int a = 0; a < 2; ++a) {
        double b0[3], b1[3];
        if (ag_camera_unproject(&camera, edge[2 * a], b0) == 1 && ag_camera_unproject(&camera, edge[2 * a + 1], b1) == 1) {
            double d = b0[0] * b1[0] + b0[1] * b1[1] + b0[2] * b1[2];
            fov[a] = std::acos(std::max(-1.0, std::min(1.0, d)));
        }
    }
    minFov_ = std::max(20 * kDeg, std::min(160 * kDeg, std::min(fov[0], fov[1])));
    reset();
}

void RotationFilter::reset() {
    head_ = count_ = 0;
    haveSample_ = initialised_ = false;
    firstT_ = lastT_ = initT_ = 0;
    lastGyro_ = accelSum_ = Vec3();
    initSamples_ = 0;
    gravity_ = 9.80665;
    align_ = qint_ = level_ = Quat();
    levelVar_ = 0;
    bias_ = Vec3();
    td_ = tdConfig_;
    qic_ = qicConfig_;
    for (int i = 0; i < kN; ++i)
        for (int j = 0; j < kN; ++j) P_[i][j] = 0;
    pendingHead_ = pendingCount_ = 0;
    clearKeyframes();
    lastVisualT_ = lastKeyframeT_ = rejectSince_ = 0;
    haveVisual_ = rejecting_ = lost_ = false;
    repeat_ = Vec3();
    repeatVar_ = 0;
    scale_ = 0;
    reference_ = -1;
    relocalisations_ = 0;
    visualUpdates_ = loopClosures_ = 0;
    scaleEma_ = 0;
    for (int i = 0; i < kBlacklist; ++i) blacklist_[i] = Strike();
    indexed_ = nullptr;
}

void RotationFilter::clearKeyframes() {
    reference_ = -1;
    for (int i = 0; i < kKeyframes; ++i) bank_[i].used = false;
}

int RotationFilter::keyframes() const {
    int n = 0;
    for (int i = 0; i < kKeyframes; ++i) n += bank_[i].used ? 1 : 0;
    return n;
}

double RotationFilter::tdSigmaS() const { return std::sqrt(std::max(0.0, P_[6][6])); }
bool RotationFilter::tdValid() const { return initialised_ && haveVisual_ && tdSigmaS() < 0.003; }
bool RotationFilter::gyroBiasValid() const {
    return initialised_ && haveVisual_ && std::max(P_[3][3], std::max(P_[4][4], P_[5][5])) < 1e-6;
}
bool RotationFilter::extrinsicValid() const {
    return initialised_ && haveVisual_ && std::max(P_[7][7], std::max(P_[8][8], P_[9][9])) < 1e-4;
}

const RotationFilter::Sample &RotationFilter::at(int back) const {
    return hist_[size_t((head_ - 1 - back + 2 * kHistory) % kHistory)];
}

// MARK: IMU

void RotationFilter::initialise(int64_t t_ns, Vec3 gyro) {
    Vec3 mean = accelSum_ * (1.0 / double(initSamples_));
    double g = norm(mean);
    if (!(g > 1.0)) {
        // Free fall or a dead sensor: start the window again.
        accelSum_ = Vec3();
        initSamples_ = 0;
        firstT_ = t_ns;
        return;
    }
    gravity_ = g;
    // The mean specific force is taken as "up". The head may be moving: the levelling variance says so.
    align_ = Quat();
    qint_ = Quat();
    for (int i = 0; i < kN; ++i)
        for (int j = 0; j < kN; ++j) P_[i][j] = 0;
    // The map frame is defined by this moment, so the attitude in it starts out known.
    P_[0][0] = P_[1][1] = P_[2][2] = kInitAttitudeSd * kInitAttitudeSd;
    level_ = between(mean * (1.0 / g), Vec3{0, 0, 1});
    levelVar_ = kInitLevelSd * kInitLevelSd;
    for (int i = 3; i < 6; ++i) P_[i][i] = kInitBiasSd * kInitBiasSd;
    P_[6][6] = kInitTdSd * kInitTdSd;
    for (int i = 7; i < 10; ++i) P_[i][i] = kInitExtrinsicSd * kInitExtrinsicSd;
    P_[13][13] = kScaleSd * kScaleSd;
    initialised_ = true;
    initT_ = t_ns;
    head_ = count_ = 0;
    Sample s;
    s.t = t_ns;
    s.q = qint_;
    s.w = gyro - bias_;
    hist_[size_t(head_)] = s;
    head_ = (head_ + 1) % kHistory;
    count_ = 1;
}

void RotationFilter::propagate(double dt, Vec3 w) {
    qint_ = normalized(qint_ * expq(w * dt));
    // Error dynamics (world-frame attitude error): theta' = theta - R * bias_error * dt.
    Mat3 R = toMat(normalized(align_ * qint_));
    double c = std::min(dt, 0.5);
    double row[3][kN];
    for (int i = 0; i < 3; ++i)
        for (int j = 0; j < kN; ++j)
            row[i][j] = P_[i][j] - c * (R.m[i * 3] * P_[3][j] + R.m[i * 3 + 1] * P_[4][j] + R.m[i * 3 + 2] * P_[5][j]);
    for (int i = 0; i < 3; ++i)
        for (int j = 0; j < kN; ++j) P_[i][j] = row[i][j];
    double col[kN][3];
    for (int j = 0; j < kN; ++j)
        for (int i = 0; i < 3; ++i)
            col[j][i] = P_[j][i] - c * (P_[j][3] * R.m[i * 3] + P_[j][4] * R.m[i * 3 + 1] + P_[j][5] * R.m[i * 3 + 2]);
    for (int j = 0; j < kN; ++j)
        for (int i = 0; i < 3; ++i) P_[j][i] = col[j][i];
    for (int i = 0; i < 3; ++i) P_[i][i] += kGyroNoise * kGyroNoise * c;
    for (int i = 3; i < 6; ++i) P_[i][i] += kBiasWalk * kBiasWalk * c;
    P_[6][6] += kTdWalk * kTdWalk * c;
    for (int i = 7; i < 10; ++i) P_[i][i] += kExtrinsicWalk * kExtrinsicWalk * c;
    // The visual scale wanders (it follows scene depth), within what it can plausibly be. It
    // must not be made to forget: a state that leaks hands whatever it stood for to the gyro
    // bias, which does not.
    if (P_[13][13] < kScaleSd * kScaleSd) P_[13][13] += kScaleWalk * kScaleWalk * c;
}

// A Kalman update with m <= 6 measurements: H is m x kN, R is m x m, r the innovation. Refused
// (false, nothing changed) if the innovation is beyond the chi-square gate.
bool RotationFilter::update(int m, const double *H, const double *R, const double *r, double gate) {
    double PHt[kN][6], S[36], Sinv[36];
    for (int i = 0; i < kN; ++i)
        for (int c = 0; c < m; ++c) {
            double s = 0;
            for (int j = 0; j < kN; ++j) s += P_[i][j] * H[c * kN + j];
            PHt[i][c] = s;
        }
    for (int a = 0; a < m; ++a)
        for (int c = 0; c < m; ++c) {
            double s = R[a * m + c];
            for (int j = 0; j < kN; ++j) s += H[a * kN + j] * PHt[j][c];
            S[a * m + c] = s;
        }
    for (int a = 0; a < m; ++a)
        for (int c = a + 1; c < m; ++c) S[a * m + c] = S[c * m + a] = 0.5 * (S[a * m + c] + S[c * m + a]);
    if (!invertSpd(S, m, Sinv)) return false;
    if (gate > 0) {
        double d2 = 0;
        for (int a = 0; a < m; ++a)
            for (int c = 0; c < m; ++c) d2 += r[a] * Sinv[a * m + c] * r[c];
        if (!(d2 <= gate)) return false;
    }
    double K[kN][6];
    for (int i = 0; i < kN; ++i)
        for (int c = 0; c < m; ++c) {
            double s = 0;
            for (int a = 0; a < m; ++a) s += PHt[i][a] * Sinv[a * m + c];
            K[i][c] = s;
        }
    double x[kN];
    for (int i = 0; i < kN; ++i) {
        double s = 0;
        for (int c = 0; c < m; ++c) s += K[i][c] * r[c];
        x[i] = s;
    }
    // Joseph form: P = (I - K H) P (I - K H)' + K R K'.
    double A[kN][kN], AP[kN][kN];
    for (int i = 0; i < kN; ++i)
        for (int j = 0; j < kN; ++j) {
            double s = i == j ? 1.0 : 0.0;
            for (int c = 0; c < m; ++c) s -= K[i][c] * H[c * kN + j];
            A[i][j] = s;
        }
    for (int i = 0; i < kN; ++i)
        for (int j = 0; j < kN; ++j) {
            double s = 0;
            for (int k = 0; k < kN; ++k) s += A[i][k] * P_[k][j];
            AP[i][j] = s;
        }
    for (int i = 0; i < kN; ++i)
        for (int j = i; j < kN; ++j) {
            double s = 0;
            for (int k = 0; k < kN; ++k) s += AP[i][k] * A[j][k];
            for (int a = 0; a < m; ++a)
                for (int c = 0; c < m; ++c) s += K[i][a] * R[a * m + c] * K[j][c];
            P_[i][j] = P_[j][i] = s;
        }
    applyCorrection(x);
    return true;
}

void RotationFilter::applyCorrection(const double *x) {
    align_ = normalized(expq(Vec3{x[0], x[1], x[2]}) * align_);
    bias_ = bias_ + Vec3{x[3], x[4], x[5]};
    td_ = std::max(-0.25, std::min(0.25, td_ + x[6]));
    qic_ = normalized(qic_ * expq(Vec3{x[7], x[8], x[9]}));
    repeat_ = repeat_ + Vec3{x[10], x[11], x[12]};
    scale_ = std::max(-0.3, std::min(0.3, scale_ + x[13]));
}

void RotationFilter::gravityUpdate(Vec3 accel, Vec3 w, double dt) {
    // The filter above works in the MAP frame, the one the keyframes are frozen in; the camera
    // cannot say which way is down. The accelerometer only levels the map: a two-angle estimate
    // of world-from-map, averaged for as long as the map holds, so brief accelerations of the
    // head wash out. It can never turn the heading.
    double c = std::min(dt, 0.5);
    bool held = haveVisual_ && lastT_ - lastVisualT_ < kGoodNs;
    double q = held ? kLevelWalkHeld : kLevelWalkFree;
    levelVar_ += q * q * c;
    double a = norm(accel);
    if (!(a > 0.5 * gravity_) || !(a < 1.5 * gravity_)) return;
    gravity_ += (a - gravity_) * std::min(1.0, c / 5.0);
    Vec3 m = rotate(normalized(level_ * align_ * qint_), accel * (1.0 / a));
    if (std::fabs(m.x) > 0.5 || std::fabs(m.y) > 0.5) return;
    double dev = std::fabs(a - gravity_) / gravity_;
    double sd = kAccelSd + 3.0 * dev + 0.05 * norm(w);
    double var = sd * sd * std::max(1.0, kAccelCorrS / std::max(c, 1e-4));
    double k = levelVar_ / (levelVar_ + var);
    // R * up_measured = (-theta_y, theta_x, 1) to first order in the levelling error theta.
    level_ = normalized(expq(Vec3{k * m.y, -k * m.x, 0}) * level_);
    levelVar_ *= 1 - k;
}

bool RotationFilter::pushImu(int64_t t_ns, Vec3 gyro, Vec3 accel) {
    if (!finite(gyro) || !finite(accel)) return false;
    if (haveSample_ && t_ns <= lastT_) return false;
    if (!haveSample_) {
        haveSample_ = true;
        firstT_ = t_ns;
    }
    if (!initialised_) {
        accelSum_ = accelSum_ + accel;
        ++initSamples_;
        if (t_ns - firstT_ >= kInitWindowNs && initSamples_ >= kInitMinSamples) initialise(t_ns, gyro);
    } else {
        double dt = double(t_ns - lastT_) * 1e-9;
        Vec3 w = (lastGyro_ + gyro) * 0.5 - bias_;
        propagate(dt, w);
        gravityUpdate(accel, gyro - bias_, dt);
        Sample s;
        s.t = t_ns;
        s.q = qint_;
        s.w = gyro - bias_;
        hist_[size_t(head_)] = s;
        head_ = (head_ + 1) % kHistory;
        if (count_ < kHistory) ++count_;
    }
    lastT_ = t_ns;
    lastGyro_ = gyro;
    if (initialised_) processPending();
    return true;
}

// Integration-frame orientation and rate at a time, from the IMU history. Between two samples
// the rate is taken as linear in time (second order); past the newest it is held, for a short while.
bool RotationFilter::historyAt(int64_t t_ns, Quat *q, Vec3 *w) const {
    if (!initialised_ || count_ == 0) return false;
    const Sample &newest = at(0);
    if (t_ns >= newest.t) {
        double dt = std::fmin(double(t_ns - newest.t) * 1e-9, kMaxExtrapolationS);
        *q = normalized(newest.q * expq(newest.w * dt));
        *w = newest.w;
        return true;
    }
    if (t_ns < at(count_ - 1).t) return false;
    int lo = 0, hi = count_ - 1;  // at(lo).t >= t >= at(hi).t
    while (hi - lo > 1) {
        int mid = (lo + hi) / 2;
        if (at(mid).t >= t_ns) lo = mid; else hi = mid;
    }
    const Sample &b = at(lo), &a = at(hi);
    double span = double(b.t - a.t) * 1e-9;
    double f = span > 0 ? double(t_ns - a.t) * 1e-9 / span : 0;
    Vec3 wt = a.w + (b.w - a.w) * f;
    *q = normalized(a.q * expq((a.w + wt) * (0.5 * f * span)));
    *w = wt;
    return true;
}

void RotationFilter::poseAt(int64_t t_ns, ag_pose *out) const {
    *out = ag_pose();
    out->t_ns = t_ns;
    out->q[3] = 1;
    out->health = AG_HEALTH_INITIALISING;
    Quat qi;
    Vec3 w;
    if (!initialised_) return;
    if (!historyAt(t_ns, &qi, &w)) {
        qi = at(count_ - 1).q;
        w = at(count_ - 1).w;
    }
    Quat q = normalized(level_ * align_ * qi);
    out->q[0] = q.x; out->q[1] = q.y; out->q[2] = q.z; out->q[3] = q.w;
    out->w[0] = w.x; out->w[1] = w.y; out->w[2] = w.z;
    // Attitude in the map (rotated into the world) plus how well the map is levelled.
    Mat3 L = toMat(level_);
    for (int i = 0; i < 3; ++i)
        for (int j = 0; j < 3; ++j) {
            double v = 0;
            for (int a = 0; a < 3; ++a)
                for (int b = 0; b < 3; ++b) v += L.m[i * 3 + a] * P_[a][b] * L.m[j * 3 + b];
            out->cov[i * 6 + j] = v;
        }
    out->cov[0] += levelVar_;
    out->cov[7] += levelVar_;
    // Position is not estimated by this filter: it is reported as the origin with a variance
    // that says "unknown".
    for (int i = 3; i < 6; ++i) out->cov[i * 6 + i] = 1e6;
    if (lost_) out->health = AG_HEALTH_LOST;
    else if (haveVisual_ && t_ns - lastVisualT_ < kGoodNs) out->health = AG_HEALTH_GOOD;
    else out->health = AG_HEALTH_DEGRADED;
}

// MARK: Frames

void RotationFilter::pushFrame(int64_t t_ns, int32_t count, const ag_feature *features, int featureBudget) {
    if (pendingCount_ == kPending) {
        // The IMU has stalled: the oldest waiting frame is given up.
        pendingHead_ = (pendingHead_ + 1) % kPending;
        --pendingCount_;
    }
    Frame &fr = pending_[size_t((pendingHead_ + pendingCount_) % kPending)];
    ++pendingCount_;
    fr.t = t_ns;
    fr.n = 0;
    int budget = std::max(8, std::min(featureBudget, kFrameFeatures));
    // Over budget: keep a fixed pseudo-random share of the track ids, so the same tracks are
    // kept from frame to frame.
    uint64_t keep = count > budget ? uint64_t(budget) * 4096u / uint64_t(count) : 4096u;
    for (int32_t i = 0; i < count && fr.n < kFrameFeatures; ++i) {
        if ((mix(features[i].id) >> 20) % 4096u >= keep) continue;
        double uv[2] = {features[i].u, features[i].v}, b[3];
        if (ag_camera_unproject(&camera_, uv, b) != 1) continue;
        fr.id[fr.n] = features[i].id;
        fr.f[fr.n] = Vec3{b[0], b[1], b[2]};
        ++fr.n;
    }
    indexed_ = nullptr;
    processPending();
}

void RotationFilter::processPending() {
    while (pendingCount_ > 0 && initialised_) {
        const Frame &fr = pending_[size_t(pendingHead_)];
        int64_t tc = fr.t - int64_t(std::llround(td_ * 1e9));
        if (tc > lastT_) break;  // the IMU has not reached this frame's capture time yet
        processFrame(fr);
        pendingHead_ = (pendingHead_ + 1) % kPending;
        --pendingCount_;
    }
}

void RotationFilter::indexFrame(const Frame &fr) {
    for (int i = 0; i < kSlots; ++i) slot_[i] = -1;
    for (int i = 0; i < fr.n; ++i) {
        size_t s = size_t(mix(fr.id[i]) % kSlots);
        while (slot_[s] >= 0) s = (s + 1) % kSlots;
        slot_[s] = int16_t(i);
    }
    indexed_ = &fr;
}

int RotationFilter::frameIndexOf(int64_t id) const {
    size_t s = size_t(mix(id) % kSlots);
    while (slot_[s] >= 0) {
        if (indexed_->id[slot_[s]] == id) return slot_[s];
        s = (s + 1) % kSlots;
    }
    return -1;
}

bool RotationFilter::blacklisted(int64_t id) const {
    const Strike &s = blacklist_[size_t(mix(id) % kBlacklist)];
    return s.id == id && s.n >= kStrikesOut;
}

void RotationFilter::strike(int64_t id) {
    Strike &s = blacklist_[size_t(mix(id) % kBlacklist)];
    if (s.id != id) { s.id = id; s.n = 0; }
    if (s.n < 255) ++s.n;
}

Quat RotationFilter::keyframeOrientation(const Keyframe &k) const {
    // The keyframe's capture time moves with the time-offset estimate; follow it to first order.
    return normalized(k.q * expq(k.w * (k.td - td_)));
}

int RotationFilter::sharedCount(const Keyframe &k) const {
    int n = 0;
    for (int i = 0; i < k.n; ++i)
        if (k.strikes[i] < kStrikesOut && frameIndexOf(k.id[i]) >= 0) ++n;
    return n;
}

// Pairs by track id. rel is keyframe-camera-from-current-camera as predicted.
int RotationFilter::idPairs(const Keyframe &k, const Frame &fr, Quat rel, int *ki, Vec3 *b, Vec3 *g) const {
    int n = 0;
    for (int i = 0; i < k.n && n < kMaxPairs; ++i) {
        if (k.strikes[i] >= kStrikesOut) continue;
        int j = frameIndexOf(k.id[i]);
        if (j < 0) continue;
        ki[n] = i;
        b[n] = k.b[i];
        g[n] = rotate(rel, fr.f[j]);
        ++n;
    }
    return n;
}

// Pairs by geometry: mutual nearest neighbours within the gate that are clearly nearer than the
// runner-up. Used when the track ids have changed since the keyframe was made.
int RotationFilter::geometricPairs(const Keyframe &k, const Frame &fr, Quat rel, double gate, int *ki, int *fi, Vec3 *b, Vec3 *g) const {
    int bestForK[kKeyframeFeatures];
    double bestDotForK[kKeyframeFeatures];
    for (int i = 0; i < k.n; ++i) { bestForK[i] = -1; bestDotForK[i] = -2; }
    int bestForF[kFrameFeatures];
    double second[kFrameFeatures], first[kFrameFeatures];
    Vec3 rotated[kFrameFeatures];
    for (int j = 0; j < fr.n; ++j) {
        bestForF[j] = -1;
        first[j] = second[j] = -2;
        if (blacklisted(fr.id[j])) continue;
        Vec3 gj = rotate(rel, fr.f[j]);
        rotated[j] = gj;
        for (int i = 0; i < k.n; ++i) {
            if (k.strikes[i] >= kStrikesOut) continue;
            double d = dot(gj, k.b[i]);
            if (d > first[j]) { second[j] = first[j]; first[j] = d; bestForF[j] = i; } else if (d > second[j]) second[j] = d;
            if (d > bestDotForK[i]) { bestDotForK[i] = d; bestForK[i] = j; }
        }
    }
    int n = 0;
    for (int j = 0; j < fr.n && n < kMaxPairs; ++j) {
        int i = bestForF[j];
        if (i < 0 || bestForK[i] != j) continue;
        // Chord lengths stand in for angles (they are small).
        double a1 = std::sqrt(std::max(0.0, 2 - 2 * first[j])), a2 = std::sqrt(std::max(0.0, 2 - 2 * second[j]));
        if (a1 > gate || a1 > 0.6 * a2) continue;
        ki[n] = i;
        fi[n] = j;
        b[n] = k.b[i];
        g[n] = rotated[j];
        ++n;
    }
    return n;
}

// Re-find a keyframe whose tracks have gone: match by geometry, check the match with the robust
// solve, and hand the keyframe the current track ids.
bool RotationFilter::relink(Keyframe &k, const Frame &fr, Quat rel) {
    double sd = std::sqrt(std::max(0.0, P_[0][0] + P_[1][1] + P_[2][2]));
    double gate = std::min(5 * kDeg, 1.5 * kDeg + 3 * sd);
    int ki[kMaxPairs], fi[kMaxPairs];
    Vec3 b[kMaxPairs], g[kMaxPairs];
    uint8_t flags[kMaxPairs];
    int n = geometricPairs(k, fr, rel, gate, ki, fi, b, g);
    if (n < kMinShared) return false;
    RelativeRotation rr = solveRelativeRotation(b, g, n, flags);
    if (!rr.ok || rr.inliers < kMinShared || rr.inliers * 2 < n) return false;
    if (norm(rr.delta) > gate || norm(rr.tau) > kMaxParallax) return false;
    // Chance matches fit loosely: a real re-find fits about as well as tracked pairs do.
    if (scaleEma_ > 0 && rr.scale > 4 * scaleEma_) return false;
    for (int i = 0; i < n; ++i) {
        if (flags[i] != kPairInlier) continue;
        k.id[ki[i]] = fr.id[fi[i]];
        k.strikes[ki[i]] = 0;
    }
    return true;
}

// One visual measurement: the rotation between a keyframe's view and the current one.
bool RotationFilter::measure(Keyframe &k, int64_t fr_t, Vec3 wc, int n, const int *ki, const Vec3 *b, Vec3 *g, Quat rel, double alpha) {
    uint8_t flags[kMaxPairs];
    RelativeRotation rr = solveRelativeRotation(b, g, n, flags);
    if (!rr.ok) return false;
    for (int i = 0; i < n; ++i) {
        if (flags[i] != kPairOutlier) continue;
        // A pair that keeps disagreeing is something that moves (a hand) or a bad track.
        if (k.strikes[ki[i]] < 255) ++k.strikes[ki[i]];
        strike(k.id[ki[i]]);
    }
    if (rr.inliers < kMinShared || rr.inliers * 3 < n) return false;
    // The user has moved since this keyframe was made: what it shows is seen from somewhere
    // else now, and a rotation measured against it is not to be trusted. Leave it for a while;
    // the caller makes a keyframe here.
    parallax_ = norm(rr.tau);
    if (parallax_ > kMaxParallax) { k.skipUntil = fr_t + kDisplacedNs; displaced_ = true; return false; }

    // delta = E' R_K' theta - (R0 E' w_c - E' w_K) dtd + (R0 - I) phi, with E = IMU-from-camera,
    // R_K the keyframe's map-from-IMU, R0 the predicted keyframe-camera-from-current-camera.
    Mat3 Et = transpose(toMat(qic_));
    Mat3 RKt = transpose(toMat(keyframeOrientation(k)));
    Mat3 R0 = toMat(rel);
    Mat3 Hth = Et * RKt;
    // The time offset shows only through the head's rate; below a rate any head exceeds when it
    // moves at all, the term is noise-fitting, and is left out.
    bool moving = norm(wc) > kTdMinRate || norm(k.w) > kTdMinRate;
    Vec3 htd = moving ? (Et * k.w) - (R0 * (Et * wc)) : Vec3();
    double H[3 * kN];
    for (int i = 0; i < 3 * kN; ++i) H[i] = 0;
    const double htdv[3] = {htd.x, htd.y, htd.z};
    for (int r = 0; r < 3; ++r) {
        for (int c = 0; c < 3; ++c) {
            H[r * kN + c] = Hth.m[r * 3 + c];
            H[r * kN + 7 + c] = R0.m[r * 3 + c] - (r == c ? 1.0 : 0.0);
        }
        H[r * kN + 6] = htdv[r];
    }
    // What repeats from frame to frame is carried as state, in two parts.
    // First, a scale: the camera reports rotations a few percent larger or smaller than the
    // gyro does, because the reported focal length is a little off and because a camera on a
    // lever arm from the neck also moves sideways when the head turns. Its error is that
    // fraction of the whole rotation from the keyframe, whichever keyframe it is.
    Vec3 rho = logq(normalized(expq(rr.delta) * rel));
    double measuredAlpha = std::max(alpha, norm(rho));
    const double rhov[3] = {rho.x, rho.y, rho.z};
    for (int r = 0; r < 3; ++r) H[r * kN + 13] = rhov[r];
    // Second, the error of the keyframe itself: a constant for as long as the keyframe is the
    // reference. A keyframe just made from this state is its clone (see addKeyframe): the two
    // errors are the same error, and measuring one against the other says how the head turned
    // since, not where it points. A keyframe come back to is taken as independent, with the
    // variance it was frozen with.
    repeatVar_ = kAnchorSd * kAnchorSd + kCalibrationSd * kCalibrationSd * measuredAlpha * measuredAlpha + kParallaxSd * kParallaxSd * parallax_ * parallax_;
    int index = int(&k - bank_);
    if (index != reference_) {
        reference_ = index;
        repeat_ = Vec3();
        for (int i = 10; i < 13; ++i)
            for (int j = 0; j < kN; ++j) P_[i][j] = P_[j][i] = 0;
        for (int i = 10; i < 13; ++i) P_[i][i] = repeatVar_ + k.var;
    } else if (repeatVar_ > repeatVarApplied_) {
        // The view has moved further from the keyframe: what it adds may have grown with it.
        for (int i = 10; i < 13; ++i) P_[i][i] += repeatVar_ - repeatVarApplied_;
    }
    repeatVarApplied_ = repeatVar_;
    for (int r = 0; r < 3; ++r) H[r * kN + 10 + r] = 1;
    // The white part: what the solve says, with a floor no front-end beats.
    double R[9];
    for (int i = 0; i < 9; ++i) R[i] = rr.cov[i];
    R[0] += kWhiteFloor * kWhiteFloor; R[4] += kWhiteFloor * kWhiteFloor; R[8] += kWhiteFloor * kWhiteFloor;
    const double r[3] = {rr.delta.x - repeat_.x - scale_ * rho.x, rr.delta.y - repeat_.y - scale_ * rho.y, rr.delta.z - repeat_.z - scale_ * rho.z};
    if (!update(3, H, R, r, kGate)) return false;
    // The attitude cannot be known better than the keyframe it was measured against.
    for (int i = 0; i < 3; ++i) P_[i][i] = std::max(P_[i][i], k.var);
    scaleEma_ = scaleEma_ > 0 ? scaleEma_ + 0.05 * (rr.scale - scaleEma_) : rr.scale;
    return true;
}

int RotationFilter::freeSlot() const {
    for (int i = 0; i < kKeyframes; ++i)
        if (!bank_[i].used) return i;
    int slot = 0;
    for (int i = 1; i < kKeyframes; ++i)
        if (bank_[i].lastUsed < bank_[slot].lastUsed) slot = i;
    return slot;
}

void RotationFilter::addKeyframe(int slot, const Frame &fr, Quat qc, Vec3 wc, int64_t tCapture, double tdUsed) {
    Keyframe &k = bank_[slot];
    int n = 0;
    for (int i = 0; i < fr.n; ++i) n += blacklisted(fr.id[i]) ? 0 : 1;
    if (n < kMinKeyframeFeatures) return;  // an existing keyframe in this slot is kept
    k.n = 0;
    for (int i = 0; i < fr.n && k.n < kKeyframeFeatures; ++i) {
        if (blacklisted(fr.id[i])) continue;
        k.id[k.n] = fr.id[i];
        k.b[k.n] = fr.f[i];
        k.strikes[k.n] = 0;
        ++k.n;
    }
    k.used = true;
    k.tCapture = tCapture;
    k.lastUsed = fr.t;
    k.retryAt = 0;
    k.skipUntil = 0;
    k.q = qc;
    k.w = wc;
    k.td = tdUsed;  // the time offset its capture time was computed with
    // Frozen with what is known of the attitude now. (Its capture time is followed through k.w.)
    k.var = attitudeVar();
    lastKeyframeT_ = fr.t;
    // The new keyframe becomes the reference, as a clone of the state: its error o, seen in a
    // measurement, is -H theta with H = E' R_K', plus the anchor noise.
    Mat3 Hk = transpose(toMat(qic_)) * transpose(toMat(qc));
    double HP[3][kN];
    for (int i = 0; i < 3; ++i)
        for (int j = 0; j < kN; ++j) {
            double v = 0;
            for (int c = 0; c < 3; ++c) v -= Hk.m[i * 3 + c] * P_[c][j];
            HP[i][j] = v;
        }
    for (int i = 0; i < 3; ++i)
        for (int j = 0; j < kN; ++j) P_[10 + i][j] = P_[j][10 + i] = HP[i][j];
    for (int i = 0; i < 3; ++i)
        for (int j = 0; j < 3; ++j) {
            double v = 0;
            for (int c = 0; c < 3; ++c) v -= HP[i][c] * Hk.m[j * 3 + c];
            P_[10 + i][10 + j] = v + (i == j ? kAnchorSd * kAnchorSd : 0.0);
        }
    repeat_ = Vec3();
    repeatVarApplied_ = kAnchorSd * kAnchorSd;
    reference_ = slot;
}

void RotationFilter::relocalise(int64_t t_ns) {
    // The camera and the state have disagreed for a while: stop trusting the heading and the
    // keyframes, keep going on the gyro, and say so.
    clearKeyframes();
    double add = 5 * kDeg;
    for (int i = 0; i < 3; ++i) P_[i][i] += add * add;
    for (int i = 3; i < 6; ++i) P_[i][i] += 0.005 * 0.005;
    rejecting_ = false;
    lost_ = true;
    ++relocalisations_;
    lastKeyframeT_ = t_ns - kKeyframeCooldownNs;
}

void RotationFilter::processFrame(const Frame &fr) {
    double tdUsed = td_;
    int64_t tc = fr.t - int64_t(std::llround(tdUsed * 1e9));
    Quat qi;
    Vec3 wc;
    if (!historyAt(tc, &qi, &wc) || tc > lastT_) return;
    indexFrame(fr);
    Quat qCam = normalized(align_ * qi * qic_);
    double alphaNew = kNewKeyframeFov * minFov_, alphaMax = kMaxKeyframeFov * minFov_;

    int best = -1;
    double bestAlpha = 1e9;
    Quat bestRel;
    for (int i = 0; i < kKeyframes; ++i) {
        if (!bank_[i].used || bank_[i].skipUntil > fr.t) continue;
        Quat rel = normalized(conj(normalized(keyframeOrientation(bank_[i]) * qic_)) * qCam);
        double a = norm(logq(rel));
        if (a < bestAlpha) { bestAlpha = a; best = i; bestRel = rel; }
    }

    int ki[kMaxPairs];
    Vec3 b[kMaxPairs], g[kMaxPairs];
    bool measured = false, attempted = false;
    double usedAlpha = 0;
    displaced_ = false;
    parallax_ = 0;
    int reanchor = -1;
    if (best >= 0 && bestAlpha < alphaMax) {
        Keyframe &k = bank_[best];
        int n = idPairs(k, fr, bestRel, ki, b, g);
        if ((n < kMinShared || n * 4 < k.n) && fr.t >= k.retryAt) {
            if (relink(k, fr, bestRel)) {
                ++loopClosures_;
                n = idPairs(k, fr, bestRel, ki, b, g);
            } else {
                k.retryAt = fr.t + kRetryNs;
            }
        }
        if (n >= kMinShared) {
            attempted = true;
            // Arriving at a keyframe knowing the attitude much better than when it was frozen:
            // it will be frozen again, from this frame.
            bool better = 4 * attitudeVar() < k.var && bestAlpha < 0.5 * alphaNew;
            measured = measure(k, fr.t, wc, n, ki, b, g, bestRel, bestAlpha);
            if (measured) { usedAlpha = bestAlpha; k.lastUsed = fr.t; if (better) reanchor = best; }
        }
    }
    if (!measured) {
        // Otherwise the keyframe that still shares the most tracks, however far it is.
        int fb = -1, fbN = 0;
        for (int i = 0; i < kKeyframes; ++i) {
            if (!bank_[i].used || i == best || bank_[i].skipUntil > fr.t) continue;
            int c = sharedCount(bank_[i]);
            if (c > fbN) { fbN = c; fb = i; }
        }
        if (fb >= 0 && fbN >= kMinShared) {
            Keyframe &k = bank_[fb];
            Quat rel = normalized(conj(normalized(keyframeOrientation(k) * qic_)) * qCam);
            double a = norm(logq(rel));
            int n = idPairs(k, fr, rel, ki, b, g);
            attempted = true;
            measured = measure(k, fr.t, wc, n, ki, b, g, rel, a);
            if (measured) { usedAlpha = a; k.lastUsed = fr.t; }
        }
    }

    if (measured) {
        haveVisual_ = true;
        lastVisualT_ = fr.t;
        rejecting_ = false;
        lost_ = false;
        ++visualUpdates_;
    } else if (attempted && !displaced_) {
        if (!rejecting_) { rejecting_ = true; rejectSince_ = fr.t; }
        else if (fr.t - rejectSince_ > kRejectNs) relocalise(fr.t);
    }

    // A new keyframe when the view has turned away from the one in use, when the user has moved
    // away from where it was made, or when nothing could be measured for a while.
    bool want = measured ? (usedAlpha > alphaNew || parallax_ > 0.5 * kMaxParallax) : (keyframes() == 0 || displaced_ || fr.t - lastKeyframeT_ > kKeyframeCooldownNs);
    // The state may just have been corrected: a keyframe takes the corrected orientation.
    if (want) addKeyframe(freeSlot(), fr, normalized(align_ * qi), wc, tc, tdUsed);
    else if (reanchor >= 0) addKeyframe(reanchor, fr, normalized(align_ * qi), wc, tc, tdUsed);
}

}  // namespace ag
