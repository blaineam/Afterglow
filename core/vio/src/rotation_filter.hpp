// The rotation-only filter (plan M2): orientation from the gyro, kept from drifting by the
// camera, on any device. Nothing here is told a rate, a time offset or a noise level:
//
//   - The gyro is integrated at whatever times its samples carry. The accelerometer levels the
//     whole map of keyframes (roll and pitch of the world), never the heading.
//   - Vision gives the rotation between the current frame and a KEYFRAME (a remembered view with
//     a frozen orientation), solved robustly with the head's translation as a nuisance
//     (relative_rotation.hpp). Looking back at a view seen before re-finds its keyframe by
//     geometry alone (track ids do not survive a look away), which is what stops yaw drift.
//   - The error state carries gyro bias, the camera-to-IMU time offset and the camera-to-IMU
//     rotation, all estimated online from the same residuals.
//   - It also carries ONE number for the camera: the scale between the rotation the camera
//     sees and the rotation the gyro measures (visualScale). Two things look alike in a
//     rotation-only tracker and both land there: an error in the reported focal length, and the
//     sideways movement of a camera that sits on a lever arm from the neck. So it is not an
//     intrinsic, it follows scene depth, and the reported camera model is not rewritten from
//     it. It exists so that a camera that reports turns a few percent large or small does not
//     drag the heading during a long turn. It wanders and is never made to forget: a leaking
//     state hands whatever it stood for to the gyro bias, which does not leak (measured: 2
//     deg/s of heading drift while walking in a circle).
//   - Distortion is NOT refined. A three-term radial correction inside the filter was built and
//     diverged on the randomised devices: lever-arm parallax over a room's depth structure
//     looks like distortion unless depth is known. That belongs to the 6DoF filter.
//   - The keyframe in use is carried in the state as well (its attitude error, three numbers).
//     A keyframe made from the current state is a CLONE of it: the two errors are the same
//     error, so a measurement between them says how the head turned since, not where it
//     points. That keeps a chain of keyframes (a long turn, a walk) from inventing heading, and
//     leaves the innovation to the states it belongs to (time offset, bias, scale). A keyframe
//     come back to after a look away is independent, with the variance it was frozen with:
//     that is the measurement that stops drift.
//   - A keyframe's capture time moves with the time-offset estimate; both ends of a
//     measurement carry the offset through the head's rate at that end.
//   - The solve also reports the head's translation over scene depth. Past a bound the
//     keyframe is "somewhere else": it is left alone for a while and a new one is made here.
//   - The filter never claims to know its attitude better than the keyframe it measures
//     against, and a keyframe made early (before the calibration settled) is re-frozen when the
//     filter comes back to it knowing more.
//
// All thresholds are angles, seconds or fractions; none is a sample count tied to a rate.
// SPDX-License-Identifier: AGPL-3.0-or-later
#pragma once
#include <cstdint>

#include "ag_vio.h"
#include "math.hpp"
#include "relative_rotation.hpp"

namespace ag {

class RotationFilter {
public:
    RotationFilter() { reset(); }
    void configure(const ag_camera &camera, Quat imuFromCamera, double tdGuessS);
    void reset();

    // False for a sample that is refused (time not advancing).
    bool pushImu(int64_t t_ns, Vec3 gyro, Vec3 accel);
    // featureBudget: the most features to use from this frame (the budget controller's figure).
    void pushFrame(int64_t t_ns, int32_t count, const ag_feature *features, int featureBudget);
    void poseAt(int64_t t_ns, ag_pose *out) const;

    double tdS() const { return td_; }
    double tdSigmaS() const;
    bool tdValid() const;
    Vec3 gyroBias() const { return bias_; }
    // The camera's rotations against the gyro's, minus one (see the notes above).
    double visualScale() const { return scale_; }
    bool gyroBiasValid() const;
    Quat imuFromCamera() const { return qic_; }
    bool extrinsicValid() const;
    int keyframes() const;
    int relocalisations() const { return relocalisations_; }
    int64_t visualUpdates() const { return visualUpdates_; }
    int64_t loopClosures() const { return loopClosures_; }

private:
    static constexpr int kN = 14;            // theta(3) bias(3) td(1) extrinsic rotation(3) keyframe offset(3) visual scale(1)
    static constexpr int kHistory = 2048;    // IMU samples kept for looking up a frame's capture time
    static constexpr int kPending = 4;       // frames waiting for the IMU to reach their capture time
    static constexpr int kFrameFeatures = kMaxPairs;
    static constexpr int kKeyframes = 48;
    static constexpr int kKeyframeFeatures = 160;
    static constexpr int kBlacklist = 1024;

