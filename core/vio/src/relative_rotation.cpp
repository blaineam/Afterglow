// SPDX-License-Identifier: AGPL-3.0-or-later
#include "relative_rotation.hpp"

#include <algorithm>
#include <cmath>

#include "small_linalg.hpp"

namespace ag {
namespace {

const double kScaleFloor = 2e-5;       // rad: below any front-end's bearing noise
const double kDepthSpread = 0.7;       // how far along the epipolar line a point may sit, as a multiple of the mean parallax
const double kCauchy = 2.0;            // robust kernel width, in residual sigmas
const double kTauPriorPrecision = 4.0; // translation over mean depth: prior sd 0.5 (weak, keeps the solve regular)
const double kInlier = 3.0, kOutlier = 5.0;

struct Residual {
    Vec3 e;        // tangent residual at g
    Vec3 a, c;     // along and across the epipolar line (an arbitrary tangent basis when there is none)
    double wa, wc; // precisions along and across
    double r2;     // squared normalised residual
};

// The residual of one pair under the current rotation (already applied to g), translation and scale.
Residual residual(Vec3 b, Vec3 g, Vec3 tau, double s) {
    Residual r;
    r.e = b - g * dot(b, g);
    Vec3 pt = tau - g * dot(g, tau);
    double pl = norm(pt);
    double inv = 1.0 / (s * s);
    if (pl > 1e-9) {
        r.a = pt * (1.0 / pl);
        r.c = cross(g, r.a);
        r.wc = inv;
        r.wa = 1.0 / (s * s + kDepthSpread * kDepthSpread * pl * pl);
        double ec = dot(r.c, r.e), ea = dot(r.a, r.e) - pl;
        r.r2 = r.wc * ec * ec + r.wa * ea * ea;
    } else {
        Vec3 ref = std::fabs(g.x) < 0.7 ? Vec3{1, 0, 0} : Vec3{0, 1, 0};
        Vec3 a = cross(g, ref);
        r.a = a * (1.0 / norm(a));
        r.c = cross(g, r.a);
        r.wa = r.wc = inv;
        r.r2 = dot(r.e, r.e) * inv;
    }
    return r;
}

// Robust scale of the residuals: across the epipolar line where there is one (that component
// carries no parallax), the whole residual otherwise.
double robustScale(const Vec3 *b, const Vec3 *g, int n, Vec3 tau, double *scratch) {
    bool epipolar = norm(tau) > 1e-9;
    for (int i = 0; i < n; ++i) {
        Residual r = residual(b[i], g[i], tau, 1.0);
        scratch[i] = epipolar ? std::fabs(dot(r.c, r.e)) : norm(r.e);
    }
    std::nth_element(scratch, scratch + n / 2, scratch + n);
    // Median of |x| for a normal is 0.6745 sigma; of a 2D norm, 1.1774 sigma.
    double s = epipolar ? scratch[n / 2] / 0.6745 : scratch[n / 2] / 1.1774;
    return std::max(kScaleFloor, s);
}

// Normal equations over [delta(3), tau(3)] with the robust weights of the current residuals.
void normalEquations(const Vec3 *b, const Vec3 *g, int n, Vec3 tau, double s, double *N, double *rhs) {
    for (int i = 0; i < 36; ++i) N[i] = 0;
    for (int i = 0; i < 6; ++i) rhs[i] = 0;
    for (int i = 0; i < n; ++i) {
        Residual r = residual(b[i], g[i], tau, s);
        double w = 1.0 / (1.0 + r.r2 / (kCauchy * kCauchy));
        // Row for a tangent direction d: d.e = delta.(g x d) + d.tau
        const Vec3 dirs[2] = {r.c, r.a};
        const double prec[2] = {r.wc * w, r.wa * w};
        for (int k = 0; k < 2; ++k) {
            Vec3 jd = cross(g[i], dirs[k]);
            double row[6] = {jd.x, jd.y, jd.z, dirs[k].x, dirs[k].y, dirs[k].z};
            double val = dot(dirs[k], r.e);
            for (int p = 0; p < 6; ++p) {
                rhs[p] += prec[k] * row[p] * val;
                for (int q = 0; q < 6; ++q) N[p * 6 + q] += prec[k] * row[p] * row[q];
            }
        }
    }
    for (int p = 3; p < 6; ++p) N[p * 6 + p] += kTauPriorPrecision;
}

}  // namespace

RelativeRotation solveRelativeRotation(const Vec3 *b, Vec3 *g, int n, uint8_t *flags) {
    RelativeRotation out;
    if (n < 6 || n > kMaxPairs) return out;
    double scratch[kMaxPairs];
    Quat total;
    Vec3 tau;
    double N[36], rhs[6];
    for (int it = 0; it < 6; ++it) {
        double s = robustScale(b, g, n, tau, scratch);
        normalEquations(b, g, n, tau, s, N, rhs);
        if (!cholesky(N, 6)) return out;
        cholSolve(N, 6, rhs);
        Vec3 d{rhs[0], rhs[1], rhs[2]};
        tau = Vec3{rhs[3], rhs[4], rhs[5]};
        if (!finite(d) || !finite(tau)) return out;
        Quat dq = expq(d);
        for (int i = 0; i < n; ++i) g[i] = rotate(dq, g[i]);
        total = normalized(dq * total);
        if (norm(d) < 1e-7 && it >= 2) break;
    }
    double s = robustScale(b, g, n, tau, scratch);
    int inliers = 0;
    for (int i = 0; i < n; ++i) {
        double r = std::sqrt(residual(b[i], g[i], tau, s).r2);
        uint8_t f = r < kInlier ? kPairInlier : (r > kOutlier ? kPairOutlier : kPairDoubtful);
        if (f == kPairInlier) ++inliers;
        if (flags) flags[i] = f;
    }
    normalEquations(b, g, n, tau, s, N, rhs);
    if (!cholesky(N, 6)) return out;
    // Covariance of delta: the top-left block of the inverse (translation marginalised).
    for (int c = 0; c < 3; ++c) {
        double col[6] = {0, 0, 0, 0, 0, 0};
        col[c] = 1;
        cholSolve(N, 6, col);
        for (int r = 0; r < 3; ++r) out.cov[r * 3 + c] = col[r];
    }
    out.delta = logq(total);
    out.tau = tau;
    out.scale = s;
    out.inliers = inliers;
    out.ok = finite(out.delta);
    return out;
}

}  // namespace ag
