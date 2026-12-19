// The C ABI over the core.
// SPDX-License-Identifier: AGPL-3.0-or-later
#include "ag_vio.h"

#include <algorithm>
#include <cmath>
#include <new>

#include "budget.hpp"
#include "dead_reckoning.hpp"
#include "frontend.hpp"
#include "rate_estimator.hpp"
#include "rotation_filter.hpp"
#include "vio_filter.hpp"

struct ag_vio {
    ag_config config;
    ag::DeadReckoning tracker;
    ag::RotationFilter rotation;
    ag::VioFilter vio;
    int64_t frames = 0;
    ag::RateEstimator imuRate, frameRate;
    ag::BudgetController budget;
    int64_t lastFrameT = 0;
    bool haveFrame = false;
    // The last frame pushed ran the filter: the next cost report is that frame's. A frame the
    // budget skipped costs nothing worth averaging in (feature tracks). With images the
    // front-end runs on every image, skipped or not: every image's cost is reported and the
    // budget compares the average per image with one frame's share (imageCost).
    bool costPending = false;
    bool imageCost = false;
    // The frame interval the device delivers when it keeps up: the shortest recent median,
    // relaxing towards the current one over kNominalTauS. When the device falls behind and
    // drops every other frame the delivered interval doubles, but the time a frame may take
    // must not.
    double nominalPeriodS = 0;
    int32_t rejected = 0;
    // The image front-end (ag_push_image) and the gyro it predicts with: the last samples, by
    // time, so the rotation between two capture times can be integrated whatever the rates.
    ag::FrontEnd frontEnd;
    static constexpr int kGyroRing = 4096;
    int64_t gyroT[kGyroRing];
    ag::Vec3 gyroW[kGyroRing];
    int gyroHead = 0, gyroCount = 0;
    int64_t lastCaptureNs = 0;
    bool haveCapture = false;
};

