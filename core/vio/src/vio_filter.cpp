// SPDX-License-Identifier: AGPL-3.0-or-later
#include "vio_filter.hpp"

#include <algorithm>
#include <cmath>

#include "small_linalg.hpp"

namespace ag {
namespace {

// Every constant is a time, an angle, a length, a fraction or a noise density meant to cover
// phone-grade sensors and lenses in general. None was measured on a device and none is a sample
// count tied to a rate.
const double kGravity = 9.80665;               // m/s^2
const int64_t kInitWindowNs = 250000000;       // the accelerometer is averaged this long for the first "up"
const int kInitMinSamples = 5;
const double kGyroNoise = 1e-3;                // rad/s/sqrt(Hz), a generous bound
const double kAccelNoise = 6e-3;               // m/s^2/sqrt(Hz), a generous bound
const double kGyroBiasWalk = 5e-5;             // rad/s^2/sqrt(Hz)
const double kAccelBiasWalk = 1e-3;            // m/s^3/sqrt(Hz)
const double kTdWalk = 2e-5;                   // s/sqrt(s)
const double kExtrinsicRotWalk = 2e-5;         // rad/sqrt(s)
const double kExtrinsicPosWalk = 1e-5;         // m/sqrt(s)
const double kIntrinsicWalk = 1e-5;            // relative/sqrt(s)
// Prior widths (one sigma) of what the platform reports and of the start.
const double kTiltSd = 0.05, kGaugeSd = 1e-4, kVelocitySd = 0.2;
const double kKappaStart = 1.0, kKappaSd = 1.5, kKappaMin = 0.01;
// Start-up (before metric scale is known)
const double kFreeAccel = 1.0;                 // map units/s^2/sqrt(Hz): the head's acceleration as noise while the accelerometer is not used
const double kAlignWindowS = 4.0, kAlignMinSpanS = 1.0, kAlignSpacingS = 0.02;
const int kAlignMinFrames = 16;
const double kAlignRelSd = 0.05;               // the scale found must be this sharp (relative, one sigma, as the fit sees it)
// The fit's rows are running double integrals from one start, so their errors are correlated
// (an integrated random walk), not white. Least squares then understates its own uncertainty by
// a factor that depends on the motion. The variance the filter is told is corrected by the
// residuals' own lag-one correlation (an effective number of independent rows), never by less
// than kAlignInflate and at most by kAlignMaxInflate (both factors on the sigma).
const double kAlignInflate = 3.0, kAlignMaxInflate = 30.0;
const double kAlignedTiltSd = 0.01;            // rad, floor of the tilt uncertainty after the fit
// A point this many times further than the map's running depth (see assess()): most of the map
// there and translation is not seen, so scale is not known (degraded); that long and the map
// is given up (lost, found again). A relative depth, not a distance: no room size is assumed.
const double kBlindDepthRatio = 1.0 / 3.0;
const int64_t kBlindLostNs = 5000000000;
const double kMapDepthTauS = 10.0;              // s: how slowly the running depth follows the map
const double kLeverF = 4.0;                    // F statistic the free lever arm must reach in the start-up fit
const double kScaleDriftFloor = 0.03;
const int64_t kScaleLookbackNs = 3000000000;          // relative: scale moves this much without saying anything
const int64_t kScaleSampleNs = 250000000;            // spacing of the scale history the drift is tested against
const double kKappaWalk = 2e-3;                // relative/sqrt(s): the map's own unit creeps as landmarks come and go
const double kGyroBiasSd = 0.02, kAccelBiasSd = 0.1, kTdSd = 0.03;
const double kExtrinsicRotSd = 0.05, kExtrinsicPosSd = 0.04;
const double kFocalSd = 0.04, kCentreSd = 0.015;   // relative; of the image width
const double kRadtanSd[4] = {0.05, 0.01, 0.002, 0.002};
const double kFisheyeSd[4] = {0.05, 0.01, 0.003, 0.001};
const double kTdBound = 0.1;                   // s
const double kBoundSigmas = 3.0;               // an intrinsic stays within this many prior sigmas
// Landmarks
// Depth of a new point, in map units. The first point of a map defines the unit: inverse depth
// one (kRhoUnitSd is only there to keep the arithmetic regular). Every later point gets the
// mean inverse depth of the map's points, give or take an individual spread (kRhoSpread,
// relative), and is correlated with them. So no point brings information about metric scale.
// A restart starts a new map with a new unit in the same way (metric scale is found again).
const double kRhoUnitSd = 0.05, kRhoSpread = 0.7;
const double kRhoMin = 1e-3;
const double kBearingSd = 0.3;                 // prior width of a new landmark's image-plane coordinates
const double kMinForward = 0.15;               // a new landmark must be this far in front (z of the unit bearing)
const double kGate = 13.8;                     // chi-square, 2 degrees of freedom, 99.9%
const int64_t kProbationNs = 250000000;
const int kProbationHits = 3;
// A landmark refused on consecutive frames for this long (and at least this many frames) is
// dropped and its track refused: a time, so that a 60 Hz camera does not lose its map faster
// than a 24 Hz one.
const int64_t kStrikeNs = 60000000, kProbationStrikeNs = 30000000;
const int kStrikesOut = 3, kProbationStrikesOut = 2;
// Pixel noise bounds, in pixels of a 640-wide image: scaled to the image the device delivers
// (pixelScale_), so that the same angular noise means the same thing at any resolution.
const double kPixelSdStart = 1.0, kPixelSdMin = 0.2, kPixelSdMax = 4.0, kPixelSdTau = 2.0;  // px, px, px, s
const double kPixelRefWidth = 640.0;
const int64_t kPendingNs = 500000000;          // a frame waits at most this long (behind the newest) for the IMU
// Memory of landmarks that left
const double kRememberRelDepth = 0.25;         // only points whose depth is known this well
const double kRecallRadiusSigmas = 3.0, kRecallRadiusMin = 3.0;  // px (of a 640-wide image)
const int kRecallHits = 3;
const bool kRecall = false;
// Stillness
const double kStillPixelSigmas = 2.5;          // median landmark shift, in pixel sigmas, that still counts as still
const double kStillGyro = 0.05;                // rad/s
const int64_t kStillNs = 500000000;
const double kStillVelocityDensity = 0.01;     // m/s/sqrt(Hz) of the zero-velocity pseudo-measurement
// Health
const int kMinTracked = 5;
const double kScaleSdGood = 0.05;
const int64_t kDegradedNs = 300000000, kLostNs = 1500000000, kRejectNs = 700000000;
const double kMaxExtrapolationS = 0.1;
const double kMaxMedianDepthM = 200.0;         // m: the middle of a map further than this is not a place a head is in
const double kMaxHeadSpeed = 3.0;             // m/s: faster than a person walking briskly while wearing it
const int kGridX = 8, kGridY = 6;

Mat3 skew(Vec3 a) {
    Mat3 m;
    m.m[0] = 0; m.m[1] = -a.z; m.m[2] = a.y;
    m.m[3] = a.z; m.m[4] = 0; m.m[5] = -a.x;
    m.m[6] = -a.y; m.m[7] = a.x; m.m[8] = 0;
    return m;
}
Mat3 add(const Mat3 &a, const Mat3 &b, double s) {
    Mat3 r;
    for (int i = 0; i < 9; ++i) r.m[i] = a.m[i] + s * b.m[i];
    return r;
}
// J (2x3) times M (3x3), into out (2x3).
void mul23(const double J[2][3], const Mat3 &M, double out[2][3]) {
    for (int a = 0; a < 2; ++a)
        for (int c = 0; c < 3; ++c) out[a][c] = J[a][0] * M.m[c] + J[a][1] * M.m[3 + c] + J[a][2] * M.m[6 + c];
}
bool project(const ag_camera &cam, Vec3 h, double uv[2]) {
    double pt[3] = {h.x, h.y, h.z};
    return ag_camera_project(&cam, pt, uv) == 1;
}
uint64_t mix(int64_t id) {
    uint64_t x = uint64_t(id) * 0x9E3779B97F4A7C15ull;
    return x ^ (x >> 29);
}
double seconds(int64_t ns) { return double(ns) * 1e-9; }

// One step of the error-state transition applied to the rows of a 16 x 16 matrix. Rf: specific
// force in the world; a: acceleration in the world (both metric); kappa: map units per metre.
void applyF(double M[16][16], double dt, const Mat3 &R, Vec3 Rf, Vec3 a, double kappa) {
    double h = 0.5 * dt * dt;
    for (int c = 0; c < 16; ++c) {
        Vec3 th{M[0][c], M[1][c], M[2][c]}, p{M[3][c], M[4][c], M[5][c]}, v{M[6][c], M[7][c], M[8][c]};
        Vec3 bg{M[9][c], M[10][c], M[11][c]}, ba{M[12][c], M[13][c], M[14][c]};
        Vec3 Rbg = R * bg;
        // Error of the acceleration in map units: tilt, accelerometer bias, and the scale itself.
        Vec3 da = (cross(th, Rf) - R * ba) * kappa + a * M[15][c];
        Vec3 nth = th - Rbg * dt;
        Vec3 np = p + v * dt + da * h;
        Vec3 nv = v + da * dt;
        M[0][c] = nth.x; M[1][c] = nth.y; M[2][c] = nth.z;
        M[3][c] = np.x; M[4][c] = np.y; M[5][c] = np.z;
        M[6][c] = nv.x; M[7][c] = nv.y; M[8][c] = nv.z;
    }
}

}  // namespace

// MARK: Setup


void VioFilter::configure(const ag_camera &camera, Quat imuFromCameraQ, Vec3 imuFromCameraP, double tdGuessS) {
    cam0_ = camera;
    qicConfig_ = normalized(imuFromCameraQ);
    picConfig_ = imuFromCameraP;
    tdConfig_ = tdGuessS;
    reset();
}

void VioFilter::reset() {
    ringHead_ = ringCount_ = 0;
    haveSample_ = gravityKnown_ = started_ = false;
    firstT_ = lastT_ = 0;
    accelSum_ = Vec3();
    initSamples_ = 0;
    nav_ = Nav();
    kappa_ = kKappaStart;
    bg_ = ba_ = Vec3();
    td_ = tdConfig_;
    qic_ = qicConfig_;
    pic_ = picConfig_;
    for (int i = 0; i < 8; ++i) intr_[i] = 0;
    cam_ = cam0_;
    const double *dist = cam0_.model == AG_CAMERA_KANNALA_BRANDT ? kFisheyeSd : kRadtanSd;
    intrSd_[0] = intrSd_[1] = kFocalSd;
    intrSd_[2] = intrSd_[3] = kCentreSd;
    for (int i = 0; i < 4; ++i) intrSd_[4 + i] = dist[i];
    for (int j = 0; j < kMaxLandmarks; ++j) lm_[j] = Landmark();
    for (int i = 0; i < kN * kN; ++i) P_[i] = 0;
    slotLimit_ = kMinLandmarks;
    n_ = kBase + 3 * slotLimit_;
    tf_ = 0;
    curW_ = curF_ = Vec3();
    for (int i = 0; i < kNav; ++i)
        for (int j = 0; j < kNav; ++j) { Phi_[i][j] = i == j ? 1 : 0; Qa_[i][j] = 0; }
    accDt_ = 0;
    aligned_ = false;
    alignHead_ = alignCount_ = 0;
    acc_ = Align();
    for (int i = 0; i < 9; ++i) acc_.m1.m[i] = acc_.m2.m[i] = 0;
    pendingHead_ = pendingCount_ = 0;
    budget_ = kMaxLandmarks;
    indexed_ = nullptr;
    for (int i = 0; i < kBlacklist; ++i) blacklist_[i] = 0;
    for (int i = 0; i < kMemory; ++i) memory_[i] = Memory();
    memoryNext_ = 0;
    for (int i = 0; i < kCandidates; ++i) cand_[i] = Candidate();
    pixelScale_ = cam0_.width > 0 ? double(cam0_.width) / kPixelRefWidth : 1.0;
    pixelSd_ = kPixelSdStart * pixelScale_;
    framesDropped_ = 0;
    stillSince_ = 0;
    still_ = false;
    health_ = AG_HEALTH_INITIALISING;
    lastVisualT_ = startT_ = rejectSince_ = lastFrameT_ = 0;
    rejecting_ = false;
    scaleSd_ = 1.0;
    travel_ = 0;
    origin_ = Vec3();
    scaleHistHead_ = scaleHistCount_ = 0;
    scaleUnsureUntil_ = 0;
    haveAnchor_ = haveLastGood_ = false;
    blindSince_ = -1;
    mapDepthT_ = 0;
    trusted_ = 0;
    restarts_ = 0;
    visualUpdates_ = recalls_ = zeroVelocityUpdates_ = 0;
}

// The prior covariance. navOnly: attitude, position, velocity and landmarks start over; what was
// learned about the device (biases, time offset, extrinsic, intrinsics) is kept.
void VioFilter::priors(bool navOnly) {
    for (int i = 0; i < kN; ++i)
        for (int j = 0; j < kN; ++j) {
            bool keep = navOnly && i >= iBg && i < kBase && j >= iBg && j < kBase;
            if (!keep) P_[i * kN + j] = 0;
        }
    auto set = [this](int i, double sd) { P_[i * kN + i] = sd * sd; };
    // Attitude error is in the world frame: tilt about x and y, heading about z (a free choice).
    set(iTh, kTiltSd); set(iTh + 1, kTiltSd); set(iTh + 2, kGaugeSd);
    for (int k = 0; k < 3; ++k) { set(iP + k, kGaugeSd); set(iV + k, kVelocitySd * kappa_); }
    if (navOnly) {
        // Whatever made it lose track may have been a wrong bias: let them move again.
        for (int k = 0; k < 3; ++k) {
            P_[(iBg + k) * kN + iBg + k] += 0.25 * kGyroBiasSd * kGyroBiasSd;
            P_[(iBa + k) * kN + iBa + k] += 0.25 * kAccelBiasSd * kAccelBiasSd;
        }
        return;
    }
    for (int k = 0; k < 3; ++k) {
        set(iBg + k, kGyroBiasSd); set(iBa + k, kAccelBiasSd);
        set(iExR + k, kExtrinsicRotSd); set(iExP + k, kExtrinsicPosSd);
    }
    set(iTd, kTdSd);
    set(iK, kKappaSd);
    for (int k = 0; k < 8; ++k) set(iIn + k, intrSd_[k]);
}

void VioFilter::startNav(int64_t t) {
    Vec3 up = accelSum_ * (1.0 / double(std::max(1, initSamples_)));
    double g = norm(up);
    nav_ = Nav();
    if (g > 1.0) nav_.q = between(up * (1.0 / g), Vec3{0, 0, 1});
    priors(false);
    tf_ = t;
    valueAt(t, &curW_, &curF_);
    started_ = true;
    startT_ = lastVisualT_ = t;
    origin_ = nav_.p;
    travel_ = 0;
    health_ = AG_HEALTH_INITIALISING;
}

// Start over where it is: the pose is kept as the new origin of uncertainty, the map is dropped.
void VioFilter::restart(int64_t t) {
    for (int j = 0; j < kMaxLandmarks; ++j) lm_[j] = Landmark();
    for (int i = 0; i < kCandidates; ++i) cand_[i] = Candidate();
    for (int i = 0; i < kMemory; ++i) memory_[i] = Memory();
    nav_.v = Vec3();
    if (!finiteState()) {
        // Nothing to keep.
        Nav keep;
        nav_ = keep;
        kappa_ = kKappaStart;
            bg_ = ba_ = Vec3();
        td_ = tdConfig_;
        qic_ = qicConfig_;
        pic_ = picConfig_;
        for (int i = 0; i < 8; ++i) intr_[i] = 0;
        cam_ = cam0_;
        priors(false);
        // The heading was reset with the attitude: a position from the old map (where it last
        // was good, or an anchor not yet used) no longer relates to the new one.
        haveLastGood_ = haveAnchor_ = false;
    } else {
        priors(true);
        if (aligned_ && haveLastGood_) { restartAnchor_ = lastGood_; haveAnchor_ = true; }
        haveLastGood_ = false;
        // Until scale is found again the state's position is the camera's (no lever arm).
        if (aligned_) nav_.p = nav_.p + (toMat(nav_.q) * pic_) * kappa_;
    }
    // Scale is found again from the start: the new map has its own unit.
    nav_.p = nav_.p * (kKappaStart / kappa_);
    kappa_ = kKappaStart;
    for (int k = 0; k < kN; ++k) P_[iK * kN + k] = P_[k * kN + iK] = 0;
    P_[iK * kN + iK] = kKappaSd * kKappaSd;
    // The velocity prior in the new unit (priors() ran with the old map's kappa).
    for (int k = 0; k < 3; ++k) P_[(iV + k) * kN + iV + k] = kVelocitySd * kVelocitySd * kappa_ * kappa_;
    aligned_ = false;
    alignHead_ = alignCount_ = 0;
    acc_ = Align();
    for (int i = 0; i < 9; ++i) acc_.m1.m[i] = acc_.m2.m[i] = 0;
    startT_ = lastVisualT_ = t;
    origin_ = nav_.p;
    travel_ = 0;
    scaleSd_ = 1.0;
    trusted_ = 0;
    rejecting_ = false;
    still_ = false;
    stillSince_ = 0;
    ++restarts_;
}

bool VioFilter::finiteState() const {
    double s = nav_.q.x + nav_.q.y + nav_.q.z + nav_.q.w + td_ + kappa_ + qic_.x + qic_.y + qic_.z + qic_.w;
    if (!std::isfinite(s) || !finite(nav_.p) || !finite(nav_.v) || !finite(bg_) || !finite(ba_) || !finite(pic_)) return false;
    for (int i = 0; i < 8; ++i) if (!std::isfinite(intr_[i])) return false;
    for (int i = 0; i < n_; ++i) if (!std::isfinite(P_[i * kN + i]) || P_[i * kN + i] < 0) return false;
    return true;
}

// MARK: IMU buffer

const VioFilter::Imu &VioFilter::sample(int o) const {
    return ring_[size_t((ringHead_ - ringCount_ + o + 2 * kRing) % kRing)];
}

// The smallest index (oldest first) whose sample is later than t; ringCount_ if none.
int VioFilter::firstAfter(int64_t t) const {
    int o = ringCount_;
    while (o > 0 && sample(o - 1).t > t) --o;
    return o;
}

void VioFilter::valueAt(int64_t t, Vec3 *w, Vec3 *f) const {
    if (ringCount_ == 0) { *w = Vec3(); *f = Vec3(); return; }
    int o = firstAfter(t);
    if (o == 0) { *w = sample(0).w; *f = sample(0).f; return; }
    const Imu &a = sample(o - 1);
    if (o == ringCount_) { *w = a.w; *f = a.f; return; }
    const Imu &b = sample(o);
    double k = double(t - a.t) / double(b.t - a.t);
    *w = a.w + (b.w - a.w) * k;
    *f = a.f + (b.f - a.f) * k;
}

// Calls step(dt, mean gyro, mean accel, gyro change, accel change) for every stretch between
// t0 and t1 that lies between two samples; dt is negative when t1 is before t0.
template <class Step> void VioFilter::walk(int64_t t0, int64_t t1, Step step) const {
    if (ringCount_ == 0 || t0 == t1) return;
    Vec3 w0, f0;
    valueAt(t0, &w0, &f0);
    int64_t tc = t0;
    auto go = [&](int64_t t, Vec3 w, Vec3 f) {
        step(seconds(t - tc), (w0 + w) * 0.5, (f0 + f) * 0.5, w - w0, f - f0);
        tc = t; w0 = w; f0 = f;
    };
    if (t1 > t0) {
        for (int o = firstAfter(t0); o < ringCount_ && sample(o).t < t1; ++o) go(sample(o).t, sample(o).w, sample(o).f);
    } else {
        int o = firstAfter(t0) - 1;
        while (o >= 0 && sample(o).t >= t0) --o;
        for (; o >= 0 && sample(o).t > t1; --o) go(sample(o).t, sample(o).w, sample(o).f);
    }
    Vec3 w1, f1;
    valueAt(t1, &w1, &f1);
    go(t1, w1, f1);
}

// w and f are bias-corrected; position and velocity are in map units. Exactly reversible: a
// step of -dt undoes a step of dt.
void VioFilter::navStep(Nav &n, double dt, Vec3 w, Vec3 f, double kappa) {
    Quat qm = n.q * expq(w * (0.5 * dt));
    Vec3 a = (rotate(qm, f) + Vec3{0, 0, -kGravity}) * kappa;
    n.p = n.p + n.v * dt + a * (0.5 * dt * dt);
    n.v = n.v + a * dt;
    n.q = normalized(n.q * expq(w * dt));
}

bool VioFilter::pushImu(int64_t t_ns, Vec3 gyro, Vec3 accel) {
    if (haveSample_ && t_ns <= lastT_) return false;
    if (!haveSample_) { haveSample_ = true; firstT_ = t_ns; }
    lastT_ = t_ns;
    Imu &s = ring_[size_t(ringHead_)];
    s.t = t_ns; s.w = gyro; s.f = accel;
    ringHead_ = (ringHead_ + 1) % kRing;
    if (ringCount_ < kRing) ++ringCount_;
    if (!gravityKnown_) {
        accelSum_ = accelSum_ + accel;
        ++initSamples_;
        if (t_ns - firstT_ >= kInitWindowNs && initSamples_ >= kInitMinSamples) {
            if (norm(accelSum_) / double(initSamples_) > 1.0) gravityKnown_ = true;
            else { accelSum_ = Vec3(); initSamples_ = 0; firstT_ = t_ns; }   // free fall or a dead sensor
        }
    }
    processPending();
    return true;
}

// MARK: Propagation

void VioFilter::propagateTo(int64_t tc) {
    walk(tf_, tc, [this](double dt, Vec3 wRaw, Vec3 fRaw, Vec3 dw, Vec3 df) {
        Vec3 w = wRaw - bg_, f = fRaw - ba_;
        Quat qm = nav_.q * expq(w * (0.5 * dt));
        Mat3 R = toMat(qm);
        Vec3 Rf = R * f;
        Vec3 a = Rf + Vec3{0, 0, -kGravity};
        // Before scale is known the accelerometer does not move the state: it is integrated
        // beside it, and the head's acceleration is noise.
        double kappa = aligned_ ? kappa_ : 0.0;
        if (!aligned_) {
            a = Vec3();
            double h = 0.5 * dt * dt;
            acc_.s2 = acc_.s2 + acc_.s1 * dt + Rf * h;
            acc_.s1 = acc_.s1 + Rf * dt;
            for (int i = 0; i < 9; ++i) {
                acc_.m2.m[i] += acc_.m1.m[i] * dt + R.m[i] * h;
                acc_.m1.m[i] += R.m[i] * dt;
            }
            acc_.t += dt;
        }
        applyF(Phi_, dt, R, Rf, a, kappa);
        applyF(Qa_, dt, R, Rf, a, kappa);
        for (int i = 0; i < kNav; ++i)
            for (int j = i + 1; j < kNav; ++j) std::swap(Qa_[i][j], Qa_[j][i]);
        applyF(Qa_, dt, R, Rf, a, kappa);
        navStep(nav_, dt, w, f, kappa);
        // Walking back (the time offset estimate moved the capture time before the state):
        // the transition is undone, no noise is taken away.
        if (dt < 0) return;
        accDt_ += dt;
        // White noise, plus what a straight line between two samples misses of the signal.
        double qg = kGyroNoise * kGyroNoise * dt + 0.0625 * dot(dw, dw) * dt * dt;
        double qa = aligned_ ? (kAccelNoise * kAccelNoise * dt + 0.0625 * dot(df, df) * dt * dt) * kappa_ * kappa_ : kFreeAccel * kFreeAccel * dt;
        for (int k = 0; k < 3; ++k) {
            Qa_[iTh + k][iTh + k] += qg;
            Qa_[iV + k][iV + k] += qa;
            Qa_[iBg + k][iBg + k] += kGyroBiasWalk * kGyroBiasWalk * dt;
            Qa_[iBa + k][iBa + k] += kAccelBiasWalk * kAccelBiasWalk * dt;
        }
        if (aligned_) Qa_[iK][iK] += kKappaWalk * kKappaWalk * kappa_ * kappa_ * dt;
    });
    tf_ = tc;
    valueAt(tc, &curW_, &curF_);
    applyPropagation();
}

// P = F P F' + Q for everything gathered since the last frame, in one go.
void VioFilter::applyPropagation() {
    const int n = n_;
    double col[kNav];
    // Rows of the IMU block against every column.
    for (int c = 0; c < n; ++c) {
        for (int i = 0; i < kNav; ++i) col[i] = P_[i * kN + c];
        for (int i = 0; i < kNav; ++i) {
            double s = 0;
            for (int k = 0; k < kNav; ++k) s += Phi_[i][k] * col[k];
            P_[i * kN + c] = s;
        }
    }
    // Columns of the IMU block: the top-left IMU gets the second factor, the rest is mirrored.
    for (int r = 0; r < kNav; ++r) {
        for (int i = 0; i < kNav; ++i) col[i] = P_[r * kN + i];
        for (int i = 0; i < kNav; ++i) {
            double s = 0;
            for (int k = 0; k < kNav; ++k) s += Phi_[i][k] * col[k];
            P_[r * kN + i] = s + Qa_[r][i];
        }
    }
    for (int r = kNav; r < n; ++r)
        for (int i = 0; i < kNav; ++i) P_[r * kN + i] = P_[i * kN + r];
    for (int i = 0; i < kNav; ++i)
        for (int j = i + 1; j < kNav; ++j) {
            double m = 0.5 * (P_[i * kN + j] + P_[j * kN + i]);
            P_[i * kN + j] = P_[j * kN + i] = m;
        }
    P_[iTd * kN + iTd] += kTdWalk * kTdWalk * accDt_;
    for (int k = 0; k < 3; ++k) {
        P_[(iExR + k) * kN + iExR + k] += kExtrinsicRotWalk * kExtrinsicRotWalk * accDt_;
        P_[(iExP + k) * kN + iExP + k] += kExtrinsicPosWalk * kExtrinsicPosWalk * accDt_;
    }
    for (int k = 0; k < 8; ++k) {
        double w = kIntrinsicWalk * intrSd_[k] / kFocalSd;
        P_[(iIn + k) * kN + iIn + k] += w * w * accDt_;
    }
    for (int i = 0; i < kNav; ++i)
        for (int j = 0; j < kNav; ++j) { Phi_[i][j] = i == j ? 1 : 0; Qa_[i][j] = 0; }
    accDt_ = 0;
}

// MARK: Camera measurement

ag_camera VioFilter::cameraFor(const double *s) const {
    ag_camera c = cam0_;
    c.fx = cam0_.fx * (1 + s[0]);
    c.fy = cam0_.fy * (1 + s[1]);
    c.cx = cam0_.cx + s[2] * double(cam0_.width);
    c.cy = cam0_.cy + s[3] * double(cam0_.width);
    for (int i = 0; i < 4; ++i) c.dist[i] = cam0_.dist[i] + s[4 + i];
    return c;
}

// The residual of landmark j observed at (u, v) and its Jacobian. Columns: attitude(3),
// position(3), time offset(1), scale(1), extrinsic rotation(3), extrinsic translation(3), intrinsics(8),
// the landmark(3).
bool VioFilter::linearise(int j, double u, double v, Linear *out) const {
    const Landmark &L = lm_[j];
    Mat3 R = toMat(nav_.q), Ric = toMat(qic_);
    Mat3 Rcw = transpose(R * Ric);
    // Until metric scale is found the lever arm has no length in map units: the state's position
    // is then the camera's own (solveAlignment moves it to the IMU).
    const double kl = leverKappa();
    Vec3 leverM = R * pic_;              // metres
    Vec3 lever = leverM * kl;            // map units
    Vec3 pwc = nav_.p + lever;
    double rho = L.s[2];
    Vec3 m{L.s[0], L.s[1], 1.0};
    Vec3 d = L.anchor - pwc;
    Vec3 x = d * rho + L.frame * m;      // the point seen from the camera, in the world, times rho
    Vec3 h = Rcw * x;
    if (!project(cam_, h, out->uv)) return false;
    out->r[0] = u - out->uv[0];
    out->r[1] = v - out->uv[1];

    // d(pixel)/d(h), by central differences on the camera model.
    double Jh[2][3];
    double eps = 1e-6 * std::max(1e-3, norm(h));
    for (int k = 0; k < 3; ++k) {
        Vec3 e{k == 0 ? eps : 0, k == 1 ? eps : 0, k == 2 ? eps : 0};
        double a[2], b[2];
        if (!project(cam_, h + e, a) || !project(cam_, h - e, b)) return false;
        Jh[0][k] = (a[0] - b[0]) / (2 * eps);
        Jh[1][k] = (a[1] - b[1]) / (2 * eps);
    }
    double Jth[2][3], Jp[2][3], Jex[2][3], Jpic[2][3], Jlm[2][3];
    mul23(Jh, Rcw * add(skew(x), skew(lever), rho), Jth);
    Mat3 mRcw = Rcw;
    for (int i = 0; i < 9; ++i) mRcw.m[i] *= -rho;
    mul23(Jh, mRcw, Jp);
    mul23(Jh, skew(h), Jex);
    Mat3 mRic = transpose(Ric);
    for (int i = 0; i < 9; ++i) mRic.m[i] *= -rho * kl;
    mul23(Jh, mRic, Jpic);
    // Scale moves the camera along the lever arm only.
    Vec3 dk = (Rcw * leverM) * (aligned_ ? -rho : 0.0);
    double Jk[2] = {Jh[0][0] * dk.x + Jh[0][1] * dk.y + Jh[0][2] * dk.z, Jh[1][0] * dk.x + Jh[1][1] * dk.y + Jh[1][2] * dk.z};
    Mat3 D;   // columns: d(x)/d(alpha), d(x)/d(beta), d(x)/d(rho)
    for (int r = 0; r < 3; ++r) { D.m[r * 3] = L.frame.m[r * 3]; D.m[r * 3 + 1] = L.frame.m[r * 3 + 1]; }
    D.m[2] = d.x; D.m[5] = d.y; D.m[8] = d.z;
    mul23(Jh, Rcw * D, Jlm);
    // The frame was captured delta-td earlier than the state: the pose moves back by rate times that.
    Vec3 ww = R * (curW_ - bg_);
    int c = 0;
    for (int a = 0; a < 2; ++a) {
        c = 0;
        for (int k = 0; k < 3; ++k) { out->H[a][c] = Jth[a][k]; out->col[c++] = iTh + k; }
        for (int k = 0; k < 3; ++k) { out->H[a][c] = Jp[a][k]; out->col[c++] = iP + k; }
        out->H[a][c] = -(Jth[a][0] * ww.x + Jth[a][1] * ww.y + Jth[a][2] * ww.z + Jp[a][0] * nav_.v.x + Jp[a][1] * nav_.v.y + Jp[a][2] * nav_.v.z);
        out->col[c++] = iTd;
        out->H[a][c] = Jk[a]; out->col[c++] = iK;
        for (int k = 0; k < 3; ++k) { out->H[a][c] = Jex[a][k]; out->col[c++] = iExR + k; }
        for (int k = 0; k < 3; ++k) { out->H[a][c] = Jpic[a][k]; out->col[c++] = iExP + k; }
        for (int k = 0; k < 8; ++k) { out->H[a][c] = 0; out->col[c++] = iIn + k; }
        for (int k = 0; k < 3; ++k) { out->H[a][c] = Jlm[a][k]; out->col[c++] = kBase + 3 * j + k; }
    }
    // Intrinsics: u = fx * xd + cx, v = fy * yd + cy in both models; distortion by differences.
    const int in0 = 14;
    out->H[0][in0] = (out->uv[0] - cam_.cx) / (1 + intr_[0]);
    out->H[1][in0 + 1] = (out->uv[1] - cam_.cy) / (1 + intr_[1]);
    out->H[0][in0 + 2] = double(cam0_.width);
    out->H[1][in0 + 3] = double(cam0_.width);
    for (int k = 0; k < 4; ++k) {
        double s[8], a[2], b[2];
        const double e = 1e-6;
        for (int i = 0; i < 8; ++i) s[i] = intr_[i];
        s[4 + k] = intr_[4 + k] + e;
        ag_camera cp = cameraFor(s);
        s[4 + k] = intr_[4 + k] - e;
        ag_camera cm = cameraFor(s);
        if (!project(cp, h, a) || !project(cm, h, b)) continue;
        out->H[0][in0 + 4 + k] = (a[0] - b[0]) / (2 * e);
        out->H[1][in0 + 4 + k] = (a[1] - b[1]) / (2 * e);
    }
    return true;
}

bool VioFilter::update(const Linear &l, bool full, int j, double gate, double *chi2) {
    const int n = n_;
    double G0[kN], G1[kN];
    for (int i = 0; i < n; ++i) {
        const double *Pi = &P_[i * kN];
        double a = 0, b = 0;
        for (int c = 0; c < kCols; ++c) {
            double p = Pi[l.col[c]];
            a += p * l.H[0][c];
            b += p * l.H[1][c];
        }
        G0[i] = a; G1[i] = b;
    }
    double s00 = pixelSd_ * pixelSd_, s01 = 0, s11 = s00;
    for (int c = 0; c < kCols; ++c) {
        s00 += l.H[0][c] * G0[l.col[c]];
        s01 += l.H[0][c] * G1[l.col[c]];
        s11 += l.H[1][c] * G1[l.col[c]];
    }
    double det = s00 * s11 - s01 * s01;
    *chi2 = -1;
    if (!(det > 0) || !std::isfinite(det)) return false;
    double i00 = s11 / det, i01 = -s01 / det, i11 = s00 / det;
    double r0 = l.r[0], r1 = l.r[1];
    *chi2 = r0 * r0 * i00 + 2 * r0 * r1 * i01 + r1 * r1 * i11;
    if (!(*chi2 <= gate)) return false;
    if (full) {
        // States held at their guesses for now (considered) get no correction; their rows are
        // the mirror of the columns the corrected states computed.
        double dx[kN];
        bool anyConsidered = false;
        for (int i = 0; i < n; ++i) {
            if (considered(i)) { dx[i] = 0; anyConsidered = true; continue; }
            double k0 = G0[i] * i00 + G1[i] * i01, k1 = G0[i] * i01 + G1[i] * i11;
            dx[i] = k0 * r0 + k1 * r1;
            double *Pi = &P_[i * kN];
            for (int k = 0; k < n; ++k) Pi[k] -= k0 * G0[k] + k1 * G1[k];
        }
        if (anyConsidered) {
            for (int i = 0; i < kBase; ++i) {
                if (!considered(i)) continue;
                for (int k = 0; k < n; ++k) if (!considered(k)) P_[i * kN + k] = P_[k * kN + i];
            }
        }
        inject(dx);
    } else {
        // Consider-state update: only the landmark moves; its rows and columns are the exact
        // rows and columns of the full update.
        int b = kBase + 3 * j;
        for (int a = 0; a < 3; ++a) {
            int i = b + a;
            double k0 = G0[i] * i00 + G1[i] * i01, k1 = G0[i] * i01 + G1[i] * i11;
            lm_[j].s[a] += k0 * r0 + k1 * r1;
            double *Pi = &P_[i * kN];
            for (int k = 0; k < n; ++k) Pi[k] -= k0 * G0[k] + k1 * G1[k];
        }
        for (int a = 0; a < 3; ++a) {
            int i = b + a;
            for (int k = 0; k < n; ++k) if (k < b || k >= b + 3) P_[k * kN + i] = P_[i * kN + k];
            for (int c = a + 1; c < 3; ++c) {
                double m = 0.5 * (P_[i * kN + b + c] + P_[(b + c) * kN + i]);
                P_[i * kN + b + c] = P_[(b + c) * kN + i] = m;
            }
        }
        if (!(lm_[j].s[2] > kRhoMin)) lm_[j].s[2] = kRhoMin;
    }
    return true;
}

void VioFilter::velocityUpdate(int axis, double value, double var) {
    const int n = n_, idx = iV + axis;
    double G[kN], dx[kN];
    for (int i = 0; i < n; ++i) G[i] = P_[i * kN + idx];
    double s = G[idx] + var;
    if (!(s > 0)) return;
    double v = axis == 0 ? nav_.v.x : axis == 1 ? nav_.v.y : nav_.v.z;
    double r = value - v;
    for (int i = 0; i < n; ++i) {
        double k = G[i] / s;
        dx[i] = k * r;
        double *Pi = &P_[i * kN];
        for (int c = 0; c < n; ++c) Pi[c] -= k * G[c];
    }
    inject(dx);
}

void VioFilter::inject(const double *dx) {
    nav_.q = normalized(expq(Vec3{dx[iTh], dx[iTh + 1], dx[iTh + 2]}) * nav_.q);
    nav_.p = nav_.p + Vec3{dx[iP], dx[iP + 1], dx[iP + 2]};
    nav_.v = nav_.v + Vec3{dx[iV], dx[iV + 1], dx[iV + 2]};
    bg_ = bg_ + Vec3{dx[iBg], dx[iBg + 1], dx[iBg + 2]};
    ba_ = ba_ + Vec3{dx[iBa], dx[iBa + 1], dx[iBa + 2]};
    td_ = std::max(-kTdBound, std::min(kTdBound, td_ + dx[iTd]));
    kappa_ = std::max(kKappaMin, kappa_ + dx[iK]);
    qic_ = normalized(qic_ * expq(Vec3{dx[iExR], dx[iExR + 1], dx[iExR + 2]}));
    pic_ = pic_ + Vec3{dx[iExP], dx[iExP + 1], dx[iExP + 2]};
    for (int k = 0; k < 8; ++k) {
        double b = kBoundSigmas * intrSd_[k];
        intr_[k] = std::max(-b, std::min(b, intr_[k] + dx[iIn + k]));
    }
    cam_ = cameraFor(intr_);
    for (int j = 0; j < slotLimit_; ++j) {
        if (!lm_[j].used) continue;
        const double *d = &dx[kBase + 3 * j];
        lm_[j].s[0] += d[0];
        lm_[j].s[1] += d[1];
        lm_[j].s[2] += d[2];
        if (!(lm_[j].s[2] > kRhoMin)) lm_[j].s[2] = kRhoMin;
    }
}

// MARK: Landmarks

void VioFilter::clearLandmark(int j) {
    lm_[j] = Landmark();
    int b = kBase + 3 * j;
    for (int a = 0; a < 3; ++a)
        for (int k = 0; k < kN; ++k) P_[(b + a) * kN + k] = P_[k * kN + b + a] = 0;
}

bool VioFilter::addLandmark(int j, int64_t track, double u, double v, int64_t t) {
    double uv[2] = {u, v}, b[3];
    if (ag_camera_unproject(&cam_, uv, b) != 1 || b[2] < kMinForward) return false;
    clearLandmark(j);
    // The map so far: trusted landmarks if there are enough, else everything carried.
    int ref[kMaxLandmarks], nRef = 0, nTrusted = 0;
    for (int k = 0; k < slotLimit_; ++k) nTrusted += lm_[k].used && lm_[k].trusted ? 1 : 0;
    for (int k = 0; k < slotLimit_; ++k)
        if (k != j && lm_[k].used && (lm_[k].trusted || nTrusted < kMinTracked)) ref[nRef++] = kBase + 3 * k + 2;
    bool fromMap = nRef > 0;
    // No map (the start, or after a restart): this point defines the unit.
    double rho = 1.0;
    if (fromMap) {
        rho = 0;
        for (int a = 0; a < nRef; ++a) rho += lm_[(ref[a] - kBase) / 3].s[2];
        rho /= double(nRef);
    }
    Landmark &L = lm_[j];
    Mat3 R = toMat(nav_.q);
    L.used = true;
    L.track = track;
    L.bornT = t;
    L.anchor = nav_.p + (R * pic_) * leverKappa();
    L.frame = R * toMat(qic_);
    L.s[0] = b[0] / b[2];
    L.s[1] = b[1] / b[2];
    L.s[2] = rho;
    L.u = L.refU = u;
    L.v = L.refV = v;
    L.seen = true;
    int i = kBase + 3 * j, ir = i + 2;
    P_[i * kN + i] = P_[(i + 1) * kN + i + 1] = kBearingSd * kBearingSd;
    if (fromMap) {
        // rho = mean(map) * (1 + e): covariance with everything through the map's points.
        double w = 1.0 / double(nRef), own = 0;
        for (int k = 0; k < n_; ++k) {
            double c = 0;
            for (int a = 0; a < nRef; ++a) c += P_[ref[a] * kN + k];
            P_[ir * kN + k] = P_[k * kN + ir] = c * w;
        }
        for (int a = 0; a < nRef; ++a) own += P_[ir * kN + ref[a]];
        P_[ir * kN + ir] = own * w + kRhoSpread * kRhoSpread * rho * rho;
    } else {
        double sd = kRhoUnitSd * rho;
        P_[ir * kN + ir] = sd * sd;
    }
    // Its first observation ties it to the pose, the mounting and the lens it was seen through.
    Linear l;
    double chi2;
    if (!linearise(j, u, v, &l) || !update(l, false, j, 1e300, &chi2)) { clearLandmark(j); return false; }
    return true;
}

// A trusted landmark whose depth is known leaves the filter: keep where it was.
void VioFilter::remember(int j, int64_t t) {
    const Landmark &L = lm_[j];
    int b = kBase + 3 * j;
    double rhoVar = P_[(b + 2) * kN + b + 2];
    if (!L.trusted || health_ != AG_HEALTH_GOOD || !(rhoVar < kRememberRelDepth * kRememberRelDepth * L.s[2] * L.s[2])) return;
    // If a remembered point already sits where this one was last seen, it is the same point,
    // put away earlier: the older record stays, because it has drifted less.
    double radius = std::max(kRecallRadiusMin * pixelScale_, kRecallRadiusSigmas * pixelSd_);
    for (int i = 0; i < kMemory; ++i) {
        const Memory &o = memory_[i];
        if (o.used && o.visible && (o.u - L.u) * (o.u - L.u) + (o.v - L.v) * (o.v - L.v) < radius * radius) return;
    }
    Memory &m = memory_[size_t(memoryNext_)];
    memoryNext_ = (memoryNext_ + 1) % kMemory;
    m = Memory();
    m.used = true;
    m.anchor = L.anchor;
    m.frame = L.frame;
    for (int a = 0; a < 3; ++a) {
        m.s[a] = L.s[a];
        for (int c = 0; c < 3; ++c) m.cov[a * 3 + c] = P_[(b + a) * kN + b + c];
    }
    // The map's scale was only known this well when the point was put away.
    m.cov[8] += scaleSd_ * scaleSd_ * L.s[2] * L.s[2];
    m.leftT = t;
}

void VioFilter::indexFrame(const Frame &fr) {
    for (int i = 0; i < kSlots; ++i) slot_[i] = -1;
    for (int i = 0; i < fr.n; ++i) {
        size_t s = size_t(mix(fr.id[i]) % kSlots);
        while (slot_[s] >= 0) s = (s + 1) % kSlots;
        slot_[s] = int16_t(i);
    }
    indexed_ = &fr;
}

int VioFilter::frameIndexOf(int64_t id) const {
    size_t s = size_t(mix(id) % kSlots);
    while (slot_[s] >= 0) {
        if (indexed_->id[slot_[s]] == id) return slot_[s];
        s = (s + 1) % kSlots;
    }
    return -1;
}

bool VioFilter::blacklisted(int64_t id) const { return blacklist_[size_t(mix(id) % kBlacklist)] == id; }
void VioFilter::blacklist(int64_t id) { blacklist_[size_t(mix(id) % kBlacklist)] = id; }

// New tracks that land on a remembered point's predicted pixel, frame after frame, are that
// point: it comes back into the filter with the position and uncertainty it left with.
void VioFilter::recall(const Frame &fr, int64_t t, const uint8_t *taken, uint8_t *claimed) {
    Mat3 R = toMat(nav_.q);
    Mat3 Rcw = transpose(R * toMat(qic_));
    Vec3 pwc = nav_.p + (R * pic_) * kappa_;
    int visible = 0;
    for (int i = 0; i < kMemory; ++i) {
        Memory &m = memory_[i];
        m.visible = false;
        if (!m.used) continue;
        Vec3 h = Rcw * ((m.anchor - pwc) * m.s[2] + m.frame * Vec3{m.s[0], m.s[1], 1.0});
        double uv[2];
        if (!project(cam_, h, uv)) continue;
        if (uv[0] < 0 || uv[1] < 0 || uv[0] >= double(cam0_.width) || uv[1] >= double(cam0_.height)) continue;
        m.u = uv[0]; m.v = uv[1]; m.visible = true;
        ++visible;
    }
    // Candidates not renewed this frame are dropped below.
    bool renewed[kCandidates];
    for (int i = 0; i < kCandidates; ++i) renewed[i] = false;
    if (visible > 0) {
        double radius = std::max(kRecallRadiusMin * pixelScale_, kRecallRadiusSigmas * pixelSd_);
        double r2 = radius * radius;
        for (int f = 0; f < fr.n; ++f) {
            if (taken[f] || blacklisted(fr.id[f])) continue;
            int best = -1;
            double bestD = 1e300, secondD = 1e300;
            for (int i = 0; i < kMemory; ++i) {
                const Memory &m = memory_[i];
                if (!m.visible) continue;
                double du = fr.u[f] - m.u, dv = fr.v[f] - m.v;
                double d2 = du * du + dv * dv;
                if (d2 < bestD) { secondD = bestD; bestD = d2; best = i; }
                else if (d2 < secondD) secondD = d2;
            }
            // One remembered point close, and no second one near enough to confuse it with.
            if (best < 0 || bestD > r2 || secondD < 4 * r2) continue;
            int slot = -1, freeSlot = -1;
            for (int i = 0; i < kCandidates; ++i) {
                if (cand_[i].hits > 0 && cand_[i].track == fr.id[f]) { slot = i; break; }
                if (cand_[i].hits == 0 && freeSlot < 0) freeSlot = i;
            }
            if (slot >= 0 && cand_[slot].memory != best) { cand_[slot] = Candidate(); freeSlot = slot; slot = -1; }
            if (slot < 0) {
                if (freeSlot < 0) continue;
                slot = freeSlot;
                cand_[slot] = Candidate();
                cand_[slot].track = fr.id[f];
                cand_[slot].memory = best;
            }
            Candidate &c = cand_[slot];
            ++c.hits;
            c.lastT = t;
            renewed[slot] = true;
            claimed[f] = 1;
            if (c.hits < kRecallHits) continue;
            // Bring it back, if a slot is free.
            // Bring it back: into a free slot, or in place of the newest landmark on probation.
            int j = -1;
            for (int k = 0; k < slotLimit_; ++k) if (!lm_[k].used) { j = k; break; }
            if (j < 0) {
                int64_t newest = 0;
                for (int k = 0; k < slotLimit_; ++k)
                    if (!lm_[k].trusted && (j < 0 || lm_[k].bornT > newest)) { j = k; newest = lm_[k].bornT; }
            }
            if (j < 0) continue;
            const Memory &m = memory_[best];
            clearLandmark(j);
            Landmark &L = lm_[j];
            L.used = L.trusted = L.seen = true;
            L.track = fr.id[f];
            L.bornT = t;
            L.anchor = m.anchor;
            L.frame = m.frame;
            L.hits = kProbationHits;
            L.u = L.refU = fr.u[f];
            L.v = L.refV = fr.v[f];
            int b = kBase + 3 * j;
            for (int a = 0; a < 3; ++a) {
                L.s[a] = m.s[a];
                for (int k = 0; k < 3; ++k) P_[(b + a) * kN + b + k] = m.cov[a * 3 + k];
            }
            memory_[best].used = memory_[best].visible = false;
            cand_[slot] = Candidate();
            renewed[slot] = false;
            ++recalls_;
        }
    }
    for (int i = 0; i < kCandidates; ++i) if (cand_[i].hits > 0 && !renewed[i]) cand_[i] = Candidate();
}

// New landmarks go where the image has the fewest.
void VioFilter::addLandmarks(const Frame &fr, int64_t t, const uint8_t *taken, const uint8_t *claimed) {
    int freeSlots = 0;
    for (int j = 0; j < slotLimit_; ++j) freeSlots += lm_[j].used ? 0 : 1;
    if (freeSlots == 0) return;
    int cells[kGridX * kGridY];
    for (int i = 0; i < kGridX * kGridY; ++i) cells[i] = 0;
    double W = double(cam0_.width), H = double(cam0_.height);
    auto cellOf = [&](double u, double v) {
        int cx = std::max(0, std::min(kGridX - 1, int(u / W * kGridX)));
        int cy = std::max(0, std::min(kGridY - 1, int(v / H * kGridY)));
        return cy * kGridX + cx;
    };
    for (int j = 0; j < slotLimit_; ++j) if (lm_[j].used && lm_[j].seen) ++cells[cellOf(lm_[j].u, lm_[j].v)];
    uint8_t tried[kFrameFeatures];
    for (int f = 0; f < fr.n; ++f) tried[f] = uint8_t(taken[f] || claimed[f] || blacklisted(fr.id[f]) ? 1 : 0);
    for (int j = 0; j < slotLimit_; ++j) {
        if (lm_[j].used) continue;
        while (true) {
            int best = -1, bestCount = 1 << 30;
            for (int f = 0; f < fr.n; ++f) {
                if (tried[f]) continue;
                int c = cells[cellOf(fr.u[f], fr.v[f])];
                if (c < bestCount) { bestCount = c; best = f; }
            }
            if (best < 0) return;
            tried[best] = 1;
            if (addLandmark(j, fr.id[best], fr.u[best], fr.v[best], t)) {
                ++cells[cellOf(fr.u[best], fr.v[best])];
                break;
            }
        }
    }
}

// MARK: Frames

void VioFilter::pushFrame(int64_t t_ns, int32_t count, const ag_feature *features, int landmarkBudget) {
    budget_ = landmarkBudget;
    // The IMU has stopped or is far behind: frames that waited too long, or that do not fit,
    // are dropped (oldest first) and counted.
    while (pendingCount_ > 0 && (pendingCount_ == kPending || t_ns - pending_[size_t(pendingHead_)].t > kPendingNs)) {
        pendingHead_ = (pendingHead_ + 1) % kPending;
        --pendingCount_;
        ++framesDropped_;
    }
    Frame &fr = pending_[size_t((pendingHead_ + pendingCount_) % kPending)];
    ++pendingCount_;
    fr.t = t_ns;
    // More features than the buffer holds: take them evenly.
    int n = std::min(int(count), kFrameFeatures);
    for (int i = 0; i < n; ++i) {
        const ag_feature &f = features[count <= kFrameFeatures ? i : int(int64_t(i) * count / kFrameFeatures)];
        fr.id[i] = f.id; fr.u[i] = f.u; fr.v[i] = f.v;
    }
    fr.n = n;
    processPending();
}

void VioFilter::processPending() {
    while (pendingCount_ > 0) {
        const Frame &fr = pending_[size_t(pendingHead_)];
        int64_t tc = fr.t - int64_t(std::llround(td_ * 1e9));
        if (!haveSample_ || tc > lastT_) return;   // the IMU has not reached its capture time yet
        processFrame(fr);
        pendingHead_ = (pendingHead_ + 1) % kPending;
        --pendingCount_;
    }
}

void VioFilter::processFrame(const Frame &fr) {
    int64_t tc = fr.t - int64_t(std::llround(td_ * 1e9));
    if (!started_) {
        if (!gravityKnown_) return;
        startNav(tc);
    }
    if (health_ == AG_HEALTH_LOST) restart(tf_);
    // The state is walked to the capture time, back as well as forward (the time offset may have
    // moved the capture time before the state).
    if (tc != tf_) propagateTo(tc);
    const int64_t t = tf_;
    double frameDt = lastFrameT_ ? seconds(fr.t - lastFrameT_) : 0;
    lastFrameT_ = fr.t;

    // The budget sets how many landmarks are carried.
    int limit = std::max(kMinLandmarks, std::min(kMaxLandmarks, budget_));
    if (limit < slotLimit_) {
        for (int j = limit; j < slotLimit_; ++j) if (lm_[j].used) { remember(j, t); clearLandmark(j); }
    }
    slotLimit_ = limit;
    n_ = kBase + 3 * slotLimit_;

    indexFrame(fr);
    uint8_t taken[kFrameFeatures], claimed[kFrameFeatures];
    for (int i = 0; i < fr.n; ++i) taken[i] = claimed[i] = 0;
    double resid[kMaxLandmarks];
    int nResid = 0, offered = 0, accepted = 0;
    for (int j = 0; j < kMaxLandmarks; ++j) lm_[j].seen = false;
    // Trusted landmarks first, then the ones on probation (they see the corrected state).
    bool onProbation[kMaxLandmarks];
    for (int j = 0; j < kMaxLandmarks; ++j) onProbation[j] = lm_[j].used && !lm_[j].trusted;
    for (int pass = 0; pass < 2; ++pass) {
        for (int j = 0; j < slotLimit_; ++j) {
            Landmark &L = lm_[j];
            if (!L.used || onProbation[j] != (pass == 1)) continue;
            int f = frameIndexOf(L.track);
            if (f < 0) {
                remember(j, t);
                clearLandmark(j);
                continue;
            }
            taken[f] = 1;
            bool wasTrusted = L.trusted;
            Linear l;
            double chi2 = -1;
            bool ok = linearise(j, fr.u[f], fr.v[f], &l) && update(l, wasTrusted, j, kGate, &chi2);
            if (wasTrusted) ++offered;
            if (ok) {
                L.strikes = 0;
                L.strikeSince = 0;
                ++L.hits;
                if (wasTrusted) {
                    ++accepted;
                    resid[nResid++] = std::sqrt(l.r[0] * l.r[0] + l.r[1] * l.r[1]);
                } else if (L.hits >= kProbationHits && t - L.bornT >= kProbationNs) {
                    L.trusted = true;
                    L.refU = fr.u[f]; L.refV = fr.v[f];
                }
            } else {
                if (L.strikes++ == 0) L.strikeSince = t;
                if (L.strikes >= (wasTrusted ? kStrikesOut : kProbationStrikesOut) && t - L.strikeSince >= (wasTrusted ? kStrikeNs : kProbationStrikeNs)) {
                    blacklist(L.track);
                    clearLandmark(j);
                    continue;
                }
            }
            L.u = fr.u[f]; L.v = fr.v[f];
            L.seen = true;
        }
    }
    if (accepted > 0) ++visualUpdates_;

    // Pixel noise from what the trusted landmarks leave unexplained (median of a Rayleigh
    // distributed length is 1.18 sigma).
    if (nResid >= kMinTracked && frameDt > 0) {
        std::nth_element(resid, resid + nResid / 2, resid + nResid);
        double sd = resid[nResid / 2] / 1.1774;
        double k = std::min(1.0, frameDt / kPixelSdTau);
        pixelSd_ = std::max(kPixelSdMin * pixelScale_, std::min(kPixelSdMax * pixelScale_, std::sqrt(pixelSd_ * pixelSd_ + k * (sd * sd - pixelSd_ * pixelSd_))));
    }
    if (!aligned_ && accepted >= kMinTracked) {
        recordAlignment(t);
        solveAlignment(t);
    }
    stillness(t, frameDt);
    if (kRecall) recall(fr, t, taken, claimed);
    assess(t, accepted, offered);
    addLandmarks(fr, t, taken, claimed);
    for (int i = 0; i < n_; ++i)
        for (int j = i + 1; j < n_; ++j) {
            double m = 0.5 * (P_[i * kN + j] + P_[j * kN + i]);
            P_[i * kN + j] = P_[j * kN + i] = m;
        }
    if (!finiteState()) { health_ = AG_HEALTH_LOST; }
}

// Holding still: the trusted landmarks have not moved in the image for a while and the gyro is
// quiet. Then the velocity is zero, which is what lets the accelerometer bias be seen.
void VioFilter::stillness(int64_t t, double frameDt) {
    double shift[kMaxLandmarks];
    int n = 0;
    for (int j = 0; j < slotLimit_; ++j) {
        const Landmark &L = lm_[j];
        if (!L.used || !L.trusted || !L.seen) continue;
        double du = L.u - L.refU, dv = L.v - L.refV;
        shift[n++] = std::sqrt(du * du + dv * dv);
    }
    bool quiet = false;
    if (n >= kMinTracked) {
        std::nth_element(shift, shift + n / 2, shift + n);
        quiet = shift[n / 2] < kStillPixelSigmas * pixelSd_ && norm(curW_ - bg_) < kStillGyro;
    }
    if (!quiet) {
        for (int j = 0; j < slotLimit_; ++j) { lm_[j].refU = lm_[j].u; lm_[j].refV = lm_[j].v; }
        stillSince_ = t;
        still_ = false;
        return;
    }
    if (stillSince_ == 0) stillSince_ = t;
    still_ = t - stillSince_ >= kStillNs;
    if (still_ && frameDt > 0 && aligned_) {
        double var = kStillVelocityDensity * kStillVelocityDensity * kappa_ * kappa_ / std::min(frameDt, 0.2);
        for (int axis = 0; axis < 3; ++axis) velocityUpdate(axis, 0, var);
        ++zeroVelocityUpdates_;
    }
}

void VioFilter::assess(int64_t t, int accepted, int offered) {
    // Metric scale is one state; how well it is known is its own variance.
    double inv[kMaxLandmarks];
    int n = 0;
    for (int j = 0; j < slotLimit_; ++j)
        if (lm_[j].used && lm_[j].trusted) inv[n++] = lm_[j].s[2];
    trusted_ = n;
    scaleSd_ = std::min(1.0, std::sqrt(std::max(0.0, P_[iK * kN + iK])) / kappa_);
    travel_ = std::max(travel_, norm(nav_.p - origin_) / kappa_);

    if (accepted >= kMinTracked) lastVisualT_ = t;
    // Most trusted landmarks refused for a while: the state and the world disagree.
    if (offered >= 2 * kMinTracked && accepted * 3 < offered) {
        if (!rejecting_) { rejecting_ = true; rejectSince_ = t; }
    } else {
        rejecting_ = false;
    }
    int64_t gap = t - lastVisualT_;
    if (!aligned_) scaleSd_ = 1.0;
    // Scale is known when its own sigma says so. (Until stage C a small sigma times a small
    // distance travelled also counted, which let a seated run whose scale was 50 to 60% off be
    // good the whole time: the sigma is the filter's claim, and the claim was overconfident.)
    bool scaleKnown = aligned_ && n >= kMinTracked && scaleSd_ < kScaleSdGood;
    // A head does not move faster than this: a filter that says so has diverged.
    bool implausible = aligned_ && norm(nav_.v) > kMaxHeadSpeed * kappa_;
    // Scale that moves further than the filter itself said it might: against every sample of
    // the last few seconds (a sliding window, so a steady creep and a step that straddles a
    // window edge are both seen), more than four of the sigmas it claimed then (and the map's
    // slow creep) means the scale is not known, whatever its variance says now (measured on
    // rendered images: runs whose path grew to 100 times the truth while the variance said 4%).
    // Twice that, and a factor 1.5 on top, is a filter that has diverged. A scale that was
    // uncertain may move by as much as it was uncertain: the filter correcting a rough start-up
    // fit is what it is for.
    if (aligned_) {
        const double lnK = std::log(kappa_);
        for (int i = 0; i < scaleHistCount_; ++i) {
            const ScaleSample &h = scaleHist_[(scaleHistHead_ - 1 - i + 2 * kScaleHist) % kScaleHist];
            if (t - h.t > kScaleLookbackNs) break;
            double dtS = double(t - h.t) * 1e-9;
            double allowed = kScaleDriftFloor + 4 * std::sqrt(h.sd * h.sd + kKappaWalk * kKappaWalk * dtS);
            double drift = std::fabs(lnK - h.ln);
            if (drift > allowed) scaleUnsureUntil_ = t + kScaleLookbackNs;
            if (drift > 2 * allowed + std::log(1.5)) implausible = true;
        }
        if (scaleHistCount_ == 0 || t - scaleHist_[(scaleHistHead_ - 1 + kScaleHist) % kScaleHist].t >= kScaleSampleNs) {
            scaleHist_[scaleHistHead_] = ScaleSample{t, lnK, scaleSd_};
            scaleHistHead_ = (scaleHistHead_ + 1) % kScaleHist;
            scaleHistCount_ = std::min(scaleHistCount_ + 1, kScaleHist);
        }
        if (t < scaleUnsureUntil_) scaleKnown = false;
    }
    if (aligned_ && n >= kMinTracked) {
        // Most of the map gone to many times the depth it has been at: translation is no longer
        // seen, so the position is the accelerometer's alone and the scale is not known
        // (measured on rendered images: a turning run whose map went 5 to 500 times further in
        // ten seconds while its path ran away at up to 1.4 m/s, reported good). The depth it is
        // compared with is a running one of the trusted points (log, a time constant of
        // kMapDepthTauS), held while the map is blind, so a slow walk from a desk to a far wall is
        // not a failure; turning to a far scene quickly is reported degraded, which it is for
        // translation. Only after kBlindLostNs of it is the map given up.
        double tmp[kMaxLandmarks];
        for (int k = 0; k < n; ++k) tmp[k] = inv[k];
        std::nth_element(tmp, tmp + n / 2, tmp + n);
        double med = std::max(kRhoMin, tmp[n / 2]);
        if (!(mapDepthT_ > 0)) { mapDepthLn_ = std::log(med); mapDepthT_ = t; }
        double thr = std::max(2 * kRhoMin, kBlindDepthRatio * std::exp(mapDepthLn_));
        int far = 0;
        for (int k = 0; k < n; ++k) far += inv[k] < thr ? 1 : 0;
        bool blind = 2 * far > n;
        if (!blind) blindSince_ = -1;
        else if (blindSince_ < 0) blindSince_ = t;
        if (blind) scaleKnown = false;
        if (blind && t - blindSince_ > kBlindLostNs) implausible = true;
        if (!blind && health_ == AG_HEALTH_GOOD) mapDepthLn_ += (std::log(med) - mapDepthLn_) * std::min(1.0, double(t - mapDepthT_) * 1e-9 / kMapDepthTauS);
        mapDepthT_ = t;
    }
    if (gap > kLostNs || (rejecting_ && t - rejectSince_ > kRejectNs) || implausible) health_ = AG_HEALTH_LOST;
    else if (!scaleKnown && (health_ == AG_HEALTH_INITIALISING || health_ == AG_HEALTH_LOST)) health_ = AG_HEALTH_INITIALISING;
    else if (gap > kDegradedNs || !scaleKnown) health_ = AG_HEALTH_DEGRADED;
    else health_ = AG_HEALTH_GOOD;
    if (health_ == AG_HEALTH_GOOD) { lastGood_ = nav_.p * (1.0 / kappa_); haveLastGood_ = true; }
}

// MARK: Start-up alignment

void VioFilter::recordAlignment(int64_t) {
    if (alignCount_ > 0) {
        const Align &last = align_[size_t((alignHead_ + alignCount_ - 1) % kAlign)];
        if (acc_.t - last.t < kAlignSpacingS) return;
    }
    if (alignCount_ == kAlign) { alignHead_ = (alignHead_ + 1) % kAlign; --alignCount_; }
    Align &e = align_[size_t((alignHead_ + alignCount_) % kAlign)];
    ++alignCount_;
    e = acc_;
    e.p = nav_.p;                       // the camera's position (no lever arm before alignment)
    e.R = toMat(nav_.q);
    e.lever = e.R * pic_;               // metres, map axes
    // Only the last few seconds count: older positions were made with a rougher map.
    while (alignCount_ > 0 && acc_.t - align_[size_t(alignHead_)].t > kAlignWindowS) { alignHead_ = (alignHead_ + 1) % kAlign; --alignCount_; }
}

// Which scale, tilt of gravity, accelerometer bias and lever arm make the accelerometer's path
// the camera's path? With x = [velocity at the window's start (3, metric), s = metres per map
// unit, tilt (2), bias (3), lever-arm correction (3, metres, IMU axes)] the model is linear:
//   D_j - g dt^2/2 z = s (p_j - p_0) - v dt + g dt^2/2 e + B_j b
// The accelerometer's integral is on the left because that is where the error is (gravity
// leaking through a tilt that is slightly off): with it among the regressors the scale found
// is pulled towards "the head moved more than it did" (measured: 2 to 10 times).
// p is the camera's path; the IMU's is that minus the lever arm l (IMU axes, metres), turned by
// the attitude R_j. The platform reports no lever arm, and a wrong one is the largest single
// source of a wrong scale (measured on rendered images, `inspect --keep mount`: an ideal device
// but for a 5 cm lever arm gave a scale 11% off): a head that turns moves the camera on it,
// and that motion is not the IMU's. So the lever arm is an unknown here, with l = l0 + d:
//   D_j + (R_j - R_0) l0 - g dt^2/2 z = s (c_j - c_0) - v dt + g dt^2/2 e + B_j b - (R_j - R_0) d
// held near the current guess as firmly as its prior says (it is only observable while the head
// turns; a still or slowly turning head leaves it at the guess).
namespace {
constexpr int kFitUnknowns = 12;
}

bool VioFilter::solveAlignment(int64_t) {
    if (alignCount_ < kAlignMinFrames) return false;
    const Align &s0 = align_[size_t(alignHead_)];
    if (acc_.t - s0.t < kAlignMinSpanS) return false;
    constexpr int NU = kFitUnknowns;
    double x[NU], varKappa = 0, varTilt = 0, inflate = kAlignInflate, sigma2 = 0;
    double ridgeBias = 0, ridgeLever = 0;
    double inv[NU * NU];
    for (int i = 0; i < NU; ++i) x[i] = 0;
    // One row block (3 rows) of the model for sample e.
    auto rows = [&](const Align &e, double A[3][NU], double y[3]) {
        double dt = e.t - s0.t, gh = 0.5 * kGravity * dt * dt;
        Vec3 D = e.s2 - s0.s2 - s0.s1 * dt + (e.lever - s0.lever), dp = e.p - s0.p;
        y[0] = D.x; y[1] = D.y; y[2] = D.z - gh;
        for (int r = 0; r < 3; ++r) {
            for (int c = 0; c < NU; ++c) A[r][c] = 0;
            A[r][r] = -dt;
            for (int c = 0; c < 3; ++c) {
                A[r][6 + c] = e.m2.m[r * 3 + c] - s0.m2.m[r * 3 + c] - s0.m1.m[r * 3 + c] * dt;
                A[r][9 + c] = -(e.R.m[r * 3 + c] - s0.R.m[r * 3 + c]);
            }
        }
        A[0][3] = dp.x; A[1][3] = dp.y; A[2][3] = dp.z;
        A[0][4] = gh; A[1][5] = gh;
    };
    // Pass 0 finds the noise level for the priors; pass 1 is the fit with the lever arm as
    // reported, pass 2 with it free. Pass 2 is taken only when it explains clearly more than
    // pass 1 (an F test on the residuals, with the rows' correlation counted): with little
    // turning the three extra unknowns only blur the scale (measured: start-up 5 s became 25 s
    // on a seated run, and the scale it then took was wrong).
    struct Fit { double x[NU], ss, sigma2, varKappa, varTilt, inflate; };
    Fit kept{};
    bool leverFree = false;
    for (int pass = 0; pass < 3; ++pass) {
        const int nu = pass == 0 ? 6 : pass == 1 ? 9 : NU;
        double N[NU * NU], b[NU], yy = 0;
        for (int i = 0; i < NU * NU; ++i) N[i] = 0;
        for (int i = 0; i < NU; ++i) b[i] = 0;
        for (int j = 1; j < alignCount_; ++j) {
            double A[3][NU], yv[3];
            rows(align_[size_t((alignHead_ + j) % kAlign)], A, yv);
            for (int r = 0; r < 3; ++r) {
                yy += yv[r] * yv[r];
                for (int c = 0; c < nu; ++c) {
                    b[c] += A[r][c] * yv[r];
                    for (int d = 0; d < nu; ++d) N[c * nu + d] += A[r][c] * A[r][d];
                }
            }
        }
        for (int c = 6; c < std::min(nu, 9); ++c) N[c * nu + c] += ridgeBias;
        for (int c = 9; c < nu; ++c) N[c * nu + c] += ridgeLever;
        double L[NU * NU];
        for (int i = 0; i < nu * nu; ++i) L[i] = N[i];
        if (!invertSpd(L, nu, inv)) return false;
        double ss = yy;
        for (int c = 0; c < nu; ++c) {
            x[c] = 0;
            for (int d = 0; d < nu; ++d) x[c] += inv[c * nu + d] * b[d];
        }
        // Residual sum of squares: y'y - 2 x'b + x'Nx.
        for (int c = 0; c < nu; ++c) {
            ss -= 2 * x[c] * b[c];
            for (int d = 0; d < nu; ++d) ss += x[c] * N[c * nu + d] * x[d];
        }
        int dof = 3 * (alignCount_ - 1) - nu;
        if (dof < 1) return false;
        sigma2 = std::max(0.0, ss) / double(dof);
        if (!(x[3] > 1e-6) || !std::isfinite(x[3])) return false;
        varKappa = sigma2 * inv[3 * nu + 3] / (x[3] * x[3]);   // relative
        varTilt = sigma2 * std::max(inv[4 * nu + 4], inv[5 * nu + 5]);
        if (pass >= 1) {
            // Lag-one correlation of the residuals, in time order: rows that are not
            // independent are worth fewer rows.
            double prev[3] = {0, 0, 0}, num = 0, den = 0;
            for (int j = 1; j < alignCount_; ++j) {
                double A[3][NU], yv[3];
                rows(align_[size_t((alignHead_ + j) % kAlign)], A, yv);
                for (int r = 0; r < 3; ++r) {
                    double fit = 0;
                    for (int c = 0; c < nu; ++c) fit += A[r][c] * x[c];
                    double res = yv[r] - fit;
                    den += res * res;
                    if (j > 1) num += res * prev[r];
                    prev[r] = res;
                }
            }
            double rho = den > 0 ? std::max(0.0, std::min(0.999, num / den)) : 0.0;
            inflate = std::min(kAlignMaxInflate, std::max(kAlignInflate, std::sqrt((1 + rho) / (1 - rho))));
        }
        if (pass == 1) {
            for (int c = 0; c < NU; ++c) kept.x[c] = c < nu ? x[c] : 0.0;
            kept.ss = ss; kept.sigma2 = sigma2; kept.varKappa = varKappa; kept.varTilt = varTilt; kept.inflate = inflate;
        } else if (pass == 2) {
            double f = (kept.ss - ss) / 3.0 / std::max(1e-300, sigma2 * inflate * inflate);
            if (!(f > kLeverF)) {
                for (int c = 0; c < NU; ++c) x[c] = kept.x[c];
                sigma2 = kept.sigma2; varKappa = kept.varKappa; varTilt = kept.varTilt; inflate = kept.inflate;
            } else {
                leverFree = true;
            }
        }
        // The bias and the lever-arm correction are held near zero as firmly as their priors say.
        if (pass == 0) {
            ridgeBias = sigma2 / (kAccelBiasSd * kAccelBiasSd);
            ridgeLever = sigma2 / (kExtrinsicPosSd * kExtrinsicPosSd);
        }
    }
    double kappa = 1.0 / x[3];
    if (!(std::sqrt(varKappa) < kAlignRelSd) || !(kappa > kKappaMin)) return false;
    // A scale that makes the head move faster than a head does, or puts the room's points
    // further than a room, fits a map that was not holding still (measured on rendered images:
    // a fit on a map jumping by metres per frame took a scale 1000 times too large, and the
    // statistics alone accepted it).
    {
        double speeds[kAlign];
        int m = 0;
        for (int j = 1; j < alignCount_; ++j) {
            const Align &a = align_[size_t((alignHead_ + j - 1) % kAlign)], &b = align_[size_t((alignHead_ + j) % kAlign)];
            if (b.t - a.t > 1e-3) speeds[m++] = norm(b.p - a.p) / kappa / (b.t - a.t);
        }
        if (m > 0) {
            std::sort(speeds, speeds + m);
            if (!(speeds[m * 9 / 10] < kMaxHeadSpeed)) return false;
        }
        double rh[kMaxLandmarks];
        int k = 0;
        for (int j = 0; j < slotLimit_; ++j)
            if (lm_[j].used && lm_[j].s[2] > 0) rh[k++] = lm_[j].s[2];
        if (k > 0) {
            std::sort(rh, rh + k);
            double depthM = 1.0 / (rh[k / 2] * kappa);
            if (!(depthM < kMaxMedianDepthM)) return false;
        }
    }
    varKappa *= kappa * kappa;

    // Take it. Gravity pointed along -(z + e) in the map: turn the map so that it is -z.
    Vec3 up{x[4], x[5], 1.0};
    up = up * (1.0 / norm(up));
    Quat Q = between(up, Vec3{0, 0, 1});
    Mat3 Qm = toMat(Q);
    // The world-frame error states (attitude, position, velocity) turn with the world:
    // P <- T P T' with T = Qm on each of those three blocks.
    for (int blk = 0; blk < 3; ++blk) {
        const int o = blk * 3;   // iTh, iP, iV are 0, 3, 6
        for (int k = 0; k < kN; ++k) {
            double a0 = P_[(o + 0) * kN + k], a1 = P_[(o + 1) * kN + k], a2 = P_[(o + 2) * kN + k];
            for (int r = 0; r < 3; ++r) P_[(o + r) * kN + k] = Qm.m[r * 3] * a0 + Qm.m[r * 3 + 1] * a1 + Qm.m[r * 3 + 2] * a2;
        }
        for (int k = 0; k < kN; ++k) {
            double a0 = P_[k * kN + o], a1 = P_[k * kN + o + 1], a2 = P_[k * kN + o + 2];
            for (int r = 0; r < 3; ++r) P_[k * kN + o + r] = Qm.m[r * 3] * a0 + Qm.m[r * 3 + 1] * a1 + Qm.m[r * 3 + 2] * a2;
        }
    }
    nav_.q = normalized(Q * nav_.q);
    nav_.p = Qm * nav_.p;
    nav_.v = Qm * nav_.v;
    origin_ = Qm * origin_;
    for (int j = 0; j < kMaxLandmarks; ++j) {
        if (!lm_[j].used) continue;
        lm_[j].anchor = Qm * lm_[j].anchor;
        lm_[j].frame = Qm * lm_[j].frame;
    }
    for (int j = 0; j < kMemory; ++j) {
        if (!memory_[j].used) continue;
        memory_[j].anchor = Qm * memory_[j].anchor;
        memory_[j].frame = Qm * memory_[j].frame;
    }
    // Rescale the map so that its unit stays the unit (kappa absorbs the scale).
    kappa_ = kappa;
    // The running map depth starts from the trusted points at the next assessment.
    mapDepthT_ = 0;
    blindSince_ = -1;
    scaleHistHead_ = scaleHistCount_ = 0;
    scaleUnsureUntil_ = 0;
    // x[9..11], the lever arm's correction, is not taken: a few seconds of turning leave it
    // poorly determined (measured: taking it made the lever arm worse as often as better). It
    // is in the fit so that the scale does not absorb it; the filter refines the lever arm.
    // When the fit needed it (the F test above), the scale taken is that of a lever arm off by
    // about x[9..11]: the filter's lever-arm prior is widened to at least that, so that its
    // updates can move the lever arm rather than pull the scale back to the reported one.
    if (leverFree) {
        const double d[3] = {x[9], x[10], x[11]};
        for (int k = 0; k < 3; ++k) {
            double &v = P_[(iExP + k) * kN + iExP + k];
            if (std::isfinite(d[k])) v = std::max(v, v + d[k] * d[k]);
        }
    }
    // The state's position was the camera's: from now on it is the IMU's, behind the lever arm.
    {
        Mat3 R = toMat(nav_.q);
        Vec3 lever = R * pic_;
        nav_.p = nav_.p - lever * kappa_;
        nav_.v = nav_.v - cross(R * (curW_ - bg_), lever) * kappa_;
    }
    for (int k = 0; k < kN; ++k) P_[iK * kN + k] = P_[k * kN + iK] = 0;
    P_[iK * kN + iK] = inflate * inflate * varKappa;
    double tiltSd = std::max(kAlignedTiltSd, inflate * std::sqrt(varTilt));
    for (int a = 0; a < 2; ++a) {
        double now = std::sqrt(std::max(1e-18, P_[a * kN + a]));
        if (tiltSd >= now) continue;
        double f = tiltSd / now;
        for (int k = 0; k < kN; ++k) { P_[a * kN + k] *= f; P_[k * kN + a] *= f; }
    }
    // x[6..8] corrects the bias the integrals were made with (ba_ is kept across a restart).
    for (int c = 0; c < 3; ++c) {
        double v = std::max(-2 * kAccelBiasSd, std::min(2 * kAccelBiasSd, x[6 + c]));
        if (c == 0) ba_.x += v; else if (c == 1) ba_.y += v; else ba_.z += v;
    }
    {
        // The map moves so that the IMU is at the output's origin, or after a restart where the
        // old map was given up (so the output continues). Metric position is map position over
        // kappa: kept near the origin, a later change of kappa rescales the path the head has
        // moved and not the arbitrary distance to where the map's origin happened to be
        // (measured on rendered images: a map 300 units from its origin turned a 30% scale
        // correction into a 20 m jump, reported good).
        Vec3 d = (haveAnchor_ ? restartAnchor_ * kappa_ : Vec3()) - nav_.p;
        nav_.p = nav_.p + d;
        origin_ = origin_ + d;
        for (int j = 0; j < kMaxLandmarks; ++j)
            if (lm_[j].used) lm_[j].anchor = lm_[j].anchor + d;
        for (int j = 0; j < kMemory; ++j)
            if (memory_[j].used) memory_[j].anchor = memory_[j].anchor + d;
        haveAnchor_ = false;
    }
    aligned_ = true;
    travel_ = norm(nav_.p - origin_) / kappa_;
    return true;
}

// MARK: Output

void VioFilter::poseAt(int64_t t_ns, ag_pose *out) const {
    *out = ag_pose();
    out->t_ns = t_ns;
    out->q[3] = 1;
    for (int i = 0; i < 6; ++i) out->cov[i * 6 + i] = 1e6;
    out->health = AG_HEALTH_INITIALISING;
    if (!started_ || ringCount_ == 0) return;
    Nav n = nav_;
    int64_t newest = sample(ringCount_ - 1).t;
    int64_t target = std::min(t_ns, newest);
    Vec3 bg = bg_, ba = ba_;
    double kappa = kappa_, drive = aligned_ ? kappa_ : 0.0;
    walk(tf_, target, [&](double dt, Vec3 w, Vec3 f, Vec3, Vec3) { navStep(n, dt, w - bg, f - ba, drive); });
    Vec3 w, f;
    valueAt(target, &w, &f);
    w = w - bg;
    if (t_ns > newest) navStep(n, std::min(seconds(t_ns - newest), kMaxExtrapolationS), w, f - ba, drive);
    // Map units to metres.
    Vec3 p = n.p * (1.0 / kappa), v = n.v * (1.0 / kappa);
    out->p[0] = p.x; out->p[1] = p.y; out->p[2] = p.z;
    out->q[0] = n.q.x; out->q[1] = n.q.y; out->q[2] = n.q.z; out->q[3] = n.q.w;
    out->v[0] = v.x; out->v[1] = v.y; out->v[2] = v.z;
    out->w[0] = w.x; out->w[1] = w.y; out->w[2] = w.z;
    // Covariance of [attitude, metric position]: position = map position / kappa.
    const int idx[7] = {0, 1, 2, 3, 4, 5, iK};
    double J[6][7];
    for (int i = 0; i < 6; ++i)
        for (int j = 0; j < 7; ++j) J[i][j] = 0;
    for (int i = 0; i < 3; ++i) J[i][i] = 1;
    for (int i = 0; i < 3; ++i) J[3 + i][3 + i] = 1.0 / kappa;
    J[3][6] = -p.x / kappa; J[4][6] = -p.y / kappa; J[5][6] = -p.z / kappa;
    for (int i = 0; i < 6; ++i)
        for (int j = 0; j < 6; ++j) {
            double c = 0;
            for (int a = 0; a < 7; ++a)
                for (int b = 0; b < 7; ++b) c += J[i][a] * P_[idx[a] * kN + idx[b]] * J[j][b];
            out->cov[i * 6 + j] = c;
        }
    out->health = health_;
    // No frame for a while: whatever the last one said, the pose is now the IMU alone.
    if (health_ == AG_HEALTH_GOOD && t_ns - tf_ > kDegradedNs) out->health = AG_HEALTH_DEGRADED;
}

void VioFilter::calibration(ag_calibration *out) const {
    auto sd = [this](int i) { return std::sqrt(std::max(0.0, P_[i * kN + i])); };
    bool seen = started_ && visualUpdates_ > 0;
    out->td_s = td_;
    out->td_sigma_s = sd(iTd);
    out->td_valid = seen && sd(iTd) < 0.003 ? 1 : 0;
    out->gyro_bias[0] = bg_.x; out->gyro_bias[1] = bg_.y; out->gyro_bias[2] = bg_.z;
    out->gyro_bias_valid = seen && std::max(sd(iBg), std::max(sd(iBg + 1), sd(iBg + 2))) < 1e-3 ? 1 : 0;
    out->accel_bias[0] = ba_.x; out->accel_bias[1] = ba_.y; out->accel_bias[2] = ba_.z;
    out->accel_bias_valid = seen && std::max(sd(iBa), std::max(sd(iBa + 1), sd(iBa + 2))) < 0.03 ? 1 : 0;
    out->camera = cam_;
    out->camera_valid = seen && std::max(sd(iIn), sd(iIn + 1)) < 0.25 * kFocalSd ? 1 : 0;
    out->imu_from_camera.q[0] = qic_.x; out->imu_from_camera.q[1] = qic_.y; out->imu_from_camera.q[2] = qic_.z; out->imu_from_camera.q[3] = qic_.w;
    out->imu_from_camera.p[0] = pic_.x; out->imu_from_camera.p[1] = pic_.y; out->imu_from_camera.p[2] = pic_.z;
    out->extrinsic_valid = seen && std::max(sd(iExR), std::max(sd(iExR + 1), sd(iExR + 2))) < 0.01 ? 1 : 0;
    out->visual_updates = visualUpdates_;
    out->loop_closures = recalls_;
    out->relocalisations = restarts_;
    int used = 0, remembered = 0;
    for (int j = 0; j < kMaxLandmarks; ++j) used += lm_[j].used ? 1 : 0;
    for (int i = 0; i < kMemory; ++i) remembered += memory_[i].used ? 1 : 0;
    out->landmarks = used;
    out->remembered_landmarks = remembered;
    out->scale_sigma = scaleSd_;
    out->pixel_sigma = pixelSd_;
    out->zero_velocity_updates = zeroVelocityUpdates_;
}

}  // namespace ag
