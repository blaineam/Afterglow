// SPDX-License-Identifier: AGPL-3.0-or-later
#include "frontend_probe.h"

#include <new>

#include "../../src/frontend.hpp"

using namespace ag;

int fp_pyramid(const uint8_t *luma, int width, int height, int stride, int max_levels, int level, float *out, int capacity, int *w,
               int *h) {
    Pyramid p;
    if (!buildPyramid(luma, width, height, stride, max_levels, &p)) return -1;
    if (level < 0 || level >= p.levels) return -1;
    const Plane &l = p.level[level];
    *w = l.w;
    *h = l.h;
    for (int i = 0; i < l.w * l.h && i < capacity; ++i) out[i] = l.px[i];
    return p.levels;
}

int fp_pyramid_reduced(const uint8_t *luma, int width, int height, int stride, int max_levels, int reduction, int level, float *out,
                       int capacity, int *w, int *h) {
    Pyramid p;
    if (!buildPyramid(luma, width, height, stride, max_levels, &p, reduction)) return -1;
    if (level < 0 || level >= p.levels) return -1;
    const Plane &l = p.level[level];
    *w = l.w;
    *h = l.h;
    for (int i = 0; i < l.w * l.h && i < capacity; ++i) out[i] = l.px[i];
    return p.levels;
}

double fp_track(const uint8_t *prev, const uint8_t *cur, int width, int height, int levels, int radius, double x0, double y0, double *x,
                double *y) {
    Pyramid a, b;
    if (!buildPyramid(prev, width, height, width, levels, &a) || !buildPyramid(cur, width, height, width, levels, &b)) return -2;
    int l = a.levels < b.levels ? a.levels : b.levels;
    return trackPoint(a, b, l, radius, x0, y0, x, y);
}

int fp_ransac(const double *b, const double *g, int n, double thr0, double thr_min, double thr_max, uint64_t seed, uint8_t *inlier,
              double *threshold) {
    if (n < 0 || n > FrontEnd::kMaxTracks) return -1;
    Vec3 bv[FrontEnd::kMaxTracks], gv[FrontEnd::kMaxTracks];
    bool ok[FrontEnd::kMaxTracks];
    for (int k = 0; k < n; ++k) {
        bv[k] = Vec3{b[3 * k], b[3 * k + 1], b[3 * k + 2]};
        gv[k] = Vec3{g[3 * k], g[3 * k + 1], g[3 * k + 2]};
        ok[k] = true;
    }
    uint64_t rng = seed;
    return translationRansac(bv, gv, ok, n, thr0, thr_min, thr_max, &rng, inlier, threshold);
}

struct fp_frontend {
    FrontEnd fe;
};

fp_frontend *fp_frontend_create(void) { return new (std::nothrow) fp_frontend(); }

void fp_frontend_destroy(fp_frontend *f) { delete f; }

int fp_frontend_process(fp_frontend *f, const uint8_t *luma, int width, int height, int stride, const ag_camera *camera, const double *q,
                        int target_features, int pressure) {
    return fp_frontend_process_reduced(f, luma, width, height, stride, camera, q, target_features, pressure, 1);
}

int fp_frontend_process_reduced(fp_frontend *f, const uint8_t *luma, int width, int height, int stride, const ag_camera *camera,
                                const double *q, int target_features, int pressure, int reduction) {
    FrontEndInput in;
    in.luma = luma;
    in.width = width;
    in.height = height;
    in.stride = stride;
    in.camera = *camera;
    if (q) {
        in.rotation = Quat{q[1], q[2], q[3], q[0]};
        in.haveRotation = true;
    }
    in.targetFeatures = target_features;
    in.pressure = pressure;
    in.reduction = reduction;
    return f->fe.process(in) ? 1 : 0;
}

int fp_frontend_tracks(const fp_frontend *f, ag_feature *out, int capacity) {
    int n = f->fe.count() < capacity ? f->fe.count() : capacity;
    for (int i = 0; i < n; ++i) out[i] = f->fe.out()[i];
    return n;
}

void fp_frontend_stats(const fp_frontend *f, ag_frontend_stats *out) { *out = f->fe.stats(); }