namespace {

bool cameraOk(const ag_camera &c) {
    if (c.model != AG_CAMERA_RADTAN && c.model != AG_CAMERA_KANNALA_BRANDT) return false;
    if (c.width <= 0 || c.height <= 0) return false;
    if (!(c.fx > 0) || !(c.fy > 0) || !std::isfinite(c.fx) || !std::isfinite(c.fy)) return false;
    if (!std::isfinite(c.cx) || !std::isfinite(c.cy)) return false;
    for (double d : c.dist) if (!std::isfinite(d)) return false;
    return true;
}

bool configOk(const ag_config &c) {
    if (c.struct_size != sizeof(ag_config)) return false;
    if (c.tracker != AG_TRACKER_DEAD_RECKONING && c.tracker != AG_TRACKER_ROTATION && c.tracker != AG_TRACKER_VIO) return false;
    if (!cameraOk(c.camera)) return false;
    double n = 0;
    for (double q : c.imu_from_camera.q) { if (!std::isfinite(q)) return false; n += q * q; }
    if (std::fabs(n - 1.0) > 1e-3) return false;
    for (double p : c.imu_from_camera.p) if (!std::isfinite(p)) return false;
    if (!std::isfinite(c.td_guess_s)) return false;
    if (c.min_features < 1 || c.max_features < c.min_features) return false;
    if (!(c.time_budget_share >= 0) || c.time_budget_share > 1) return false;
    return true;
}

void resetState(ag_vio *h) {
    h->tracker.reset();
    const ag_transform &e = h->config.imu_from_camera;
    h->rotation.configure(h->config.camera, ag::Quat{e.q[0], e.q[1], e.q[2], e.q[3]}, h->config.td_guess_s);
    h->vio.configure(h->config.camera, ag::Quat{e.q[0], e.q[1], e.q[2], e.q[3]}, ag::Vec3{e.p[0], e.p[1], e.p[2]}, h->config.td_guess_s);
    h->frames = 0;
    h->imuRate.reset();
    h->frameRate.reset();
    int thermal = h->budget.thermal();
    h->budget.configure(h->config.min_features, h->config.max_features, h->config.time_budget_share);
    h->budget.setThermal(thermal);
    h->lastFrameT = 0;
    h->haveFrame = false;
    h->costPending = false;
    h->imageCost = false;
    h->nominalPeriodS = 0;
    h->rejected = 0;
    h->frontEnd.reset();
    h->gyroHead = 0;
    h->gyroCount = 0;
    h->haveCapture = false;
    h->lastCaptureNs = 0;
}

const double kNominalTauS = 30.0;

// The 6DoF filter carries one landmark for every few features of the budget: its cost grows with
// the square of the landmark count, and the rest of the features are its reserve.
int landmarkBudget(const ag_vio *h) { return h->budget.features() / 4; }

int pushFrameTime(ag_vio *h, int64_t t_ns, int64_t exposure_ns) {
    if (exposure_ns < 0) { ++h->rejected; return AG_ERR_VALUE; }
    if (h->haveFrame && t_ns <= h->lastFrameT) { ++h->rejected; return AG_ERR_TIME; }
    double dt = h->haveFrame ? double(t_ns - h->lastFrameT) * 1e-9 : 0;
    h->haveFrame = true;
    h->lastFrameT = t_ns;
    h->frameRate.push(t_ns);
    double p = h->frameRate.periodS();
    if (p > 0) {
        if (!(h->nominalPeriodS > 0) || p < h->nominalPeriodS) h->nominalPeriodS = p;
        else h->nominalPeriodS += (p - h->nominalPeriodS) * std::min(1.0, dt / kNominalTauS);
    }
    return AG_OK;
}

// The tracker's current guesses the front-end predicts with: time offset, gyro bias, camera
// lens and camera-to-IMU rotation (running estimates, valid or not yet: they start at the
// platform's report and only get better).
void predictionModel(const ag_vio *h, double *td, ag::Vec3 *bias, ag::Quat *qic, ag_camera *cam) {
    const ag_transform &e = h->config.imu_from_camera;
    *td = h->config.td_guess_s;
    *bias = ag::Vec3{};
    *qic = ag::Quat{e.q[0], e.q[1], e.q[2], e.q[3]};
    *cam = h->config.camera;
    if (h->config.tracker == AG_TRACKER_VIO) {
        ag_calibration c = ag_calibration();
        h->vio.calibration(&c);
        *td = c.td_s;
        *bias = ag::Vec3{c.gyro_bias[0], c.gyro_bias[1], c.gyro_bias[2]};
        *qic = ag::normalized(ag::Quat{c.imu_from_camera.q[0], c.imu_from_camera.q[1], c.imu_from_camera.q[2], c.imu_from_camera.q[3]});
        *cam = c.camera;
    } else if (h->config.tracker == AG_TRACKER_ROTATION) {
        *td = h->rotation.tdS();
        *bias = h->rotation.gyroBias();
        *qic = h->rotation.imuFromCamera();
    }
    if (!std::isfinite(*td)) *td = h->config.td_guess_s;
}

// The gyro's rotation imu(t1)-from-imu(t0) (t0 < t1, IMU clock), bias removed: midpoint steps
// between samples, the rate held past the newest sample for a few of the IMU's own measured
// periods (an image may arrive just before the samples that cover it). False (no prediction)
// with no samples, when t1 is not after t0, when t0 is older than the oldest sample kept (a
// pause longer than the ring, e.g. the app in the background) or when the newest sample is too
// far behind t1: a guess across a gap is worse than none.
// The longest the newest gyro rate is held past the last sample (see gyroRotation).
constexpr int64_t kGyroHoldNs = 100000000;

bool gyroRotation(const ag_vio *h, int64_t t0, int64_t t1, ag::Vec3 bias, ag::Quat *out) {
    *out = ag::Quat{};
    if (h->gyroCount == 0 || t1 <= t0) return false;
    const int n = h->gyroCount, oldest = (h->gyroHead - n + ag_vio::kGyroRing) % ag_vio::kGyroRing;
    auto at = [&](int k) { return (oldest + k) % ag_vio::kGyroRing; };
    if (t0 < h->gyroT[at(0)]) return false;
    // The newest rate is held past the last sample only across a short gap: the capture time
    // may run ahead of the IMU by the camera-to-IMU offset and delivery (tens of milliseconds,
    // so 4 IMU periods alone refuse most frames at a high IMU rate), not across a pause.
    const double imuPeriod = h->imuRate.periodS();
    const int64_t hold = std::max<int64_t>(int64_t(std::llround(4.0 * std::max(0.0, imuPeriod) * 1e9)), kGyroHoldNs);
    if (t1 - h->gyroT[at(n - 1)] > hold) return false;
    // The rate at time t: linear between samples, held outside.
    auto rate = [&](int64_t t) {
        if (t <= h->gyroT[at(0)]) return h->gyroW[at(0)] - bias;
        if (t >= h->gyroT[at(n - 1)]) return h->gyroW[at(n - 1)] - bias;
        int lo = 0, hi = n - 1;
        while (hi - lo > 1) { int mid = (lo + hi) / 2; if (h->gyroT[at(mid)] <= t) lo = mid; else hi = mid; }
        int a = at(lo), b = at(hi);
        double f = double(t - h->gyroT[a]) / double(h->gyroT[b] - h->gyroT[a]);
        return h->gyroW[a] + (h->gyroW[b] - h->gyroW[a]) * f - bias;
    };
    // Integration knots: t0, every sample inside, t1.
    ag::Quat q;
    int64_t prev = t0;
    ag::Vec3 wPrev = rate(t0);
    int k = 0;
    while (k < n && h->gyroT[at(k)] <= t0) ++k;
    for (;; ++k) {
        int64_t t = k < n && h->gyroT[at(k)] < t1 ? h->gyroT[at(k)] : t1;
        ag::Vec3 w = rate(t);
        double dt = double(t - prev) * 1e-9;
        q = ag::normalized(q * ag::expq((wPrev + w) * (0.5 * dt)));
        prev = t;
        wPrev = w;
        if (t >= t1) break;
    }
    // q is imu(t0)-from-imu(t1): the body rotates by it. imu(t1)-from-imu(t0) is its inverse.
    *out = ag::conj(q);
    return true;
}

}  // namespace

