// Afterglow XR visual-inertial tracker core: the flat C ABI.
// SPDX-License-Identifier: AGPL-3.0-or-later
//
// Portable C99 surface over a C++17 core. No platform headers, no I/O, no clock, no threads and
// no global state: the caller passes every timestamp (int64 nanoseconds on ONE monotonic clock,
// the IMU's) and every measurement. Nothing in here is specific to one phone: rates, drops,
// time offset, intrinsics and extrinsic are estimated online and read back with
// ag_get_calibration; the values in ag_config are starting guesses only.
//
// Conventions
//   World: gravity-aligned, z up, yaw and origin arbitrary (set at initialisation).
//   Pose: world-from-IMU. Quaternions are Hamilton, stored x, y, z, w.
//   Camera frame: x right, y down, z forward. Pixels: u right, v down, origin at the corner
//   of the top-left pixel.
//   Time offset td: a frame stamped t was captured at t - td on the IMU clock.
#ifndef AG_VIO_H
#define AG_VIO_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define AG_ABI_VERSION 5u

typedef struct ag_vio ag_vio;

enum { AG_OK = 0, AG_ERR_ARGUMENT = -1, AG_ERR_TIME = -2, AG_ERR_VALUE = -3, AG_ERR_UNSUPPORTED = -4 };

// Camera models. Coefficients in ag_camera.dist:
//   AG_CAMERA_RADTAN:          k1, k2, p1, p2, k3 (pinhole with radial-tangential distortion)
//   AG_CAMERA_KANNALA_BRANDT:  k1, k2, k3, k4     (equidistant fisheye)
enum { AG_CAMERA_RADTAN = 0, AG_CAMERA_KANNALA_BRANDT = 1 };

typedef struct ag_camera {
    int32_t model;
    int32_t width, height;
    double fx, fy, cx, cy;
    double dist[8];
} ag_camera;

// Rigid transform a-from-b: x_a = R(q) x_b + p.
typedef struct ag_transform {
    double q[4];
    double p[3];
} ag_transform;

// AG_TRACKER_DEAD_RECKONING: gyro and accelerometer integration, no camera (a floor to beat).
// AG_TRACKER_ROTATION: orientation only (3DoF). Gyro, kept from drifting by the camera's feature
//   tracks; estimates gyro bias, the time offset and the camera-to-IMU rotation online. Position
//   is reported as the origin with a very large variance.
// AG_TRACKER_VIO: 6DoF from one camera and the IMU. Position, orientation and velocity in a
//   gravity-aligned metric world; estimates the IMU biases, the time offset, the camera-to-IMU
//   rotation and lever arm, focal lengths, principal point and four distortion coefficients
//   online, each inside a bound around what ag_config reports. Health is AG_HEALTH_INITIALISING
//   until metric scale is known well enough for the distance moved so far.
enum { AG_TRACKER_DEAD_RECKONING = 0, AG_TRACKER_ROTATION = 1, AG_TRACKER_VIO = 2 };

typedef struct ag_config {
    uint32_t struct_size;        // sizeof(ag_config), for forward compatibility
    int32_t tracker;             // AG_TRACKER_*
    ag_camera camera;            // starting guess (what the platform reports); refined online
    ag_transform imu_from_camera;// starting guess; refined online
    double td_guess_s;           // starting guess for the time offset, normally 0
    int32_t min_features, max_features; // range the budget controller moves in
    // Since ABI 3. The share of one frame interval the tracker may spend at the nominal thermal
    // level (it takes less when the device is hot). 0 means the default.
    double time_budget_share;
} ag_config;

// The front-end interface. A front-end (the simulator, a platform tracker, or the core's own pixel
// front-end behind ag_push_image) hands the tracker one list of features per frame:
//   - id: the same number for as long as the front-end follows the same image point, never
//     reused for another point. A point lost and found again may come back under a new id.
//   - u, v: sub-pixel position in the image as the sensor saw it (distorted; no undistortion).
//   - Any number of features per frame, in any order, spread over the image; the tracker takes
//     what its budget allows (ag_calibration.feature_budget says how many are worth supplying).
//   - Features on moving things and wrong matches are allowed; the tracker rejects them.
//   - The frame's stamp is the platform's, uncorrected: the time offset is estimated.
typedef struct ag_feature {
    int64_t id;                  // stable while the front-end keeps the track
    double u, v;                 // pixels, distorted (as the sensor saw them)
} ag_feature;

