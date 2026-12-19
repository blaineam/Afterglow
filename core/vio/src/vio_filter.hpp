// The mono-inertial 6DoF filter (plan M3): position, orientation and velocity from one camera's
// feature tracks and the IMU, on any device. Nothing here is told a rate, a time offset, a lens
// or a noise level that it does not also estimate or bound:
//
//   - One extended Kalman filter over the IMU state (attitude, position, velocity, gyro and
//     accelerometer bias), the device's calibration (camera-to-IMU time offset, camera-to-IMU
//     rotation and lever arm, focal lengths, principal point, four distortion coefficients) and
//     a bounded set of landmarks. The reported camera and mounting are the starting guess; each
//     calibration state has a prior width and stays inside a bound.
//   - A landmark is three numbers (two image-plane coordinates and an inverse depth) in a frame
//     frozen where it was first seen. Inverse depth keeps a point of unknown depth usable from
//     its first frame.
//   - Position, velocity and the landmarks are kept in MAP UNITS (the first landmark's depth is
//     one), and metric scale is one more state (map units per metre). The camera then measures
//     a map whose own geometry is well conditioned from the first frame, and scale enters only
//     where the accelerometer is integrated.
//   - Start-up has two stages. First the map and the head's path are built in map units from
//     the camera and the gyro alone (the accelerometer is not used for translation, and the
//     lens, the lever arm and the accelerometer bias are held at their guesses). Meanwhile the
//     accelerometer is integrated beside it, and one small linear least-squares problem over
//     the last few seconds asks: which scale, which tilt of gravity and which accelerometer
//     bias make the two paths agree? It is linear because the unknowns are scale and scale
//     times tilt and bias; a Kalman filter linearised around a scale that is wrong by a factor
//     of three is not (measured: it settled on a scale 3.7 times wrong while claiming 3%).
//     When that answer is sharp enough the filter takes it, and from then on the accelerometer
//     drives the translation and everything is refined together. A head that never moves never
//     gets there: orientation is reported, position stays "initialising".
//   - A new landmark is on probation: its measurements correct only itself (a consider-state
//     update), so a point on a moving hand cannot pull the head. After a time and a few accepted
//     frames it is trusted and corrects everything. Landmarks that keep failing the gate are
//     dropped and their track is refused from then on.
//   - A landmark that leaves the filter is remembered (position and its own uncertainty). A new
//     track that lands on a remembered point's predicted pixel for several frames in a row
//     brings it back as that point. That is what holds position after a look away. The
//     association is by geometry alone, because a feature track carries no appearance; a pixel
//     front-end should confirm it with the patch. RECALL IS SWITCHED OFF (kRecall in the .cpp):
//     on the sweep it made things worse (seated median ATE 1.9 -> 3.1 cm, RPE over 1 s doubled),
//     most likely because a wrong geometric match pulls the pose. Points are still remembered.
//   - A head moving faster than 3 m/s means the filter has diverged: it reports lost and starts
//     over (that turned silent divergences in rolling-shutter and low-texture runs into losses).
//   - A frame stamped t is processed at t minus the time offset; the pose asked for at any other
//     time is integrated from there over the buffered IMU samples (backwards too).
//   - Pixel noise is taken from the residuals of trusted landmarks. The landmark count follows
//     the budget controller.
//   - Health: initialising until metric scale is known well enough for the distance moved so
//     far; degraded when few landmarks hold; lost after a time without them or when most are
//     refused, and then it starts over where it was, keeping what it learned about the device.
//
// No allocation after construction: every buffer is a fixed array inside the object.
// SPDX-License-Identifier: AGPL-3.0-or-later
#pragma once
#include <cstdint>

#include "ag_vio.h"
#include "math.hpp"

namespace ag {

class VioFilter {
public:
    static constexpr int kMaxLandmarks = 48;
    static constexpr int kMinLandmarks = 12;

    VioFilter() { reset(); }
    void configure(const ag_camera &camera, Quat imuFromCameraQ, Vec3 imuFromCameraP, double tdGuessS);
    void reset();