extern "C" {

uint32_t ag_abi_version(void) { return AG_ABI_VERSION; }

ag_config ag_default_config(void) {
    ag_config c = ag_config();
    c.struct_size = sizeof(ag_config);
    c.tracker = AG_TRACKER_DEAD_RECKONING;
    c.camera.model = AG_CAMERA_RADTAN;
    c.camera.width = 640;
    c.camera.height = 480;
    c.camera.fx = c.camera.fy = 320;
    c.camera.cx = 320;
    c.camera.cy = 240;
    c.imu_from_camera.q[3] = 1;
    c.min_features = 40;
    c.max_features = 300;
    return c;
}

ag_vio *ag_create(const ag_config *config) {
    if (!config || !configOk(*config)) return nullptr;
    ag_vio *h = new (std::nothrow) ag_vio();
    if (!h) return nullptr;
    h->config = *config;
    resetState(h);
    return h;
}

void ag_destroy(ag_vio *h) { delete h; }

void ag_reset(ag_vio *h) {
    if (h) resetState(h);
}

int ag_push_imu(ag_vio *h, int64_t t_ns, const double gyro[3], const double accel[3]) {
    if (!h || !gyro || !accel) return AG_ERR_ARGUMENT;
    ag::Vec3 g{gyro[0], gyro[1], gyro[2]}, a{accel[0], accel[1], accel[2]};
    if (!ag::finite(g) || !ag::finite(a)) { ++h->rejected; return AG_ERR_VALUE; }
    bool ok = h->config.tracker == AG_TRACKER_VIO ? h->vio.pushImu(t_ns, g, a)
        : h->config.tracker == AG_TRACKER_ROTATION ? h->rotation.pushImu(t_ns, g, a) : h->tracker.pushImu(t_ns, g, a);
    if (!ok) { ++h->rejected; return AG_ERR_TIME; }
    h->imuRate.push(t_ns);
    h->gyroT[h->gyroHead] = t_ns;
    h->gyroW[h->gyroHead] = g;
    h->gyroHead = (h->gyroHead + 1) % ag_vio::kGyroRing;
    h->gyroCount = std::min(h->gyroCount + 1, ag_vio::kGyroRing);
    return AG_OK;
}

int ag_push_features(ag_vio *h, int64_t t_ns, int64_t exposure_ns, int32_t count, const ag_feature *features) {
    if (!h || count < 0 || (count > 0 && !features)) return AG_ERR_ARGUMENT;
    for (int32_t i = 0; i < count; ++i) {
        if (!std::isfinite(features[i].u) || !std::isfinite(features[i].v)) { ++h->rejected; return AG_ERR_VALUE; }
    }
    // Both trackers learn the frame timing from the stamps; dead reckoning ignores the tracks.
    int rc = pushFrameTime(h, t_ns, exposure_ns);
    if (rc != AG_OK) return rc;
    if (h->config.tracker == AG_TRACKER_DEAD_RECKONING) { h->costPending = true; return rc; }
    // The budget controller decides how many features are used and on which frames.
    if (h->frames++ % std::max(1, h->budget.divisor()) != 0) { h->costPending = h->imageCost; return AG_OK; }
    h->costPending = true;
    if (h->config.tracker == AG_TRACKER_ROTATION) h->rotation.pushFrame(t_ns, count, features, h->budget.features());
    else h->vio.pushFrame(t_ns, count, features, landmarkBudget(h));
    return AG_OK;
}

int ag_push_image(ag_vio *h, int64_t t_ns, int64_t exposure_ns, int32_t width, int32_t height,
                  int32_t stride, const uint8_t *luma) {
    if (!h || !luma || width < 32 || height < 32 || stride < width) return AG_ERR_ARGUMENT;
    if (exposure_ns < 0) { ++h->rejected; return AG_ERR_VALUE; }
    if (h->haveFrame && t_ns <= h->lastFrameT) { ++h->rejected; return AG_ERR_TIME; }
    ag::FrontEndInput in;
    in.luma = luma;
    in.width = width;
    in.height = height;
    in.stride = stride;
    double td;
    ag::Vec3 bias;
    ag::Quat qic;
    predictionModel(h, &td, &bias, &qic, &in.camera);
    // The capture time on the IMU clock (td as the tracker has it now), and the gyro's rotation
    // since the last image, turned into the camera frame: camera(now) from camera(before).
    int64_t capture = t_ns - int64_t(std::llround(td * 1e9));
    ag::Quat imuRot;
    if (h->haveCapture && gyroRotation(h, h->lastCaptureNs, capture, bias, &imuRot)) {
        in.rotation = ag::normalized(ag::conj(qic) * imuRot * qic);
        in.haveRotation = true;
    }
    h->budget.setImageWidth(width);
    in.reduction = h->budget.reduction();
    in.targetFeatures = h->budget.features();
    in.pressure = h->budget.divisor() > 1 ? 2 : h->budget.features() <= h->config.min_features ? 1 : 0;
    // Everything ag_push_features could refuse was checked above (time, exposure; the front-end's
    // positions are finite), so the front-end's state never runs ahead of the filter's.
    h->imageCost = true;
    if (!h->frontEnd.process(in)) {
        // The image could not be used (an allocation failed): the frame's timing still counts,
        // as a frame with no tracks, and the gyro's prediction starts over at the next image.
        ++h->rejected;
        h->haveCapture = false;
        int rc = ag_push_features(h, t_ns, exposure_ns, 0, nullptr);
        return rc == AG_OK ? AG_ERR_VALUE : rc;
    }
    h->lastCaptureNs = capture;
    h->haveCapture = true;
    return ag_push_features(h, t_ns, exposure_ns, h->frontEnd.count(), h->frontEnd.out());
}

int ag_set_thermal(ag_vio *h, int32_t level) {
    if (!h || level < AG_THERMAL_NOMINAL || level > AG_THERMAL_CRITICAL) return AG_ERR_ARGUMENT;
    h->budget.setThermal(level);
    return AG_OK;
}

int ag_report_frame_cost(ag_vio *h, int64_t cost_ns) {
    if (!h || cost_ns < 0) return AG_ERR_ARGUMENT;
    // Feature tracks: only the cost of a frame that ran the filter, once. Images: every image's
    // (the front-end ran on each), averaged per image.
    if (!h->costPending) return AG_OK;
    h->costPending = false;
    h->budget.report(double(cost_ns) * 1e-9, h->nominalPeriodS, h->imageCost);
    return AG_OK;
}

int ag_pose_at(const ag_vio *h, int64_t t_ns, ag_pose *out) {
    if (!h || !out) return AG_ERR_ARGUMENT;
    if (h->config.tracker == AG_TRACKER_VIO) h->vio.poseAt(t_ns, out);
    else if (h->config.tracker == AG_TRACKER_ROTATION) h->rotation.poseAt(t_ns, out);
    else h->tracker.poseAt(t_ns, out);
    return AG_OK;
}

int ag_get_frontend_stats(const ag_vio *h, ag_frontend_stats *out) {
    if (!h || !out) return AG_ERR_ARGUMENT;
    *out = h->frontEnd.stats();
    return AG_OK;
}

int ag_get_tracks(const ag_vio *h, int32_t capacity, ag_feature *out, int32_t *count) {
    if (!h || !count || capacity < 0 || (capacity > 0 && !out)) return AG_ERR_ARGUMENT;
    int32_t n = std::min(capacity, int32_t(h->frontEnd.count()));
    for (int32_t i = 0; i < n; ++i) out[i] = h->frontEnd.out()[i];
    *count = n;
    return AG_OK;
}

int ag_get_calibration(const ag_vio *h, ag_calibration *out) {
    if (!h || !out) return AG_ERR_ARGUMENT;
    *out = ag_calibration();
    out->imu_rate_hz = h->imuRate.rateHz();
    out->frame_rate_hz = h->frameRate.rateHz();
    out->frame_drop_fraction = h->frameRate.dropFraction();
    out->frame_jitter_s = h->frameRate.jitterS();
    // The guesses are passed back with the valid flags down, so no caller mistakes them for
    // estimates; the rotation tracker then fills in what it has estimated.
    out->td_s = h->config.td_guess_s;
    out->camera = h->config.camera;
    out->imu_from_camera = h->config.imu_from_camera;
    out->feature_budget = h->budget.features();
    out->update_divisor = h->budget.divisor();
    out->thermal = h->budget.thermal();
    out->rejected_samples = h->rejected;
    out->scale_sigma = 1;
    if (h->config.tracker == AG_TRACKER_VIO) h->vio.calibration(out);
    if (h->config.tracker == AG_TRACKER_ROTATION) {
        const ag::RotationFilter &r = h->rotation;
        out->td_s = r.tdS();
        out->td_valid = r.tdValid() ? 1 : 0;
        out->td_sigma_s = r.tdSigmaS();
        ag::Vec3 b = r.gyroBias();
        out->gyro_bias[0] = b.x; out->gyro_bias[1] = b.y; out->gyro_bias[2] = b.z;
        out->gyro_bias_valid = r.gyroBiasValid() ? 1 : 0;
        // Only the rotation of the extrinsic is estimated; the lever arm is the configured one.
        ag::Quat q = r.imuFromCamera();
        out->imu_from_camera.q[0] = q.x; out->imu_from_camera.q[1] = q.y; out->imu_from_camera.q[2] = q.z; out->imu_from_camera.q[3] = q.w;
        out->extrinsic_valid = r.extrinsicValid() ? 1 : 0;
        out->visual_scale = r.visualScale();
        out->keyframes = r.keyframes();
        out->visual_updates = r.visualUpdates();
        out->loop_closures = r.loopClosures();
        out->relocalisations = r.relocalisations();
    }
    return AG_OK;
}

}  // extern "C"