enum { AG_HEALTH_INITIALISING = 0, AG_HEALTH_GOOD = 1, AG_HEALTH_DEGRADED = 2, AG_HEALTH_LOST = 3 };

typedef struct ag_pose {
    int64_t t_ns;
    double p[3];                 // IMU origin in the world, metres
    double q[4];                 // world-from-IMU
    double v[3];                 // world, m/s
    double w[3];                 // IMU frame, rad/s
    double cov[36];              // pose covariance, order [rotation(3), position(3)], row-major
    int32_t health;              // AG_HEALTH_*
    int32_t reserved;
} ag_pose;

// Thermal level, a neutral scale the platform maps its own states onto.
enum { AG_THERMAL_NOMINAL = 0, AG_THERMAL_FAIR = 1, AG_THERMAL_SERIOUS = 2, AG_THERMAL_CRITICAL = 3 };

// Everything the core has learned about this device so far. *_valid is 0 until the core has an
// estimate of its own (the dead-reckoning tracker never estimates td, intrinsics or extrinsic;
// the rotation tracker estimates td, the gyro bias and the rotation part of the extrinsic; the
// 6DoF tracker estimates all of it).
typedef struct ag_calibration {
    double imu_rate_hz;          // from IMU timestamps; 0 until known
    double frame_rate_hz;        // from frame timestamps (the camera's nominal rate, robust to drops); 0 until known
    double frame_drop_fraction;  // dropped / (dropped + received), from gaps in the frame stamps
    double frame_jitter_s;       // median absolute deviation of the frame interval
    double td_s;
    int32_t td_valid;
    int32_t camera_valid;
    ag_camera camera;
    int32_t extrinsic_valid;
    int32_t reserved;
    ag_transform imu_from_camera;
    // Current compute budget (adapts to the device, its frame interval and the thermal level).
    int32_t feature_budget;      // features the front-end should supply / the filter will use
    int32_t update_divisor;      // the filter updates on every Nth frame
    int32_t thermal;
    int32_t rejected_samples;    // inputs refused so far (bad time or value)
    // Since ABI 2.
    double td_sigma_s;           // one-sigma uncertainty of td_s; 0 when there is no estimate
    double gyro_bias[3];         // rad/s, IMU frame
    int32_t gyro_bias_valid;
    int32_t keyframes;           // remembered views the rotation tracker can re-find
    int64_t visual_updates;      // frames whose camera measurement was accepted
    int64_t loop_closures;       // times a remembered view was re-found after its tracks had gone
    int32_t relocalisations;     // times the tracker gave up its heading and started over
    int32_t reserved2;
    // Rotation tracker: the rotation the camera sees over the rotation the gyro measures, minus
    // one. It absorbs the error of the reported focal length AND the parallax of a camera on a
    // lever arm from the neck, so it follows scene depth and is not an intrinsic.
    double visual_scale;
    // Since ABI 3 (the 6DoF tracker).
    double accel_bias[3];        // m/s^2, IMU frame
    int32_t accel_bias_valid;
    int32_t landmarks;           // landmarks carried in the filter now
    int32_t remembered_landmarks;// landmarks that left the filter and can be found again
    int32_t reserved3;
    double scale_sigma;          // relative one-sigma uncertainty of metric scale; 1 when unknown
    double pixel_sigma;          // feature noise taken from the residuals, pixels
    int64_t zero_velocity_updates; // frames on which the head was found to be still
} ag_calibration;

uint32_t ag_abi_version(void);
ag_config ag_default_config(void);

ag_vio *ag_create(const ag_config *config);            // NULL on a bad config or no memory
void ag_destroy(ag_vio *h);
void ag_reset(ag_vio *h);                              // forget the state, keep the config

