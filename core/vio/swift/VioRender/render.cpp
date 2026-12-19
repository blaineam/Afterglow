// The simulator's image renderer; see vio_render.h. Host tooling only.
// SPDX-License-Identifier: AGPL-3.0-or-later
#include "vio_render.h"

#include <algorithm>
#include <cmath>
#include <new>

namespace {

struct V { double x, y, z; };
inline V operator+(V a, V b) { return {a.x + b.x, a.y + b.y, a.z + b.z}; }
inline V operator-(V a, V b) { return {a.x - b.x, a.y - b.y, a.z - b.z}; }
inline V operator*(V a, double s) { return {a.x * s, a.y * s, a.z * s}; }
inline double dot(V a, V b) { return a.x * b.x + a.y * b.y + a.z * b.z; }
inline V cross(V a, V b) { return {a.y * b.z - a.z * b.y, a.z * b.x - a.x * b.z, a.x * b.y - a.y * b.x}; }
inline V mul(const double *R, V a) { return {R[0] * a.x + R[1] * a.y + R[2] * a.z, R[3] * a.x + R[4] * a.y + R[5] * a.z, R[6] * a.x + R[7] * a.y + R[8] * a.z}; }
inline V mulT(const double *R, V a) { return {R[0] * a.x + R[3] * a.y + R[6] * a.z, R[1] * a.x + R[4] * a.y + R[7] * a.z, R[2] * a.x + R[5] * a.y + R[8] * a.z}; }
inline V vec(const double *a) { return {a[0], a[1], a[2]}; }

inline uint32_t hash(uint32_t seed, int32_t x, int32_t y) {
    uint32_t h = seed * 0x9E3779B1u ^ static_cast<uint32_t>(x) * 0x85EBCA77u ^ static_cast<uint32_t>(y) * 0xC2B2AE3Du;
    h ^= h >> 15; h *= 0x2C1B3C6Du; h ^= h >> 12; h *= 0x297A2D39u; h ^= h >> 15;
    return h;
}
inline double unit(uint32_t h) { return double(h >> 8) * (1.0 / 16777216.0); }

double valueNoise(uint32_t seed, double x, double y) {
    double fx = std::floor(x), fy = std::floor(y);
    double ax = x - fx, ay = y - fy;
    int32_t ix = static_cast<int32_t>(fx), iy = static_cast<int32_t>(fy);
    ax = ax * ax * (3 - 2 * ax);
    ay = ay * ay * (3 - 2 * ay);
    double a = unit(hash(seed, ix, iy)), b = unit(hash(seed, ix + 1, iy));
    double c = unit(hash(seed, ix, iy + 1)), d = unit(hash(seed, ix + 1, iy + 1));
    return (a + (b - a) * ax) + ((c + (d - c) * ax) - (a + (b - a) * ax)) * ay;
}

inline double fade(double wavelength, double footprint) {
    double r = wavelength / std::max(footprint, 1e-9);
    return std::min(1.0, std::max(0.0, (r - 1.5) / 1.5));
}

// Radiance of a surface point with 2D surface coordinates (s, t), seen with a pixel footprint
// of `fp` metres.
double shadeTexture(const vr_material &m, double s, double t, double fp) {
    double scale = std::max(1e-4, double(m.scale));
    double sum = 0, amp = 1, norm = 0, freq = 1.0 / scale;
    for (uint32_t o = 0; o < 4; ++o) {
        double w = fade(1.0 / freq, fp);
        norm += amp;
        // Finer octaves only fade further: stop at the first that is gone (their mean is 0).
        if (w <= 0) { for (uint32_t k = o + 1; k < 4; ++k) { amp *= 0.55; norm += amp; } break; }
        sum += amp * w * (valueNoise(m.seed + o * 7919u, s * freq + 0.37 * o, t * freq - 0.61 * o) - 0.5);
        amp *= 0.55;
        freq *= 2.1;
    }
    double smooth = 2.0 * sum / norm;
    double cells = 0;
    if (m.cells > 0) {
        double cs = 0.5 * scale;
        double w = fade(cs, fp);
        if (w > 0) {
            int32_t cx = static_cast<int32_t>(std::floor(s / cs)), cy = static_cast<int32_t>(std::floor(t / cs * 1.7));
            cells = w * 2.0 * (unit(hash(m.seed ^ 0xA5A5u, cx, cy)) - 0.5);
        }
    }
    double v = double(m.albedo) * (1.0 + double(m.contrast) * ((1.0 - double(m.cells)) * smooth + double(m.cells) * cells));
    return std::min(1.0, std::max(0.0, v)) * double(m.shade);
}

struct Hit {
    double t = 1e30;
    const vr_material *mat = nullptr;
    double s = 0, u = 0;       // surface coordinates
    double cosine = 1;
    int hand = -1;
    V local{0, 0, 0};          // hand-local point
};

// Face of an axis-aligned box: material index and surface coordinates.
inline void boxFace(int axis, bool positive, V p, int *face, double *s, double *t) {
    *face = axis * 2 + (positive ? 1 : 0);
    if (axis == 0) { *s = p.y; *t = p.z; }
    else if (axis == 1) { *s = p.x; *t = p.z; }
    else { *s = p.x; *t = p.y; }
}

void castWorld(const vr_prim *prims, int n, V o, V d, Hit *hit) {
    double dv[3] = {d.x, d.y, d.z}, ov[3] = {o.x, o.y, o.z};
    for (int i = 0; i < n; ++i) {
        const vr_prim &p = prims[i];
        switch (p.type) {
        case VR_BOX_INSIDE: {
            double best = 1e30;
            int axis = -1;
            bool pos = false;
            for (int k = 0; k < 3; ++k) {
                if (dv[k] > 1e-12) { double t = (p.b[k] - ov[k]) / dv[k]; if (t < best) { best = t; axis = k; pos = true; } }
                else if (dv[k] < -1e-12) { double t = (p.a[k] - ov[k]) / dv[k]; if (t < best) { best = t; axis = k; pos = false; } }
            }
            if (axis >= 0 && best > 0 && best < hit->t) {
                V q = o + d * best;
                int face;
                boxFace(axis, pos, q, &face, &hit->s, &hit->u);
                hit->t = best;
                hit->mat = &p.mats[face];
                hit->cosine = std::fabs(dv[axis]);
                hit->hand = -1;
            }
            break;
        }
        case VR_BOX: {
            double tn = -1e30, tf = 1e30;
            int axis = -1;
            bool pos = false;
            bool miss = false;
            for (int k = 0; k < 3 && !miss; ++k) {
                if (std::fabs(dv[k]) < 1e-12) { if (ov[k] < p.a[k] || ov[k] > p.b[k]) miss = true; continue; }
                double t1 = (p.a[k] - ov[k]) / dv[k], t2 = (p.b[k] - ov[k]) / dv[k];
                bool enterPos = false;
                if (t1 > t2) { std::swap(t1, t2); enterPos = true; }
                if (t1 > tn) { tn = t1; axis = k; pos = enterPos; }
                tf = std::min(tf, t2);
                if (tn > tf) miss = true;
            }
            if (!miss && axis >= 0 && tn > 0 && tn < hit->t) {
                V q = o + d * tn;
                int face;
                boxFace(axis, pos, q, &face, &hit->s, &hit->u);
                hit->t = tn;
                hit->mat = &p.mats[face];
                hit->cosine = std::fabs(dv[axis]);
                hit->hand = -1;
            }
            break;
        }
        case VR_RECT: {
            V c = vec(p.a), u = vec(p.u), w = vec(p.v);
            V nrm = cross(u, w);
            double den = dot(d, nrm);
            if (std::fabs(den) < 1e-12) break;
            double t = dot(c - o, nrm) / den;
            if (!(t > 0) || t >= hit->t) break;
            V q = o + d * t - c;
            double s = dot(q, u), tt = dot(q, w);
            if (std::fabs(s) > p.b[0] || std::fabs(tt) > p.b[1]) break;
            hit->t = t; hit->mat = &p.mats[0]; hit->s = s; hit->u = tt; hit->cosine = std::fabs(den); hit->hand = -1;
            break;
        }
        case VR_PLANE_Z: {
            if (std::fabs(d.z) < 1e-12) break;
            double t = (p.a[2] - o.z) / d.z;
            if (!(t > 0) || t >= hit->t) break;
            V q = o + d * t;
            double dx = q.x - p.a[0], dy = q.y - p.a[1];
            if (dx * dx + dy * dy > p.b[0] * p.b[0]) break;
            hit->t = t; hit->mat = &p.mats[0]; hit->s = q.x; hit->u = q.y; hit->cosine = std::fabs(d.z); hit->hand = -1;
            break;
        }
        default: break;
        }
    }
}

// Hands, in the camera frame (the ray starts at the camera centre).
void castHands(const vr_prim *prims, int n, const vr_hand_pose *hands, int handCount, V dc, Hit *hit) {
    for (int i = 0; i < n; ++i) {
        const vr_prim &p = prims[i];
        if (p.type != VR_ELLIPSOID_CAM || p.hand < 0 || p.hand >= handCount) continue;
        const vr_hand_pose &hp = hands[p.hand];
        V ol = mulT(hp.R, V{-hp.t[0], -hp.t[1], -hp.t[2]}), dl = mulT(hp.R, dc);
        V os{ol.x / p.b[0], ol.y / p.b[1], ol.z / p.b[2]}, ds{dl.x / p.b[0], dl.y / p.b[1], dl.z / p.b[2]};
        double A = dot(ds, ds), B = dot(os, ds), C = dot(os, os) - 1;
        double disc = B * B - A * C;
        if (disc < 0) continue;
        double t = (-B - std::sqrt(disc)) / A;
        if (!(t > 0) || t >= hit->t) continue;
        V q = ol + dl * t;
        hit->t = t;
        hit->mat = &p.mats[0];
        hit->s = q.x + 0.7 * q.y;
        hit->u = q.z;
        hit->cosine = 1;
        hit->hand = p.hand;
        hit->local = q;
    }
}

}  // namespace

