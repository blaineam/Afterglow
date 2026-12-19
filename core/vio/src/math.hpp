// Small fixed-size maths for the core: 3-vectors, quaternions and 3x3 matrices. The rotation
// filter (stage 2) needs nothing larger than a 10-state covariance, which it carries as a plain
// array, so the core still has no dependency.
// SPDX-License-Identifier: AGPL-3.0-or-later
#pragma once
#include <cmath>

namespace ag {

struct Vec3 {
    double x = 0, y = 0, z = 0;
};
inline Vec3 operator+(Vec3 a, Vec3 b) { return {a.x + b.x, a.y + b.y, a.z + b.z}; }
inline Vec3 operator-(Vec3 a, Vec3 b) { return {a.x - b.x, a.y - b.y, a.z - b.z}; }
inline Vec3 operator*(Vec3 a, double s) { return {a.x * s, a.y * s, a.z * s}; }
inline double dot(Vec3 a, Vec3 b) { return a.x * b.x + a.y * b.y + a.z * b.z; }
inline Vec3 cross(Vec3 a, Vec3 b) { return {a.y * b.z - a.z * b.y, a.z * b.x - a.x * b.z, a.x * b.y - a.y * b.x}; }
inline double norm(Vec3 a) { return std::sqrt(dot(a, a)); }
inline bool finite(Vec3 a) { return std::isfinite(a.x) && std::isfinite(a.y) && std::isfinite(a.z); }

// Hamilton quaternion, a-from-b.
struct Quat {
    double x = 0, y = 0, z = 0, w = 1;
};
inline Quat operator*(Quat a, Quat b) {
    return {a.w * b.x + a.x * b.w + a.y * b.z - a.z * b.y,
            a.w * b.y - a.x * b.z + a.y * b.w + a.z * b.x,
            a.w * b.z + a.x * b.y - a.y * b.x + a.z * b.w,
            a.w * b.w - a.x * b.x - a.y * b.y - a.z * b.z};
}
inline Quat normalized(Quat q) {
    double n = std::sqrt(q.x * q.x + q.y * q.y + q.z * q.z + q.w * q.w);
    if (!(n > 0)) return {};
    return {q.x / n, q.y / n, q.z / n, q.w / n};
}
inline Vec3 rotate(Quat q, Vec3 v) {
    Vec3 u{q.x, q.y, q.z};
    Vec3 t = cross(u, v) * 2.0;
    return v + t * q.w + cross(u, t);
}
// Rotation vector to quaternion.
inline Quat expq(Vec3 r) {
    double a = norm(r);
    if (a < 1e-9) return normalized({r.x * 0.5, r.y * 0.5, r.z * 0.5, 1.0});
    double s = std::sin(a * 0.5) / a;
    return {r.x * s, r.y * s, r.z * s, std::cos(a * 0.5)};
}
inline Quat slerp(Quat a, Quat b, double t) {
    double d = a.x * b.x + a.y * b.y + a.z * b.z + a.w * b.w;
    if (d < 0) { b = {-b.x, -b.y, -b.z, -b.w}; d = -d; }
    if (d > 0.9995) {
        return normalized({a.x + (b.x - a.x) * t, a.y + (b.y - a.y) * t, a.z + (b.z - a.z) * t, a.w + (b.w - a.w) * t});
    }
    double th = std::acos(d), s = std::sin(th);
    double wa = std::sin((1 - t) * th) / s, wb = std::sin(t * th) / s;
    return {a.x * wa + b.x * wb, a.y * wa + b.y * wb, a.z * wa + b.z * wb, a.w * wa + b.w * wb};
}
// The shortest rotation taking unit vector a onto unit vector b.
inline Quat between(Vec3 a, Vec3 b) {
    double d = dot(a, b);
    if (d < -1.0 + 1e-12) {
        Vec3 axis = std::fabs(a.x) < 0.9 ? cross(a, Vec3{1, 0, 0}) : cross(a, Vec3{0, 1, 0});
        axis = axis * (1.0 / norm(axis));
        return {axis.x, axis.y, axis.z, 0};
    }
    Vec3 c = cross(a, b);
    return normalized({c.x, c.y, c.z, 1.0 + d});
}

inline Quat conj(Quat q) { return {-q.x, -q.y, -q.z, q.w}; }
// Quaternion to rotation vector (angle in [0, pi]).
inline Vec3 logq(Quat q) {
    if (q.w < 0) q = {-q.x, -q.y, -q.z, -q.w};
    double s = std::sqrt(q.x * q.x + q.y * q.y + q.z * q.z);
    if (s < 1e-12) return {2 * q.x, 2 * q.y, 2 * q.z};
    double a = 2 * std::atan2(s, q.w) / s;
    return {q.x * a, q.y * a, q.z * a};
}

// Row-major 3x3.
struct Mat3 {
    double m[9] = {1, 0, 0, 0, 1, 0, 0, 0, 1};
};
inline Mat3 toMat(Quat q) {
    double xx = q.x * q.x, yy = q.y * q.y, zz = q.z * q.z, xy = q.x * q.y, xz = q.x * q.z, yz = q.y * q.z;
    double wx = q.w * q.x, wy = q.w * q.y, wz = q.w * q.z;
    Mat3 r;
    r.m[0] = 1 - 2 * (yy + zz); r.m[1] = 2 * (xy - wz); r.m[2] = 2 * (xz + wy);
    r.m[3] = 2 * (xy + wz); r.m[4] = 1 - 2 * (xx + zz); r.m[5] = 2 * (yz - wx);
    r.m[6] = 2 * (xz - wy); r.m[7] = 2 * (yz + wx); r.m[8] = 1 - 2 * (xx + yy);
    return r;
}
inline Vec3 operator*(const Mat3 &a, Vec3 v) {
    return {a.m[0] * v.x + a.m[1] * v.y + a.m[2] * v.z, a.m[3] * v.x + a.m[4] * v.y + a.m[5] * v.z,
            a.m[6] * v.x + a.m[7] * v.y + a.m[8] * v.z};
}
inline Mat3 operator*(const Mat3 &a, const Mat3 &b) {
    Mat3 r;
    for (int i = 0; i < 3; ++i)
        for (int j = 0; j < 3; ++j)
            r.m[i * 3 + j] = a.m[i * 3] * b.m[j] + a.m[i * 3 + 1] * b.m[3 + j] + a.m[i * 3 + 2] * b.m[6 + j];
    return r;
}
inline Mat3 transpose(const Mat3 &a) {
    Mat3 r;
    for (int i = 0; i < 3; ++i)
        for (int j = 0; j < 3; ++j) r.m[i * 3 + j] = a.m[j * 3 + i];
    return r;
}
// Inverse of a symmetric positive definite 3x3; false if it is not.
inline bool invertSpd3(const double a[9], double out[9]) {
    double c00 = a[4] * a[8] - a[5] * a[7], c01 = a[5] * a[6] - a[3] * a[8], c02 = a[3] * a[7] - a[4] * a[6];
    double det = a[0] * c00 + a[1] * c01 + a[2] * c02;
    if (!(det > 0) || !std::isfinite(det)) return false;
    double d = 1.0 / det;
    out[0] = c00 * d; out[1] = (a[2] * a[7] - a[1] * a[8]) * d; out[2] = (a[1] * a[5] - a[2] * a[4]) * d;
    out[3] = c01 * d; out[4] = (a[0] * a[8] - a[2] * a[6]) * d; out[5] = (a[2] * a[3] - a[0] * a[5]) * d;
    out[6] = c02 * d; out[7] = (a[1] * a[6] - a[0] * a[7]) * d; out[8] = (a[0] * a[4] - a[1] * a[3]) * d;
    return true;
}

}  // namespace ag
