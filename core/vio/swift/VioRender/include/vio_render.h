// The simulator's image renderer: host tooling (VioSim), never linked into the app or the core.
// Ray casts a small scene of textured primitives through a lens model, per image row and per
// sub-sample of the exposure, so rolling shutter and motion blur come from the true motion.
// Deterministic: no threads, no clock, no global state; the noise is a hash of the seed and the
// pixel index, so one seed gives the same bytes on every run on one machine.
// SPDX-License-Identifier: AGPL-3.0-or-later
#ifndef VIO_RENDER_H
#define VIO_RENDER_H

#include <stdint.h>

#include "ag_vio.h"

#ifdef __cplusplus
extern "C" {
#endif

// Texture of a surface: value noise over a few octaves (smooth blobs) mixed with piecewise
// constant cells (hard edges and corners, like print, books or tiles). Octaves finer than the
// pixel footprint fade to their mean, so a far or grazing surface does not alias.
typedef struct vr_material {
    uint32_t seed;
    float scale;       // metres: the coarsest feature size
    float contrast;    // 0..1: amplitude around the albedo
    float albedo;      // 0..1: mean reflectance
    float cells;       // 0..1: share of the piecewise-constant pattern
    float shade;       // 0..1: lighting of this surface (direction to the light, ambient)
} vr_material;

enum {
    VR_BOX_INSIDE = 0,   // an axis-aligned room seen from inside: a = lo, b = hi; mats[0..5] = -x, +x, -y, +y, -z, +z
    VR_BOX = 1,          // an axis-aligned solid box: a = lo, b = hi; mats as above
    VR_RECT = 2,         // a two-sided rectangle: a = centre, u, v = unit axes, b[0], b[1] = half sizes; mats[0]
    VR_PLANE_Z = 3,      // the plane z = a[2] within radius b[0] of (a[0], a[1]); mats[0]
    VR_ELLIPSOID_CAM = 4 // an ellipsoid fixed in the CAMERA frame (a hand): pose per sub-sample; b = radii; mats[0]
};

typedef struct vr_prim {
    int32_t type;
    int32_t hand;        // VR_ELLIPSOID_CAM: index into the per-sample hand poses
    double a[3], b[3], u[3], v[3];
    vr_material mats[6];
} vr_prim;

// A camera pose, world-from-camera: x_w = R x_c + t, R row-major.
typedef struct vr_pose {
    double R[9];
    double t[3];
} vr_pose;

// A hand pose in the camera frame: x_c = R x_local + t.
typedef struct vr_hand_pose {
    double R[9];
    double t[3];
} vr_hand_pose;

typedef struct vr_sensor {
    double brightness;   // grey levels for a white, fully lit surface at the centre (exposure and gain included)
    double shot;         // shot noise: variance = shot * grey level
    double read;         // read noise, grey levels (one sigma)
    double vignette;     // relative fall-off at the image corner
    double sky;          // radiance where no surface is hit (0..1)
    uint64_t seed;       // the noise of this image
} vr_sensor;

typedef struct vr_renderer vr_renderer;

// camera: the true lens at the image's size. Returns NULL on a bad camera or no memory.
vr_renderer *vr_create(const ag_camera *camera);
void vr_destroy(vr_renderer *r);

// Renders one image into out (width x height bytes, no padding).
//   samples: sub-samples over the exposure (motion blur), each with `knots` poses spread from
//   the first row's capture time to the last row's (knots == 1: a global shutter);
//   poses[s * knots + k]. hands[s * hand_count + i]: the hand poses of sub-sample s.
// Returns 0 on success.
int vr_render(vr_renderer *r, const vr_prim *prims, int32_t prim_count,
              int32_t samples, int32_t knots, const vr_pose *poses,
              int32_t hand_count, const vr_hand_pose *hands,
              const vr_sensor *sensor, uint8_t *out);

// Where a pixel's ray first meets the scene at one pose (no hands moving: the hand poses of
// one sample). Returns 1 and the hit in the world (or, for a hand, in that hand's local frame
// with *hand set to its index) when something is hit, else 0. For ground truth in the scorer.
int vr_cast(const vr_renderer *r, const vr_prim *prims, int32_t prim_count, const vr_pose *pose,
            int32_t hand_count, const vr_hand_pose *hands, double u, double v, double hit[3], int32_t *hand);

#ifdef __cplusplus
}
#endif
#endif
