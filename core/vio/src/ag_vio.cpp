// The C ABI over the core.
// SPDX-License-Identifier: AGPL-3.0-or-later
#include "ag_vio.h"

#include <algorithm>
#include <cmath>
#include <new>

#include "budget.hpp"
#include "dead_reckoning.hpp"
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
    // budget skipped costs nothing worth averaging in.
    bool costPending = false;
    // The frame interval the device delivers when it keeps up: the shortest recent median,
    // relaxing towards the current one over kNominalTauS. When the device falls behind and
    // drops every other frame the delivered interval doubles, but the time a frame may take
    // must not.
    double nominalPeriodS = 0;
    int32_t rejected = 0;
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
    h->nominalPeriodS = 0;
    h->rejected = 0;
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
    if (h->frames++ % std::max(1, h->budget.divisor()) != 0) { h->costPending = false; return AG_OK; }
    h->costPending = true;
    if (h->config.tracker == AG_TRACKER_ROTATION) h->rotation.pushFrame(t_ns, count, features, h->budget.features());
    else h->vio.pushFrame(t_ns, count, features, landmarkBudget(h));
    return AG_OK;
}

int ag_push_image(ag_vio *h, int64_t, int64_t, int32_t, int32_t, int32_t, const uint8_t *) {
    if (!h) return AG_ERR_ARGUMENT;
    // The pixel front-end (pyramid, corners, KLT) is a later stage.
    return AG_ERR_UNSUPPORTED;
}

int ag_set_thermal(ag_vio *h, int32_t level) {
    if (!h || level < AG_THERMAL_NOMINAL || level > AG_THERMAL_CRITICAL) return AG_ERR_ARGUMENT;
    h->budget.setThermal(level);
    return AG_OK;
}

int ag_report_frame_cost(ag_vio *h, int64_t cost_ns) {
    if (!h || cost_ns < 0) return AG_ERR_ARGUMENT;
    // Only the cost of a frame that ran the filter, once.
    if (!h->costPending) return AG_OK;
    h->costPending = false;
    h->budget.report(double(cost_ns) * 1e-9, h->nominalPeriodS);
    return AG_OK;
}

int ag_pose_at(const ag_vio *h, int64_t t_ns, ag_pose *out) {
    if (!h || !out) return AG_ERR_ARGUMENT;
    if (h->config.tracker == AG_TRACKER_VIO) h->vio.poseAt(t_ns, out);
    else if (h->config.tracker == AG_TRACKER_ROTATION) h->rotation.poseAt(t_ns, out);
    else h->tracker.poseAt(t_ns, out);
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