// Inputs. IMU and frames each in non-decreasing time order; the two streams may interleave in
// any order, as long as the IMU is no more than about 0.5 s behind the frames (the 6DoF filter
// holds frames waiting for the IMU that long, at most 32 of them, and drops older ones).
// Returns AG_OK or an AG_ERR_*; a refused sample changes nothing but the counter.
int ag_push_imu(ag_vio *h, int64_t t_ns, const double gyro_rad_s[3], const double accel_m_s2[3]);
int ag_push_features(ag_vio *h, int64_t t_ns, int64_t exposure_ns, int32_t count, const ag_feature *features);
// Since ABI 4: the core's own front-end. 8-bit luma (any size; it need not be the configured
// camera's size: positions are scaled to the configured camera's pixels, an integer box
// reduction exactly), stride in bytes (row padding is skipped, never read as pixels). Pass the
// camera's luma plane as it is: the core reduces it itself, by a power of two, only when the
// budget finds from the reported frame cost that the full image does not fit (since ABI 5; see
// ag_frontend_stats.reduction), never below 320 pixels wide. The image pyramid, corner detection on a grid, pyramidal
// Lucas-Kanade tracking started from the gyro's rotation, the forward-backward, patch and
// geometric checks all run here, and the tracks go to the tracker as ag_push_features would.
// Feature count, pyramid levels and patch size follow the budget (ag_calibration.feature_budget)
// and the image size; thresholds follow the image noise measured on every frame. Do not mix
// ag_push_image and ag_push_features in one session. The luma is read during the call only.
int ag_push_image(ag_vio *h, int64_t t_ns, int64_t exposure_ns, int32_t width, int32_t height,
                  int32_t stride, const uint8_t *luma);
int ag_set_thermal(ag_vio *h, int32_t level);
// The platform measures how long the last frame's processing took (the core has no clock).
// Report it after every ag_push_features; a report for a frame the budget skipped (see
// update_divisor) is ignored, so skipped frames never count as cheap ones.
int ag_report_frame_cost(ag_vio *h, int64_t cost_ns);

// Outputs.
int ag_pose_at(const ag_vio *h, int64_t t_ns, ag_pose *out);
int ag_get_calibration(const ag_vio *h, ag_calibration *out);

// Since ABI 4: what the front-end did with the last image (ag_push_image), and in total.
typedef struct ag_frontend_stats {
    int64_t images;              // images processed since create or reset
    int32_t image_width, image_height;
    int32_t features;            // tracks handed to the tracker for the last image
    int32_t tracked;             // of them, followed from the image before
    int32_t detected;            // of them, new on this image
    int32_t lost_view;           // tracks whose predicted position left the image or the lens's field
    int32_t lost_klt;            // Lucas-Kanade did not converge or ran off the image
    int32_t lost_backward;       // failed the forward-backward check
    int32_t lost_photometric;    // the patch no longer looks like itself (normalised correlation)
    int32_t lost_geometry;       // outliers to the two-view geometry (RANSAC given the rotation)
    int32_t levels;              // pyramid levels used for tracking (1 = the image alone)
    int32_t patch_radius;        // Lucas-Kanade window half-size, pixels of the image
    int32_t grid_cols, grid_rows;// detection grid
    int32_t target;              // tracks the front-end aims for (from the budget)
    // Since ABI 5 (was reserved): the power-of-two reduction the front-end applied to the image it
    // was given (1: none). It is the budget's choice, from the measured frame cost; image_width
    // and image_height are the reduced size the front-end worked on.
    int32_t reduction;
    double noise_sigma;          // image noise, grey levels, measured on this image
    double geometry_threshold_px;// the RANSAC inlier threshold this image used
    double gyro_rotation_rad;    // rotation between the two images predicted from the gyro
    double rotation_correction_rad; // the correction the tracks made to it
} ag_frontend_stats;
int ag_get_frontend_stats(const ag_vio *h, ag_frontend_stats *out);
// The tracks of the last image, in the configured camera's pixels, as handed to the tracker.
// Writes at most capacity features and sets *count to the number written.
int ag_get_tracks(const ag_vio *h, int32_t capacity, ag_feature *out, int32_t *count);

// Stateless camera maths, shared by the tracker, the simulator and the app.
// Project a point in the camera frame to pixels. Returns 1 if it projects (in front of the
// camera and inside the model's valid field), else 0. It does not test the image bounds.
int ag_camera_project(const ag_camera *cam, const double point[3], double uv[2]);
// Pixel to a unit bearing in the camera frame. Returns 1 on convergence, else 0.
int ag_camera_unproject(const ag_camera *cam, const double uv[2], double bearing[3]);

#ifdef __cplusplus
}
#endif
#endif