    // False for a sample that is refused (time not advancing).
    bool pushImu(int64_t t_ns, Vec3 gyro, Vec3 accel);
    // landmarkBudget: the most landmarks to carry (from the budget controller).
    void pushFrame(int64_t t_ns, int32_t count, const ag_feature *features, int landmarkBudget);
    int64_t framesDropped() const { return framesDropped_; }   // frames that waited too long for the IMU
    void poseAt(int64_t t_ns, ag_pose *out) const;
    void calibration(ag_calibration *out) const;

private:
    static constexpr int kBase = 31;
    static constexpr int kNav = 16;   // attitude, position, velocity, biases, scale: what the IMU moves
    static constexpr int kN = kBase + 3 * kMaxLandmarks;
    static constexpr int kRing = 2048;
    static constexpr int kPending = 32;   // also bounded in time (kPendingNs)
    static constexpr int kFrameFeatures = 320;
    static constexpr int kSlots = 1024;
    static constexpr int kBlacklist = 1024;
    static constexpr int kCols = 25;
    static constexpr int kMemory = 512;
    static constexpr int kCandidates = 64;
    enum { iTh = 0, iP = 3, iV = 6, iBg = 9, iBa = 12, iK = 15, iTd = 16, iExR = 17, iExP = 20, iIn = 23 };

    struct Imu {
        int64_t t = 0;
        Vec3 w, f;
    };
    struct Nav {
        Quat q;
        Vec3 p, v;   // in map units (see kappa_)
    };
    struct Frame {
        int64_t t = 0;
        int n = 0;
        int64_t id[kFrameFeatures];
        double u[kFrameFeatures], v[kFrameFeatures];
    };
    struct Landmark {
        bool used = false, trusted = false, seen = false;
        int64_t track = 0, bornT = 0;
        Vec3 anchor;      // where the camera was when it was first seen (a constant, not a state)
        Mat3 frame;       // world-from-camera then (a constant)
        double s[3] = {0, 0, 0};  // alpha, beta, inverse depth in that frame
        int hits = 0, strikes = 0;
        int64_t strikeSince = 0;    // time of the first of the current run of refusals
        double u = 0, v = 0;        // where it was last observed
        double refU = 0, refV = 0;  // where it was when the stillness reference was taken
    };
    // A landmark that left the filter, kept so that it can be found again.
    struct Memory {
        bool used = false;
        Vec3 anchor;
        Mat3 frame;
        double s[3] = {0, 0, 0};
        double cov[9] = {0, 0, 0, 0, 0, 0, 0, 0, 0};
        int64_t leftT = 0;
        double u = 0, v = 0;  // predicted pixel in the current frame
        bool visible = false;
    };
    // A new track that sits on a remembered point's predicted pixel.
    struct Candidate {
        int64_t track = 0;
        int memory = -1;
        int hits = 0;
        int64_t lastT = 0;
        double sumU = 0, sumV = 0;
    };
    struct Linear {
        double r[2];
        double H[2][kCols];
        int col[kCols];
        double uv[2];
    };

    // IMU buffer
    const Imu &sample(int o) const;   // oldest first
    void valueAt(int64_t t, Vec3 *w, Vec3 *f) const;
    int firstAfter(int64_t t) const;
    template <class Step> void walk(int64_t t0, int64_t t1, Step step) const;
    static void navStep(Nav &n, double dt, Vec3 w, Vec3 f, double kappa);

    void startNav(int64_t t);
    void restart(int64_t t);
    void priors(bool navOnly);
    void propagateTo(int64_t tc);
    void applyPropagation();
    void processPending();
    void processFrame(const Frame &fr);
    ag_camera cameraFor(const double *s) const;
    bool linearise(int j, double u, double v, Linear *out) const;
    // Applies the measurement if its chi-square is inside the gate. full: corrects every state;
    // otherwise only landmark j (a consider-state update).
    bool update(const Linear &l, bool full, int j, double gate, double *chi2);
    void velocityUpdate(int axis, double value, double var);
    void inject(const double *dx);
    void clearLandmark(int j);
    bool addLandmark(int j, int64_t track, double u, double v, int64_t t);
    void remember(int j, int64_t t);
    void recall(const Frame &fr, int64_t t, const uint8_t *taken, uint8_t *claimed);
    void stillness(int64_t t, double frameDt);
    void addLandmarks(const Frame &fr, int64_t t, const uint8_t *taken, const uint8_t *claimed);
    void recordAlignment(int64_t t);
    bool solveAlignment(int64_t t);
    // Map units per metre of the lever arm: zero until metric scale is known.
    double leverKappa() const { return aligned_ ? kappa_ : 0.0; }
    bool considered(int i) const { return !aligned_ && ((i >= iBa && i <= iK) || (i >= iExP && i < kBase)); }
    void indexFrame(const Frame &fr);
    int frameIndexOf(int64_t id) const;
    bool blacklisted(int64_t id) const;
    void blacklist(int64_t id);
    void assess(int64_t t, int accepted, int offered);
    bool finiteState() const;

    // Configuration
    ag_camera cam0_ = ag_camera();
    Quat qicConfig_;
    Vec3 picConfig_;
    double tdConfig_ = 0;

