// Small fixed-size maths for the core. Eigen arrives with the filter (stage 3); stage 1 needs
// only vectors and quaternions, so the core has no dependency yet.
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

}  // namespace ag