struct vr_renderer {
    ag_camera cam;
    int w = 0, h = 0;
    float *bearing = nullptr;   // 3 per pixel; NaN outside the lens's field
    float *vig = nullptr;       // vignetting shape per pixel (r^2 / r_corner^2)
    float *acc = nullptr;
    float *tmp = nullptr;
    double pixelAngle = 0;
    ~vr_renderer() { delete[] bearing; delete[] vig; delete[] acc; delete[] tmp; }
};

extern "C" {

vr_renderer *vr_create(const ag_camera *camera) {
    if (!camera || camera->width < 8 || camera->height < 8 || !(camera->fx > 0)) return nullptr;
    vr_renderer *r = new (std::nothrow) vr_renderer();
    if (!r) return nullptr;
    r->cam = *camera;
    r->w = camera->width;
    r->h = camera->height;
    unsigned long n = static_cast<unsigned long>(r->w) * static_cast<unsigned long>(r->h);
    r->bearing = new (std::nothrow) float[3 * n];
    r->vig = new (std::nothrow) float[n];
    r->acc = new (std::nothrow) float[n];
    r->tmp = new (std::nothrow) float[n];
    if (!r->bearing || !r->vig || !r->acc || !r->tmp) { delete r; return nullptr; }
    r->pixelAngle = 1.0 / camera->fx;
    double ccx = std::max(camera->cx, double(r->w) - camera->cx), ccy = std::max(camera->cy, double(r->h) - camera->cy);
    double corner = ccx * ccx + ccy * ccy;
    for (int y = 0; y < r->h; ++y) {
        for (int x = 0; x < r->w; ++x) {
            unsigned long i = static_cast<unsigned long>(y) * static_cast<unsigned long>(r->w) + static_cast<unsigned long>(x);
            double uv[2] = {x + 0.5, y + 0.5}, b[3];
            if (ag_camera_unproject(camera, uv, b) == 1 && b[2] > -0.2) {
                double nb = std::sqrt(b[0] * b[0] + b[1] * b[1] + b[2] * b[2]);
                r->bearing[3 * i] = static_cast<float>(b[0] / nb);
                r->bearing[3 * i + 1] = static_cast<float>(b[1] / nb);
                r->bearing[3 * i + 2] = static_cast<float>(b[2] / nb);
            } else {
                r->bearing[3 * i] = r->bearing[3 * i + 1] = r->bearing[3 * i + 2] = NAN;
            }
            double dx = uv[0] - camera->cx, dy = uv[1] - camera->cy;
            r->vig[i] = static_cast<float>((dx * dx + dy * dy) / corner);
        }
    }
    return r;
}

void vr_destroy(vr_renderer *r) { delete r; }

int vr_render(vr_renderer *r, const vr_prim *prims, int32_t primCount, int32_t samples, int32_t knots, const vr_pose *poses,
              int32_t handCount, const vr_hand_pose *hands, const vr_sensor *sensor, uint8_t *out) {
    if (!r || !prims || primCount < 0 || samples < 1 || knots < 1 || !poses || !sensor || !out || (handCount > 0 && !hands)) return -1;
    const int W = r->w, H = r->h;
    double inv = 1.0 / double(samples);
    for (int y = 0; y < H; ++y) {
        // The row's capture time as a position among the knots.
        double f = knots > 1 ? (y + 0.5) / double(H) * double(knots - 1) : 0;
        int k0 = std::min(knots - 1, static_cast<int>(f));
        int k1 = std::min(knots - 1, k0 + 1);
        double a = f - double(k0);
        float *row = r->acc + static_cast<long>(y) * W;
        for (int x = 0; x < W; ++x) row[x] = 0;
        for (int s = 0; s < samples; ++s) {
            const vr_pose &p0 = poses[s * knots + k0], &p1 = poses[s * knots + k1];
            double R[9], t[3];
            for (int i = 0; i < 9; ++i) R[i] = p0.R[i] + (p1.R[i] - p0.R[i]) * a;
            for (int i = 0; i < 3; ++i) t[i] = p0.t[i] + (p1.t[i] - p0.t[i]) * a;
            const vr_hand_pose *hp = handCount > 0 ? hands + s * handCount : nullptr;
            V o = vec(t);
            for (int x = 0; x < W; ++x) {
                const float *b = r->bearing + 3 * (static_cast<long>(y) * W + x);
                if (std::isnan(b[0])) continue;
                V dc{double(b[0]), double(b[1]), double(b[2])};
                V dw = mul(R, dc);
                Hit hit;
                castWorld(prims, primCount, o, dw, &hit);
                if (hp) castHands(prims, primCount, hp, handCount, dc, &hit);
                double rad;
                if (!hit.mat) rad = sensor->sky;
                else {
                    double fp = hit.t * r->pixelAngle / std::max(hit.cosine, 0.2);
                    rad = shadeTexture(*hit.mat, hit.s, hit.u, fp);
                }
                row[x] += static_cast<float>(rad * inv);
            }
        }
    }
    // Optics: a small binomial blur (the lens's spread), then the sensor.
    for (int y = 0; y < H; ++y) {
        const float *s = r->acc + static_cast<long>(y) * W;
        float *d = r->tmp + static_cast<long>(y) * W;
        for (int x = 0; x < W; ++x) {
            float l = s[std::max(0, x - 1)], c = s[x], rr = s[std::min(W - 1, x + 1)];
            d[x] = 0.25f * l + 0.5f * c + 0.25f * rr;
        }
    }
    for (int y = 0; y < H; ++y) {
        const float *u = r->tmp + static_cast<long>(std::max(0, y - 1)) * W, *c = r->tmp + static_cast<long>(y) * W, *d = r->tmp + static_cast<long>(std::min(H - 1, y + 1)) * W;
        uint8_t *o = out + static_cast<long>(y) * W;
        for (int x = 0; x < W; ++x) {
            long i = static_cast<long>(y) * W + x;
            if (std::isnan(r->bearing[3 * i])) { o[x] = 0; continue; }
            double rad = 0.25 * double(u[x]) + 0.5 * double(c[x]) + 0.25 * double(d[x]);
            double grey = rad * sensor->brightness * (1.0 - sensor->vignette * double(r->vig[i]));
            double var = sensor->shot * std::max(0.0, grey) + sensor->read * sensor->read;
            uint64_t z = sensor->seed + static_cast<uint64_t>(i) * 0x9E3779B97F4A7C15ull;
            z = (z ^ (z >> 30)) * 0xBF58476D1CE4E5B9ull;
            z = (z ^ (z >> 27)) * 0x94D049BB133111EBull;
            z ^= z >> 31;
            double g = (double(z & 0xFFFF) + double((z >> 16) & 0xFFFF) + double((z >> 32) & 0xFFFF) + double(z >> 48)) / 65536.0;
            double nz = (g - 2.0) * std::sqrt(3.0) * std::sqrt(var);
            double v = std::round(grey + nz);
            o[x] = static_cast<uint8_t>(std::min(255.0, std::max(0.0, v)));
        }
    }
    return 0;
}

int vr_cast(const vr_renderer *r, const vr_prim *prims, int32_t primCount, const vr_pose *pose, int32_t handCount,
            const vr_hand_pose *hands, double u, double v, double hitOut[3], int32_t *hand) {
    if (!r || !prims || !pose || !hitOut || !hand) return 0;
    double uv[2] = {u, v}, b[3];
    if (ag_camera_unproject(&r->cam, uv, b) != 1) return 0;
    V dc{b[0], b[1], b[2]};
    dc = dc * (1.0 / std::sqrt(dot(dc, dc)));
    V dw = mul(pose->R, dc), o = vec(pose->t);
    Hit hit;
    castWorld(prims, primCount, o, dw, &hit);
    if (handCount > 0 && hands) castHands(prims, primCount, hands, handCount, dc, &hit);
    if (!hit.mat) return 0;
    *hand = hit.hand;
    V p = hit.hand >= 0 ? hit.local : o + dw * hit.t;
    hitOut[0] = p.x; hitOut[1] = p.y; hitOut[2] = p.z;
    return 1;
}

}  // extern "C"