    // IMU
    Imu ring_[kRing];
    int ringHead_ = 0, ringCount_ = 0;
    bool haveSample_ = false, gravityKnown_ = false, started_ = false;
    int64_t firstT_ = 0, lastT_ = 0;
    Vec3 accelSum_;
    int initSamples_ = 0;

    // State. The error state is [attitude, position, velocity, gyro bias, accel bias, scale,
    // time offset, extrinsic rotation, extrinsic translation, intrinsics(8), landmarks(3 each)].
    // Position, velocity and the landmarks are in MAP UNITS: the unit is set by the first
    // landmarks (their mean depth is about one). kappa_ is map units per metre. So the camera
    // measures a map whose own geometry is well conditioned from the first frame, metric scale
    // is one number that enters only where the accelerometer is integrated (linearly), and no
    // camera measurement can pretend to know it.
    Nav nav_;
    double kappa_ = 1.0;
    // The scale over the last few seconds (log) and the relative sigma the filter claimed for it
    // at each sample: a scale that has since moved further than one of those claims allows is
    // not known (see assess()).
    struct ScaleSample { int64_t t; double ln, sd; };
    static constexpr int kScaleHist = 16;
    ScaleSample scaleHist_[kScaleHist];
    int scaleHistHead_ = 0, scaleHistCount_ = 0;
    int64_t scaleUnsureUntil_ = 0;
    // The trusted map's running median inverse depth (log; held while blind), and since when
    // most of the map has been much further than that (the filter explaining away a wrong
    // velocity by pushing the points to infinity, where translation is not seen; see assess()).
    double mapDepthLn_ = 0;
    int64_t mapDepthT_ = 0;
    int64_t blindSince_ = -1;
    // Where the IMU last was with good health (metres, output frame) when a restart threw the
    // scale away (a position the filter did not stand behind is no anchor): the next
    // scale fit puts the new map there, so that the output does not jump by the new map's
    // arbitrary origin and unit (the head's motion while scale was being found is the error).
    Vec3 restartAnchor_, lastGood_;
    bool haveAnchor_ = false, haveLastGood_ = false;
    Vec3 bg_, ba_;
    double td_ = 0;
    Quat qic_;
    Vec3 pic_;
    double intr_[8] = {0, 0, 0, 0, 0, 0, 0, 0};
    ag_camera cam_ = ag_camera();
    Landmark lm_[kMaxLandmarks];
    double P_[kN * kN];
    int n_ = kBase;               // states in use: kBase + 3 * slotLimit_
    int slotLimit_ = kMinLandmarks;
    int64_t tf_ = 0;              // the time the state is at
    Vec3 curW_, curF_;            // raw IMU values at tf_
    double Phi_[kNav][kNav], Qa_[kNav][kNav];

    // Start-up: the camera's path in map units beside the accelerometer's integrals.
    static constexpr int kAlign = 192;
    struct Align {
        double t = 0;       // seconds since the stage began
        Vec3 p;             // the camera's position in map units
        Vec3 lever;         // camera from IMU in metres, map axes (the current guess)
        Mat3 R;             // world-from-IMU then (map axes): the lever arm's correction turns with it
        Vec3 s1, s2;        // single and double integral of the specific force, map frame
        Mat3 m1, m2;        // single and double integral of the attitude
    };
    bool aligned_ = false;  // metric scale found: the accelerometer drives the translation
    Align align_[kAlign];
    int alignHead_ = 0, alignCount_ = 0;
    Align acc_;             // the running integrals
    double accDt_ = 0;
    double intrSd_[8] = {0, 0, 0, 0, 0, 0, 0, 0};

    // Vision
    Frame pending_[kPending];
    int pendingHead_ = 0, pendingCount_ = 0;
    int budget_ = kMaxLandmarks;
    int16_t slot_[kSlots];
    const Frame *indexed_ = nullptr;
    int64_t blacklist_[kBlacklist];
    Memory memory_[kMemory];
    int memoryNext_ = 0;
    Candidate cand_[kCandidates];
    double pixelSd_ = 1.0;
    double pixelScale_ = 1.0;     // image width over the 640 the pixel constants are written for
    int64_t framesDropped_ = 0;

    // Stillness
    int64_t stillSince_ = 0;
    bool still_ = false;

    // Health
    int health_ = AG_HEALTH_INITIALISING;
    int64_t lastVisualT_ = 0, startT_ = 0, rejectSince_ = 0, lastFrameT_ = 0;
    bool rejecting_ = false;
    double scaleSd_ = 1.0, travel_ = 0;
    Vec3 origin_;
    int trusted_ = 0;
    int restarts_ = 0;
    int64_t visualUpdates_ = 0, recalls_ = 0, zeroVelocityUpdates_ = 0;
};

}  // namespace ag
