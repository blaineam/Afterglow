// Host-only test shim: the front-end's internal pieces (src/frontend.hpp) as plain C functions,
// so the unit tests can check each against a known answer. Never linked into the app.
// SPDX-License-Identifier: AGPL-3.0-or-later
#pragma once
#include <stdint.h>

#include "ag_vio.h"

#ifdef __cplusplus
extern "C" {
#endif

// Builds the pyramid of an 8-bit image (at most max_levels levels) and copies level `level` into
// out (capacity floats). Returns the number of levels built, or -1; *w, *h: that level's size.
int fp_pyramid(const uint8_t *luma, int width, int height, int stride, int max_levels, int level, float *out, int capacity, int *w,
               int *h);

// Pyramidal Lucas-Kanade of one point from prev to cur (same size, tightly packed). (x, y) in:
// the prediction, out: the result. Returns the correlation, below -1 on failure.
double fp_track(const uint8_t *prev, const uint8_t *cur, int width, int height, int levels, int radius, double x0, double y0, double *x,
                double *y);

// Two-point RANSAC for the translation direction (src/frontend.hpp translationRansac). b, g:
// n bearings as x, y, z triples. Returns the inlier count; inlier[k], *threshold set.
int fp_ransac(const double *b, const double *g, int n, double thr0, double thr_min, double thr_max, uint64_t seed, uint8_t *inlier,
              double *threshold);

// The whole front-end on its own (no filter): images in, tracks out.
typedef struct fp_frontend fp_frontend;
fp_frontend *fp_frontend_create(void);
void fp_frontend_destroy(fp_frontend *f);
// q: camera(this image) from camera(previous image) as w, x, y, z; null: no rotation known.
// Returns 1 when the image was taken.
int fp_frontend_process(fp_frontend *f, const uint8_t *luma, int width, int height, int stride, const ag_camera *camera, const double *q,
                        int target_features, int pressure);
// The same with the image box-reduced by `reduction` (a power of two, as the budget asks).
int fp_frontend_process_reduced(fp_frontend *f, const uint8_t *luma, int width, int height, int stride, const ag_camera *camera,
                                const double *q, int target_features, int pressure, int reduction);
// Builds a pyramid with level 0 box-reduced by `reduction` and copies level `level` as fp_pyramid.
int fp_pyramid_reduced(const uint8_t *luma, int width, int height, int stride, int max_levels, int reduction, int level, float *out,
                       int capacity, int *w, int *h);
// The current tracks (camera pixels). Returns the count copied.
int fp_frontend_tracks(const fp_frontend *f, ag_feature *out, int capacity);
void fp_frontend_stats(const fp_frontend *f, ag_frontend_stats *out);

#ifdef __cplusplus
}
#endif