    struct Sample {
        int64_t t = 0;
        Quat q;     // integration-frame-from-IMU
        Vec3 w;     // bias-corrected rate at the sample
    };
    struct Frame {
        int64_t t = 0;
        int n = 0;
        int64_t id[kFrameFeatures];
        Vec3 f[kFrameFeatures];
    };
    struct Keyframe {
        bool used = false;
        int64_t tCapture = 0, lastUsed = 0, retryAt = 0, skipUntil = 0;
        Quat q;       // world-from-IMU at capture, frozen
        Vec3 w;       // IMU rate at capture
        double td = 0;  // the time offset the capture time was computed with
        double var = 0; // how well its orientation was known when it was frozen, rad^2
        int n = 0;
        int64_t id[kKeyframeFeatures];
        Vec3 b[kKeyframeFeatures];
        uint8_t strikes[kKeyframeFeatures];
    };

    void initialise(int64_t t_ns, Vec3 gyro);
    void propagate(double dt, Vec3 w);
    void gravityUpdate(Vec3 accel, Vec3 w, double dt);
    bool update(int m, const double *H, const double *R, const double *r, double gate);
    void applyCorrection(const double *x);
    bool historyAt(int64_t t_ns, Quat *q, Vec3 *w) const;
    const Sample &at(int back) const;
    void processPending();
    void processFrame(const Frame &fr);
    Quat keyframeOrientation(const Keyframe &k) const;
    int idPairs(const Keyframe &k, const Frame &fr, Quat rel, int *ki, Vec3 *b, Vec3 *g) const;
    int geometricPairs(const Keyframe &k, const Frame &fr, Quat rel, double gate, int *ki, int *fi, Vec3 *b, Vec3 *g) const;
    bool relink(Keyframe &k, const Frame &fr, Quat rel);
    bool measure(Keyframe &k, int64_t fr_t, Vec3 wc, int n, const int *ki, const Vec3 *b, Vec3 *g, Quat rel, double alpha);
    void addKeyframe(int slot, const Frame &fr, Quat qc, Vec3 wc, int64_t tCapture, double tdUsed);
    int freeSlot() const;
    double attitudeVar() const { return (P_[0][0] + P_[1][1] + P_[2][2]) / 3; }
    void clearKeyframes();
    bool blacklisted(int64_t id) const;
    void strike(int64_t id);
    void indexFrame(const Frame &fr);
    int frameIndexOf(int64_t id) const;
    int sharedCount(const Keyframe &k) const;
    void relocalise(int64_t t_ns);

    // Configuration
    ag_camera camera_ = ag_camera();
    Quat qicConfig_;
    double tdConfig_ = 0;
    double minFov_ = 1.0;          // the smaller of the reported horizontal and vertical fields, rad

    // IMU
    Sample hist_[kHistory];
    int head_ = 0, count_ = 0;
    bool haveSample_ = false, initialised_ = false;
    int64_t firstT_ = 0, lastT_ = 0, initT_ = 0;
    Vec3 lastGyro_, accelSum_;
    int initSamples_ = 0;
    double gravity_ = 9.80665;

    // State: world-from-IMU = level_ * align_ * (integration-frame-from-IMU). align_ is
    // map-from-integration-frame (what the camera corrects); level_ is world-from-map (two
    // angles, what the accelerometer corrects).
    Quat align_, qint_, level_;
    double levelVar_ = 0;
    Vec3 bias_;
    double td_ = 0;
    Quat qic_;
    double scale_ = 0;             // the camera's rotations against the gyro's, minus one
    Vec3 repeat_;                  // the slowly varying error of measurements against the current keyframe
    double repeatVarApplied_ = 0;  // the value its covariance was last brought up to
    double repeatVar_ = 0;         // its stationary variance, rad^2
    double parallax_ = 0;          // translation over depth found by the last solve of this frame
    bool displaced_ = false;       // a keyframe was found displaced on this frame
    int reference_ = -1;           // the keyframe it belongs to
    double P_[kN][kN];

    // Vision
    Frame pending_[kPending];
    int pendingHead_ = 0, pendingCount_ = 0;
    Keyframe bank_[kKeyframes];
    int64_t lastVisualT_ = 0, lastKeyframeT_ = 0, rejectSince_ = 0;
    bool haveVisual_ = false, rejecting_ = false, lost_ = false;
    int relocalisations_ = 0;
    int64_t visualUpdates_ = 0, loopClosures_ = 0;
    double scaleEma_ = 0;          // typical bearing residual of accepted solves, rad
    struct Strike {
        int64_t id = 0;
        uint8_t n = 0;
    };
    Strike blacklist_[kBlacklist];
    static constexpr int kSlots = 1024;   // open-addressing index of the current frame's track ids
    int16_t slot_[kSlots];
    const Frame *indexed_ = nullptr;
};

}  // namespace ag
