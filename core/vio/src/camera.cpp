// Camera models: pinhole with radial-tangential distortion, and Kannala-Brandt (equidistant
// fisheye). Written from the published model definitions.
// SPDX-License-Identifier: AGPL-3.0-or-later
#include <cmath>

#include "ag_vio.h"

namespace {

// Past this angle from the optical axis the fisheye model is not trusted.
const double kMaxFisheyeAngle = 1.6580627893946132;  // 95 degrees

double kbPoly(const double *k, double th) {
    double t2 = th * th;
    return th * (1 + t2 * (k[0] + t2 * (k[1] + t2 * (k[2] + t2 * k[3]))));
}
double kbPolyDerivative(const double *k, double th) {
    double t2 = th * th;
    return 1 + t2 * (3 * k[0] + t2 * (5 * k[1] + t2 * (7 * k[2] + t2 * 9 * k[3])));
}

void radtanDistort(const double *d, double x, double y, double &xd, double &yd) {
    double r2 = x * x + y * y;
    double radial = 1 + r2 * (d[0] + r2 * (d[1] + r2 * d[4]));
    xd = x * radial + 2 * d[2] * x * y + d[3] * (r2 + 2 * x * x);
    yd = y * radial + d[2] * (r2 + 2 * y * y) + 2 * d[3] * x * y;
}

}  // namespace

extern "C" int ag_camera_project(const ag_camera *cam, const double point[3], double uv[2]) {
    if (!cam || !point || !uv) return 0;
    double X = point[0], Y = point[1], Z = point[2];
    if (!std::isfinite(X) || !std::isfinite(Y) || !std::isfinite(Z)) return 0;
    if (cam->model == AG_CAMERA_KANNALA_BRANDT) {
        double r = std::sqrt(X * X + Y * Y);
        double th = std::atan2(r, Z);
        if (th > kMaxFisheyeAngle) return 0;
        // The polynomial must still be rising here, or two angles would share a pixel.
        if (kbPolyDerivative(cam->dist, th) <= 0) return 0;
        double thd = kbPoly(cam->dist, th);
        double sx = r > 1e-12 ? X / r : 0, sy = r > 1e-12 ? Y / r : 0;
        uv[0] = cam->fx * thd * sx + cam->cx;
        uv[1] = cam->fy * thd * sy + cam->cy;
        return 1;
    }
    if (cam->model == AG_CAMERA_RADTAN) {
        if (Z < 1e-6) return 0;
        double x = X / Z, y = Y / Z, xd, yd;
        const double *d = cam->dist;
        // Refuse points past the fold of the radial polynomial.
        double r2 = x * x + y * y;
        if (1 + r2 * (3 * d[0] + r2 * (5 * d[1] + r2 * 7 * d[4])) <= 0) return 0;
        radtanDistort(d, x, y, xd, yd);
        uv[0] = cam->fx * xd + cam->cx;
        uv[1] = cam->fy * yd + cam->cy;
        return 1;
    }
    return 0;
}

extern "C" int ag_camera_unproject(const ag_camera *cam, const double uv[2], double bearing[3]) {
    if (!cam || !uv || !bearing) return 0;
    if (!(cam->fx > 0) || !(cam->fy > 0)) return 0;
    double mx = (uv[0] - cam->cx) / cam->fx, my = (uv[1] - cam->cy) / cam->fy;
    if (!std::isfinite(mx) || !std::isfinite(my)) return 0;
    if (cam->model == AG_CAMERA_KANNALA_BRANDT) {
        double thd = std::sqrt(mx * mx + my * my);
        double th = thd;
        bool ok = false;
        for (int i = 0; i < 30; ++i) {
            double f = kbPoly(cam->dist, th) - thd;
            double df = kbPolyDerivative(cam->dist, th);
            if (!(df > 1e-9)) return 0;
            double step = f / df;
            th -= step;
            if (std::fabs(step) < 1e-14) { ok = true; break; }
        }
        if (!ok || th < 0 || th > kMaxFisheyeAngle) return 0;
        double s = std::sin(th), c = std::cos(th);
        double sx = thd > 1e-12 ? mx / thd : 0, sy = thd > 1e-12 ? my / thd : 0;
        bearing[0] = s * sx; bearing[1] = s * sy; bearing[2] = c;
        return 1;
    }
    if (cam->model == AG_CAMERA_RADTAN) {
        // Newton on distort(x, y) = (mx, my) with a numerically stable analytic Jacobian.
        const double *d = cam->dist;
        double x = mx, y = my;
        bool ok = false;
        for (int i = 0; i < 40; ++i) {
            double xd, yd;
            radtanDistort(d, x, y, xd, yd);
            double ex = xd - mx, ey = yd - my;
            double r2 = x * x + y * y;
            double radial = 1 + r2 * (d[0] + r2 * (d[1] + r2 * d[4]));
            double dr = d[0] + r2 * (2 * d[1] + r2 * 3 * d[4]);  // d(radial)/d(r2)
            double a = radial + 2 * x * x * dr + 2 * d[2] * y + 6 * d[3] * x;
            double b = 2 * x * y * dr + 2 * d[2] * x + 2 * d[3] * y;
            double c = b;
            double e = radial + 2 * y * y * dr + 6 * d[2] * y + 2 * d[3] * x;
            double det = a * e - b * c;
            if (!(std::fabs(det) > 1e-12)) return 0;
            double sx = (e * ex - b * ey) / det, sy = (a * ey - c * ex) / det;
            x -= sx; y -= sy;
            if (std::fabs(sx) + std::fabs(sy) < 1e-14) { ok = true; break; }
        }
        if (!ok) return 0;
        double n = std::sqrt(x * x + y * y + 1);
        bearing[0] = x / n; bearing[1] = y / n; bearing[2] = 1 / n;
        return 1;
    }
    return 0;
}
