// The image front-end; the design notes are at the top of frontend.hpp.
// SPDX-License-Identifier: AGPL-3.0-or-later
#include "frontend.hpp"

#include <algorithm>
#include <cmath>
#include <new>

#include "relative_rotation.hpp"

namespace ag {

// MARK: Plane and pyramid

Plane::~Plane() { delete[] px; }

bool Plane::resize(int nw, int nh) {
    if (nw <= 0 || nh <= 0) return false;
    long need = long(nw) * long(nh);
    if (need > cap_) {
        float *p = new (std::nothrow) float[static_cast<unsigned long>(need)];
        if (!p) return false;
        delete[] px;
        px = p;
        cap_ = need;
    }
    w = nw;
    h = nh;
    return true;
}

void Plane::swap(Plane &o) {
    std::swap(w, o.w);
    std::swap(h, o.h);
    std::swap(px, o.px);
    std::swap(cap_, o.cap_);
}

void Pyramid::swap(Pyramid &o) {
    for (int l = 0; l < kMaxLevels; ++l) level[l].swap(o.level[l]);
    std::swap(levels, o.levels);
}

namespace {

constexpr int kMaxRadius = 8;
constexpr int kMaxSide = 2 * kMaxRadius + 3;   // the template is sampled one pixel wider for its gradient
constexpr int kMaxPatch = kMaxSide * kMaxSide;

inline double dbl(int v) { return static_cast<double>(v); }

// Samples a (2R+1)^2 patch of p centred on the continuous position (cx, cy), bilinear. Pixel
// centres sit at i + 0.5. False if any sample would read outside the plane.
bool samplePatch(const Plane &p, double cx, double cy, int R, float *out) {
    double fx = cx - 0.5 - dbl(R), fy = cy - 0.5 - dbl(R);
    if (!(fx > -1e8 && fx < 1e8 && fy > -1e8 && fy < 1e8)) return false;
    double flx = std::floor(fx), fly = std::floor(fy);
    int ix = static_cast<int>(flx), iy = static_cast<int>(fly);
    int side = 2 * R + 1;
    if (ix < 0 || iy < 0 || ix + side >= p.w || iy + side >= p.h) return false;
    float ax = static_cast<float>(fx - flx), ay = static_cast<float>(fy - fly);
    float w00 = (1 - ax) * (1 - ay), w10 = ax * (1 - ay), w01 = (1 - ax) * ay, w11 = ax * ay;
    for (int j = 0; j < side; ++j) {
        const float *r0 = p.px + long(iy + j) * p.w + ix;
        const float *r1 = r0 + p.w;
        float *o = out + j * side;
        for (int i = 0; i < side; ++i) o[i] = w00 * r0[i] + w10 * r0[i + 1] + w01 * r1[i] + w11 * r1[i + 1];
    }
    return true;
}

}  // namespace

// The template of one level: normalised values and gradients, and the inverse Hessian.
struct Template {
    int R = 0, n = 0;
    float t[kMaxPatch], gx[kMaxPatch], gy[kMaxPatch];
    double i00 = 0, i01 = 0, i11 = 0;   // inverse of the 2x2 Hessian
    double stdev = 0;
    double cornerness = 0;   // smaller over larger eigenvalue of the Hessian: 0 an edge, 1 a blob
};

struct RefTemplates {
    Template t[FrontEnd::kMaxTracks];
    bool used[FrontEnd::kMaxTracks];
};

namespace {

bool makeTemplate(const Plane &p, double cx, double cy, int R, Template *tp) {
    float ext[kMaxPatch];
    if (!samplePatch(p, cx, cy, R + 1, ext)) return false;
    int side = 2 * R + 1, es = side + 2;
    tp->R = R;
    tp->n = side * side;
    double sum = 0, sum2 = 0;
    for (int j = 0; j < side; ++j)
        for (int i = 0; i < side; ++i) {
            double v = ext[(j + 1) * es + i + 1];
            sum += v;
            sum2 += v * v;
        }
    double n = dbl(tp->n), mean = sum / n, var = std::max(0.0, sum2 / n - mean * mean);
    if (!(var > 1e-6)) return false;
    double sd = std::sqrt(var);
    tp->stdev = sd;
    float inv = static_cast<float>(1.0 / sd), m = static_cast<float>(mean);
    double h00 = 0, h01 = 0, h11 = 0;
    for (int j = 0; j < side; ++j) {
        for (int i = 0; i < side; ++i) {
            int k = j * side + i, e = (j + 1) * es + i + 1;
            tp->t[k] = (ext[e] - m) * inv;
            float gx = 0.5f * (ext[e + 1] - ext[e - 1]) * inv, gy = 0.5f * (ext[e + es] - ext[e - es]) * inv;
            tp->gx[k] = gx;
            tp->gy[k] = gy;
            h00 += double(gx) * double(gx);
            h01 += double(gx) * double(gy);
            h11 += double(gy) * double(gy);
        }
    }
    double det = h00 * h11 - h01 * h01;
    // A patch with gradient in one direction only (an edge) cannot fix a 2D position.
    double tr = h00 + h11;
    if (!(det > 1e-4 * tr * tr) || !(tr > 1e-9)) return false;
    double half = 0.5 * (h00 - h11);
    double root = std::sqrt(half * half + h01 * h01);
    tp->cornerness = (0.5 * tr - root) / std::max(0.5 * tr + root, 1e-300);
    tp->i00 = h11 / det;
    tp->i01 = -h01 / det;
    tp->i11 = h00 / det;
    return true;
}

// The sums below run in kLanes independent accumulators, combined at the end in a fixed
// order: the compiler may then keep them in vector registers (a single running sum is a chain
// of dependent additions it must not reorder without fast-math). Same order every run, so the
// results are still bit for bit repeatable. Measured on the host: about a third of the
// front-end's time was these loops.
constexpr int kLanes = 8;

// Mean and variance of n samples (the variance as E[c^2] - mean^2, in double).
inline bool meanVar(const float *c, int n, double *mean, double *var) {
    double s[kLanes] = {}, s2[kLanes] = {};
    int k = 0;
    for (; k + kLanes <= n; k += kLanes)
        for (int l = 0; l < kLanes; ++l) {
            double v = double(c[k + l]);
            s[l] += v;
            s2[l] += v * v;
        }
    double sum = 0, sum2 = 0;
    for (; k < n; ++k) { sum += double(c[k]); sum2 += double(c[k]) * double(c[k]); }
    for (int l = 0; l < kLanes; ++l) { sum += s[l]; sum2 += s2[l]; }
    *mean = sum / dbl(n);
    *var = sum2 / dbl(n) - *mean * *mean;
    return *var > 1e-6;
}

// The residual's projections on the template gradients and its square, normalised patch.
inline void residuals(const Template &tp, const float *c, float m, float inv, bool gradients, double *bx, double *by, double *rr) {
    const int n = tp.n;
    float ax[kLanes] = {}, ay[kLanes] = {}, ar[kLanes] = {};
    int k = 0;
    for (; k + kLanes <= n; k += kLanes)
        for (int l = 0; l < kLanes; ++l) {
            float r = (c[k + l] - m) * inv - tp.t[k + l];
            ax[l] += tp.gx[k + l] * r;
            ay[l] += tp.gy[k + l] * r;
            ar[l] += r * r;
        }
    double sx = 0, sy = 0, sr = 0;
    for (; k < n; ++k) {
        float r = (c[k] - m) * inv - tp.t[k];
        sx += double(tp.gx[k] * r);
        sy += double(tp.gy[k] * r);
        sr += double(r * r);
    }
    for (int l = 0; l < kLanes; ++l) { sx += double(ax[l]); sy += double(ay[l]); sr += double(ar[l]); }
    if (gradients) { *bx = sx; *by = sy; }
    *rr = sr;
}

// Inverse compositional Lucas-Kanade on one level, normalised patches. (*qx, *qy) in: the
// guess, out: the result. Returns the normalised correlation at the result, or -2 on failure.
double trackLevel(const Template &tp, const Plane &img, double *qx, double *qy, int maxIterations, double eps) {
    float c[kMaxPatch];
    int n = tp.n;
    double x = *qx, y = *qy, rho = -2;
    for (int it = 0; it <= maxIterations; ++it) {
        if (!samplePatch(img, x, y, tp.R, c)) return -2;
        double mean, var;
        if (!meanVar(c, n, &mean, &var)) return -2;
        float inv = static_cast<float>(1.0 / std::sqrt(var)), m = static_cast<float>(mean);
        double bx = 0, by = 0, rr = 0;
        residuals(tp, c, m, inv, true, &bx, &by, &rr);
        rho = 1.0 - 0.5 * rr / dbl(n);
        if (it == maxIterations) break;
        double dx = tp.i00 * bx + tp.i01 * by, dy = tp.i01 * bx + tp.i11 * by;
        if (!std::isfinite(dx) || !std::isfinite(dy)) return -2;
        x -= dx;
        y -= dy;
        if (dx * dx + dy * dy < eps * eps) {
            // One more sample for the correlation at the converged position.
            if (!samplePatch(img, x, y, tp.R, c)) return -2;
            if (!meanVar(c, n, &mean, &var)) return -2;
            inv = static_cast<float>(1.0 / std::sqrt(var)); m = static_cast<float>(mean);
            residuals(tp, c, m, inv, false, &bx, &by, &rr);
            rho = 1.0 - 0.5 * rr / dbl(n);
            break;
        }
    }
    *qx = x;
    *qy = y;
    return rho;
}

uint64_t nextRandom(uint64_t *s) {
    uint64_t z = (*s += 0x9E3779B97F4A7C15ull);
    z = (z ^ (z >> 30)) * 0xBF58476D1CE4E5B9ull;
    z = (z ^ (z >> 27)) * 0x94D049BB133111EBull;
    return z ^ (z >> 31);
}

// The integer box reduction between the configured camera's width and the image's, when the
// image is such a reduction (as a platform's downscale by an integer factor drops the
// remainder); otherwise the plain ratio.
double reduction(int cameraSize, int imageSize) {
    int k = cameraSize / imageSize;
    if (k >= 1 && cameraSize - k * imageSize < k) return dbl(k);
    return dbl(cameraSize) / dbl(imageSize);
}

}  // namespace

double trackPoint(const Pyramid &prev, const Pyramid &cur, int levels, int radius, double x0, double y0, double *x, double *y, double *contrast,
                  double *spread) {
    levels = std::min(levels, std::min(prev.levels, cur.levels));
    if (levels < 1) return -3;
    radius = std::max(1, std::min(kMaxRadius, radius));
    double s = std::ldexp(1.0, -(levels - 1));
    double qx = *x * s, qy = *y * s;
    double rho = -3;
    for (int l = levels - 1; l >= 0; --l) {
        double sc = std::ldexp(1.0, -l);
        Template tp;
        bool ok = makeTemplate(prev.level[l], x0 * sc, y0 * sc, radius, &tp);
        if (ok) {
            double gx = qx, gy = qy;
            double r = trackLevel(tp, cur.level[l], &gx, &gy, l == 0 ? 15 : 10, l == 0 ? 0.01 : 0.03);
            if (r > -1.5) {
                qx = gx; qy = gy;
                if (l == 0) {
                    rho = r;
                    if (contrast) *contrast = tp.stdev;
                    // Normalised units: noise of one grey level is 1 / stdev there.
                    if (spread) *spread = std::sqrt(0.5 * (tp.i00 + tp.i11)) / tp.stdev;
                }
            } else if (l == 0) {
                return -3;
            }
        } else if (l == 0) {
            return -3;
        }
        if (l > 0) { qx *= 2; qy *= 2; }
    }
    *x = qx;
    *y = qy;
    return rho;
}

// MARK: FrontEnd

FrontEnd::~FrontEnd() { delete refs_; }

int FrontEnd::takeSlot() {
    if (!refs_) return -1;
    for (int i = 0; i < kMaxTracks; ++i) if (!refs_->used[i]) { refs_->used[i] = true; refs_->t[i].R = 0; return i; }
    return -1;
}

void FrontEnd::freeSlot(int slot) {
    if (refs_ && slot >= 0 && slot < kMaxTracks) refs_->used[slot] = false;
}

void FrontEnd::reset() {
    if (refs_) for (bool &u : refs_->used) u = false;
    havePrev_ = false;
    nt_ = 0;
    nextId_ = 1;
    n_ = 0;
    stats_ = ag_frontend_stats();
    rng_ = 0x9E3779B97F4A7C15ull;
    noise_ = 0;
}

void FrontEnd::toCamera(const FrontEndInput &in, double x, double y, double *u, double *v) const {
    *u = x * reduction(in.camera.width, in.width);
    *v = y * reduction(in.camera.height, in.height);
}

void FrontEnd::toImage(const FrontEndInput &in, double u, double v, double *x, double *y) const {
    *x = u / reduction(in.camera.width, in.width);
    *y = v / reduction(in.camera.height, in.height);
}

namespace {

// One 2x2 box reduction of a float plane into b (b's size set by the caller).
void halve(const Plane &a, Plane &b) {
    const int nw = b.w, nh = b.h, aw = a.w;
    for (int y = 0; y < nh; ++y) {
        const float *r0 = a.px + long(2 * y) * aw, *r1 = r0 + aw;
        float *o = b.px + long(y) * nw;
        for (int x = 0; x < nw; ++x) o[x] = 0.25f * ((r0[2 * x] + r0[2 * x + 1]) + (r1[2 * x] + r1[2 * x + 1]));
    }
}

}  // namespace

bool buildPyramid(const uint8_t *luma, int width, int height, int stride, int maxLevels, Pyramid *out, int reduction) {
    Pyramid &p = *out;
    const int r = std::max(1, reduction);
    const int w0 = width / r, h0 = height / r;
    if (!p.level[0].resize(w0, h0)) return false;
    if (r == 1) {
        for (int y = 0; y < h0; ++y) {
            const uint8_t *row = luma + long(y) * stride;
            float *o = p.level[0].px + long(y) * w0;
            for (int x = 0; x < w0; ++x) o[x] = static_cast<float>(row[x]);
        }
    } else {
        // The box sum of each r x r block straight from the 8-bit rows (no full-size copy):
        // column sums of r rows into one integer row, then r of those per output pixel.
        uint32_t acc[4096];
        if (w0 * r > 4096) {
            // Wider than the accumulator: fall back to summing per block (slower, same result).
            const float inv = 1.0f / static_cast<float>(r * r);
            for (int y = 0; y < h0; ++y) {
                float *o = p.level[0].px + long(y) * w0;
                for (int x = 0; x < w0; ++x) {
                    uint32_t sum = 0;
                    for (int dy = 0; dy < r; ++dy) {
                        const uint8_t *row = luma + long(y * r + dy) * stride + long(x) * r;
                        for (int dx = 0; dx < r; ++dx) sum += row[dx];
                    }
                    o[x] = static_cast<float>(sum) * inv;
                }
            }
        } else {
            const int span = w0 * r;
            const float inv = 1.0f / static_cast<float>(r * r);
            for (int y = 0; y < h0; ++y) {
                for (int x = 0; x < span; ++x) acc[x] = 0;
                for (int dy = 0; dy < r; ++dy) {
                    const uint8_t *row = luma + long(y * r + dy) * stride;
                    for (int x = 0; x < span; ++x) acc[x] += row[x];
                }
                float *o = p.level[0].px + long(y) * w0;
                for (int x = 0; x < w0; ++x) {
                    uint32_t sum = 0;
                    for (int dx = 0; dx < r; ++dx) sum += acc[x * r + dx];
                    o[x] = static_cast<float>(sum) * inv;
                }
            }
        }
    }
    int levels = 1;
    // Down to a top level of about 24 pixels on the short side.
    while (levels < std::min(maxLevels, Pyramid::kMaxLevels)) {
        const Plane &a = p.level[levels - 1];
        int nw = a.w / 2, nh = a.h / 2;
        if (std::min(nw, nh) < 24) break;
        Plane &b = p.level[levels];
        if (!b.resize(nw, nh)) return false;
        halve(a, b);
        ++levels;
    }
    p.levels = levels;
    return true;
}

bool FrontEnd::buildPyramid(const FrontEndInput &in) {
    return ag::buildPyramid(in.luma, in.width * reduction_, in.height * reduction_, in.stride, Pyramid::kMaxLevels, &cur_, reduction_);
}

bool FrontEnd::rescaleTo(int newW, int newH) {
    // The budget's reduction moves by powers of two: one halving or doubling at a time.
    for (int guard = 0; guard < 8 && (prevW_ != newW || prevH_ != newH); ++guard) {
        if (prevW_ > newW) {
            if (!rescalePrevious(prevW_ / 2, prevH_ / 2)) return false;
            continue;
        }
        int k = 1;
        while (k < 8 && ((newW >> k) != prevW_ || (newH >> k) != prevH_)) ++k;
        if (k == 8 || !rescalePrevious(newW >> (k - 1), newH >> (k - 1))) return false;
    }
    return prevW_ == newW && prevH_ == newH;
}

bool FrontEnd::rescalePrevious(int newW, int newH) {
    if (!havePrev_ || prev_.levels < 1) return false;
    const bool smaller = newW == prevW_ / 2 && newH == prevH_ / 2;
    const bool larger = prevW_ == newW / 2 && prevH_ == newH / 2;
    if (!smaller && !larger) return false;
    if (smaller) {
        // The previous level 1 is exactly the new size's level 0 (2x2 boxes of r x r boxes are
        // 2r x 2r boxes): shift the pyramid down a level.
        if (prev_.levels < 2) return false;
        for (int l = 0; l + 1 < prev_.levels; ++l) prev_.level[l].swap(prev_.level[l + 1]);
        --prev_.levels;
        for (int i = 0; i < nt_; ++i) { tracks_[i].x *= 0.5; tracks_[i].y *= 0.5; }
    } else {
        // Shift up a level and resample the old level 0 at twice the size (bilinear) for the new
        // finest level: one image of slightly softer tracking, no track lost.
        if (prev_.levels >= Pyramid::kMaxLevels) prev_.levels = Pyramid::kMaxLevels - 1;
        for (int l = prev_.levels; l >= 1; --l) prev_.level[l].swap(prev_.level[l - 1]);
        ++prev_.levels;
        const Plane &src = prev_.level[1];
        Plane &dst = prev_.level[0];
        if (!dst.resize(newW, newH)) return false;
        for (int y = 0; y < newH; ++y) {
            double fy = std::min(std::max(0.5 * (dbl(y) + 0.5) - 0.5, 0.0), dbl(src.h - 1));
            int y0 = std::min(static_cast<int>(fy), src.h - 1), y1 = std::min(y0 + 1, src.h - 1);
            float ay = static_cast<float>(fy - dbl(y0));
            const float *r0 = src.px + long(y0) * src.w, *r1 = src.px + long(y1) * src.w;
            float *o = dst.px + long(y) * newW;
            for (int x = 0; x < newW; ++x) {
                double fx = std::min(std::max(0.5 * (dbl(x) + 0.5) - 0.5, 0.0), dbl(src.w - 1));
                int x0 = std::min(static_cast<int>(fx), src.w - 1), x1 = std::min(x0 + 1, src.w - 1);
                float ax = static_cast<float>(fx - dbl(x0));
                o[x] = (1 - ay) * ((1 - ax) * r0[x0] + ax * r0[x1]) + ay * ((1 - ax) * r1[x0] + ax * r1[x1]);
            }
        }
        for (int i = 0; i < nt_; ++i) { tracks_[i].x *= 2.0; tracks_[i].y *= 2.0; }
    }
    // The reference patches were cut at the old size: they are renewed at the next image.
    for (int i = 0; i < nt_; ++i) if (refs_ && tracks_[i].slot >= 0) refs_->t[tracks_[i].slot].R = 0;
    prevW_ = newW;
    prevH_ = newH;
    return true;
}

double FrontEnd::measureNoise() const {
    // A mask whose response to smooth image structure is zero and to white noise of sigma s has
    // standard deviation 6 s. Texture lifts the upper quantiles, so the lower quartile is used
    // (0.3186 sigma for the absolute value of a normal variable).
    const Plane &p = cur_.level[0];
    static constexpr int kBins = 4096;
    int hist[kBins];
    for (int &b : hist) b = 0;
    int total = 0;
    int step = std::max(2, std::min(p.w, p.h) / 160);
    for (int y = 1; y + 1 < p.h; y += step) {
        const float *a = p.px + long(y - 1) * p.w, *b = a + p.w, *c = b + p.w;
        for (int x = 1; x + 1 < p.w; x += step) {
            float v = a[x - 1] - 2 * a[x] + a[x + 1] - 2 * (b[x - 1] - 2 * b[x] + b[x + 1]) + c[x - 1] - 2 * c[x] + c[x + 1];
            int bin = std::min(kBins - 1, static_cast<int>(std::fabs(v)));
            ++hist[bin];
            ++total;
        }
    }
    if (total == 0) return 0;
    int want = total / 4, acc = 0;
    for (int bin = 0; bin < kBins; ++bin) {
        acc += hist[bin];
        if (acc > want) {
            // Interpolate inside the bin: the response of an 8-bit image is an integer.
            double inside = dbl(want - (acc - hist[bin])) / dbl(std::max(1, hist[bin]));
            return (dbl(bin) + inside) / (0.3186 * 6.0);
        }
    }
    return dbl(kBins) / (0.3186 * 6.0);
}

bool FrontEnd::process(const FrontEndInput &given) {
    if (!given.luma || given.width < 32 || given.height < 32 || given.stride < given.width) return false;
    if (given.camera.width <= 0 || given.camera.height <= 0) return false;
    if (!refs_) {
        refs_ = new (std::nothrow) RefTemplates();
        if (!refs_) return false;
        for (bool &u : refs_->used) u = false;
    }
    // The working image: the given one box-reduced by the budget's power of two (never under 32
    // pixels). Everything below works on it; positions go back to the camera's pixels by the
    // whole reduction between the camera's size and the working size.
    int r = 1;
    while (r < given.reduction && given.width / (2 * r) >= 32 && given.height / (2 * r) >= 32) r *= 2;
    reduction_ = r;
    FrontEndInput in = given;
    in.width = given.width / r;
    in.height = given.height / r;
    if (havePrev_ && (in.width != prevW_ || in.height != prevH_)) {
        // The noise of a box-reduced image is not that of the old size (white noise halves per
        // 2x2 box, an ISP's correlated noise less): measured afresh rather than carried over.
        noise_ = 0;
        if (!rescaleTo(in.width, in.height)) {
            // A new image size starts the tracks over.
            havePrev_ = false;
            for (int i = 0; i < nt_; ++i) freeSlot(tracks_[i].slot);
            nt_ = 0;
        }
    }
    if (!buildPyramid(in)) return false;
    ++stats_.images;
    stats_.image_width = in.width;
    stats_.image_height = in.height;
    stats_.reduction = r;
    stats_.tracked = stats_.detected = 0;
    stats_.lost_view = stats_.lost_klt = stats_.lost_backward = stats_.lost_photometric = stats_.lost_geometry = 0;
    stats_.gyro_rotation_rad = 0;
    stats_.rotation_correction_rad = 0;
    stats_.geometry_threshold_px = 0;

    // Sizes from the image and the budget.
    double w = dbl(in.width);
    int levels = std::max(2, 1 + static_cast<int>(std::floor(std::log2(w / 80.0))));
    if (in.pressure >= 2) --levels;
    levels_ = std::max(1, std::min(levels, cur_.levels));
    int radius = static_cast<int>(std::lround(3.0 + w / 320.0));
    if (in.pressure >= 1) --radius;
    radius_ = std::max(3, std::min(kMaxRadius - 1, radius));
    stats_.levels = levels_;
    stats_.patch_radius = radius_;
    stats_.target = std::max(8, std::min(kMaxTracks, in.targetFeatures));

    // The noise of this image, smoothed a little over images; quantisation (1/sqrt(12) of a
    // grey level) is the floor.
    double nz = measureNoise();
    noise_ = noise_ > 0 ? noise_ + 0.3 * (nz - noise_) : nz;
    stats_.noise_sigma = std::max(noise_, 0.29);

    if (havePrev_) track(in);
    detect(in);

    n_ = 0;
    for (int i = 0; i < nt_; ++i) {
        double u, v;
        toCamera(in, tracks_[i].x, tracks_[i].y, &u, &v);
        out_[n_].id = tracks_[i].id;
        out_[n_].u = u;
        out_[n_].v = v;
        ++n_;
    }
    stats_.features = n_;
    cur_.swap(prev_);
    havePrev_ = true;
    prevW_ = in.width;
    prevH_ = in.height;
    return true;
}

void FrontEnd::track(const FrontEndInput &in) {
    double x0[kMaxTracks], y0[kMaxTracks];
    // Pixel limits are set at 640 wide and grow with the working width above it; below 640 they
    // are clamped, not shrunk, so a small image is never held to tighter pixel limits than a
    // 640-wide one (sub-pixel accuracy does not improve as the image gets smaller).
    const double scale = std::max(1.0, dbl(in.width) / 640.0);
    const double fbLimit = 0.5 * scale;
    const double noise = stats_.noise_sigma;
    const double border = dbl(radius_ + 2);
    if (in.haveRotation) stats_.gyro_rotation_rad = 2.0 * std::acos(std::min(1.0, std::fabs(in.rotation.w)));
    int kept = 0;
    for (int i = 0; i < nt_; ++i) {
        Track t = tracks_[i];
        auto drop = [&](int32_t *counter) { ++*counter; freeSlot(t.slot); };
        double px = t.x, py = t.y;
        if (in.haveRotation) {
            double uv[2], b[3];
            toCamera(in, t.x, t.y, &uv[0], &uv[1]);
            if (!ag_camera_unproject(&in.camera, uv, b)) { drop(&stats_.lost_view); continue; }
            Vec3 r = rotate(in.rotation, Vec3{b[0], b[1], b[2]});
            double p3[3] = {r.x, r.y, r.z}, uv2[2];
            if (!ag_camera_project(&in.camera, p3, uv2)) { drop(&stats_.lost_view); continue; }
            toImage(in, uv2[0], uv2[1], &px, &py);
        }
        if (px < border || py < border || px > dbl(in.width) - border || py > dbl(in.height) - border) { drop(&stats_.lost_view); continue; }
        double x = px, y = py, contrast = 0, spread = 0;
        double rho = trackPoint(prev_, cur_, levels_, radius_, t.x, t.y, &x, &y, &contrast, &spread);
        if (rho < -1.5 || x < border || y < border || x > dbl(in.width) - border || y > dbl(in.height) - border) { drop(&stats_.lost_klt); continue; }
        // Forward-backward: from the result, back to the previous image, started from the
        // result minus the predicted motion.
        double bx = x - (px - t.x), by = y - (py - t.y);
        double rb = trackPoint(cur_, prev_, levels_, radius_, x, y, &bx, &by);
        // The round trip of a good track misses by its position noise twice over (each way
        // has the image noise through the patch's Hessian): the limit is the larger of a fixed
        // share of the image and three of those sigmas.
        double fb = std::max(fbLimit, 3.0 * std::sqrt(2.0) * spread * noise);
        if (rb < -1.5 || (bx - t.x) * (bx - t.x) + (by - t.y) * (by - t.y) > fb * fb) { drop(&stats_.lost_backward); continue; }
        // The patch must still look like itself. Two noisy views of a patch whose contrast
        // (standard deviation, noise included) is c correlate at about 1 - (noise / c)^2 even
        // when they match exactly; the bar allows twice that loss and a margin (blur and the
        // change of view between two images cost some more).
        double expected = 1.0 - 2.0 * noise * noise / std::max(contrast * contrast, 1e-9);
        if (rho < std::max(0.5, expected - 0.2)) { drop(&stats_.lost_photometric); continue; }
        // Against drift: refine on the patch as it looked when the track began (or when it was
        // last renewed), as long as it still matches; renew it once the view has changed.
        bool renew = true;
        // The reference keeps the radius it was cut with: a budget change of the tracking window
        // (pressure) does not drop every reference at once.
        if (refs_ && t.slot >= 0 && refs_->t[t.slot].R > 0) {
            double rx = x, ry = y;
            double rr = trackLevel(refs_->t[t.slot], cur_.level[0], &rx, &ry, 8, 0.01);
            double refExpected = 1.0 - 2.0 * noise * noise / std::max(refs_->t[t.slot].stdev * refs_->t[t.slot].stdev, 1e-9);
            if (rr > refExpected - 0.08 && (rx - x) * (rx - x) + (ry - y) * (ry - y) < scale * scale) { x = rx; y = ry; renew = false; }
        }
        if (renew && refs_) {
            if (t.slot < 0) t.slot = takeSlot();
            if (t.slot >= 0 && !makeTemplate(cur_.level[0], x, y, radius_, &refs_->t[t.slot])) refs_->t[t.slot].R = 0;
        }
        x0[kept] = t.x;
        y0[kept] = t.y;
        t.x = x;
        t.y = y;
        ++t.age;
        tracks_[kept++] = t;
    }
    nt_ = kept;
    geometry(in, x0, y0);
    stats_.tracked = nt_;
}

int translationRansac(const Vec3 *b, const Vec3 *g, const bool *ok, int n, double thr0, double thrMin, double thrMax, uint64_t *rng,
                      uint8_t *inlier, double *threshold) {
    // The epipolar residual of a pair given the translation direction tau (zero: rotation only),
    // an angle in radians: the distance of b from the plane through g and tau.
    auto residual = [](const Vec3 &tau, bool pure, const Vec3 &bb, const Vec3 &gg) {
        Vec3 nrm = cross(gg, bb);
        if (pure) return norm(nrm);
        double den = std::max(norm(cross(tau, gg)), 0.1);
        return std::fabs(dot(tau, nrm)) / den;
    };
    for (int k = 0; k < n; ++k) inlier[k] = 0;
    *threshold = thr0;
    if (n < 2) return 0;
    Vec3 bestTau;
    bool bestPure = true;
    int best = -1, pureCount = 0, transCount = -1;
    // Hypotheses: no translation, then two-point translation directions.
    for (int it = -1; it < 48; ++it) {
        Vec3 tau;
        bool pure = it < 0;
        if (!pure) {
            int i = static_cast<int>(nextRandom(rng) % static_cast<uint64_t>(n));
            int j = static_cast<int>(nextRandom(rng) % static_cast<uint64_t>(n));
            if (i == j || !ok[i] || !ok[j]) continue;
            tau = cross(cross(g[i], b[i]), cross(g[j], b[j]));
            double tn = norm(tau);
            if (!(tn > 1e-12)) continue;
            tau = tau * (1.0 / tn);
        }
        int count = 0;
        for (int k = 0; k < n; ++k) if (ok[k] && residual(tau, pure, b[k], g[k]) < thr0) ++count;
        if (pure) pureCount = count;
        else transCount = std::max(transCount, count);
        if (count > best) { best = count; bestTau = tau; bestPure = pure; }
    }
    // Model selection: a translation hypothesis checks only the displacement across its epipolar
    // lines, so any direction admits the wrong matches that happen to lie along its lines. With
    // as many hypotheses as tried, one always gains a few of them when the motion is a rotation.
    // So rotation alone stands unless a translation explains clearly more.
    // That choice sets the threshold; it does not by itself reject the minority the translation
    // explains (see the rescue below).
    const bool selectedPure = !bestPure && pureCount >= 0.9 * dbl(best);
    if (selectedPure) { bestPure = true; bestTau = Vec3{}; }
    // The threshold from the residuals of the best hypothesis (a robust sigma), bounded.
    double res[FrontEnd::kMaxTracks];
    int m = 0;
    for (int k = 0; k < n && m < FrontEnd::kMaxTracks; ++k) if (ok[k]) res[m++] = residual(bestTau, bestPure, b[k], g[k]);
    if (m == 0) return 0;
    std::nth_element(res, res + m / 2, res + m);
    double thr = std::max(thrMin, std::min(thrMax, 4.0 * 1.4826 * res[m / 2]));
    int count = 0;
    for (int k = 0; k < n; ++k) {
        inlier[k] = ok[k] && residual(bestTau, bestPure, b[k], g[k]) < thr ? 1 : 0;
        count += inlier[k];
    }
    // Rotation alone was kept although a translation explained more: the points only a
    // translation explains may be the near ones, the few that carry the translation and with it
    // the scale (a seated head moving a centimetre with a desk in view: 5 to 10 of 100 points),
    // or wrong matches that a random direction happens to line up. Among the points rotation
    // rejects, a real minority shares one translation (a direction drawn from two of them
    // explains most of them) and moves the way real points do (away from the epipole along its
    // line, the same way for all: positive depth; wrong matches are either sign). Wrong matches
    // share neither. So they stay when one direction explains at least half of the rejected
    // points and at least kRescueMin, and 80% of those agree in sign (the agreeing ones stay).
    if (selectedPure && transCount > pureCount) {
        constexpr int kRescueMin = 3;
        int cand[FrontEnd::kMaxTracks], nc = 0;
        for (int k = 0; k < n && nc < FrontEnd::kMaxTracks; ++k) if (ok[k] && !inlier[k]) cand[nc++] = k;
        Vec3 tauR;
        int bestR = 0;
        for (int it = 0; it < 48 && nc >= kRescueMin; ++it) {
            int i = cand[nextRandom(rng) % static_cast<uint64_t>(nc)], j = cand[nextRandom(rng) % static_cast<uint64_t>(nc)];
            if (i == j) continue;
            Vec3 tau = cross(cross(g[i], b[i]), cross(g[j], b[j]));
            double tn = norm(tau);
            if (!(tn > 1e-12)) continue;
            tau = tau * (1.0 / tn);
            int c = 0;
            for (int a = 0; a < nc; ++a) c += residual(tau, false, b[cand[a]], g[cand[a]]) < thr ? 1 : 0;
            if (c > bestR) { bestR = c; tauR = tau; }
        }
        if (bestR >= kRescueMin && 2 * bestR >= nc) {
            int sign[FrontEnd::kMaxTracks], plus = 0, minus = 0;
            for (int a = 0; a < nc; ++a) {
                sign[a] = 0;
                const int k = cand[a];
                if (!(residual(tauR, false, b[k], g[k]) < thr)) continue;
                // g = lambda b - t (up to scale) for a point in front: cross(g, b) runs along
                // cross(b, t); its sign against cross(b, tau) is the sign of tau.
                double sd = dot(cross(g[k], b[k]), cross(b[k], tauR));
                sign[a] = sd > 0 ? 1 : sd < 0 ? -1 : 0;
                plus += sign[a] > 0 ? 1 : 0;
                minus += sign[a] < 0 ? 1 : 0;
            }
            const int want = plus >= minus ? 1 : -1, agree = std::max(plus, minus);
            if (agree >= kRescueMin && 5 * agree >= 4 * (plus + minus)) {
                for (int a = 0; a < nc; ++a) if (sign[a] == want) { inlier[cand[a]] = 1; ++count; }
            }
        }
    }
    *threshold = thr;
    return count;
}

void FrontEnd::geometry(const FrontEndInput &in, const double *x0, const double *y0) {
    if (nt_ < 2) return;
    // Bearings: b in the previous view, g the current one rotated into the previous view by the
    // gyro (camera(prev) from camera(cur) is the conjugate of the input rotation).
    Vec3 b[kMaxTracks], g[kMaxTracks], gr[kMaxTracks];
    bool okb[kMaxTracks];
    Quat back = in.haveRotation ? conj(in.rotation) : Quat{};
    int valid = 0;
    for (int i = 0; i < nt_; ++i) {
        double uv[2], d0[3], d1[3];
        toCamera(in, x0[i], y0[i], &uv[0], &uv[1]);
        bool a = ag_camera_unproject(&in.camera, uv, d0) != 0;
        toCamera(in, tracks_[i].x, tracks_[i].y, &uv[0], &uv[1]);
        bool c = ag_camera_unproject(&in.camera, uv, d1) != 0;
        okb[i] = a && c;
        b[i] = Vec3{d0[0], d0[1], d0[2]};
        g[i] = rotate(back, Vec3{d1[0], d1[1], d1[2]});
        gr[i] = g[i];
        valid += okb[i] ? 1 : 0;
    }
    // Pixels per radian of the image, at the centre.
    double f = in.camera.fx / reduction(in.camera.width, in.width);
    double scale = std::max(1.0, dbl(in.width) / 640.0);  // clamped below 640 wide, as in track()
    double thr0 = 2.0 * scale / f, thrMin = 0.75 * scale / f, thrMax = 6.0 * scale / f;
    if (valid < 8) {
        // Too few for the two-point search (a close-up, low texture): a track still goes when
        // it moves unlike the rotation (the gyro's) by more than the widest threshold and more
        // than three times what the others leave, so a gross mismatch (a hand edge, a repeat)
        // does not reach the filter while the parallax they share stays.
        if (!in.haveRotation || valid < 2) return;
        double res[kMaxTracks], sorted[kMaxTracks];
        int m = 0;
        for (int i = 0; i < nt_; ++i) {
            res[i] = okb[i] ? norm(cross(g[i], b[i])) : 0;
            if (okb[i]) sorted[m++] = res[i];
        }
        std::nth_element(sorted, sorted + m / 2, sorted + m);
        double limit = std::max(thrMax, 3.0 * sorted[m / 2]);
        stats_.geometry_threshold_px = limit * f;
        int kept = 0;
        for (int i = 0; i < nt_; ++i) {
            if (okb[i] && res[i] > limit) { ++stats_.lost_geometry; freeSlot(tracks_[i].slot); continue; }
            tracks_[kept++] = tracks_[i];
        }
        nt_ = kept;
        return;
    }
    // The rotation corrected from the tracks: the gyro's may be off by the time offset and bias
    // the tracker has not learned yet.
    bool haveRefined = false;
    {
        Vec3 bs[kMaxPairs], gs[kMaxPairs];
        int m = 0;
        int stride = std::max(1, (nt_ + kMaxPairs - 1) / kMaxPairs);
        for (int i = 0; i < nt_ && m < kMaxPairs; i += stride) if (okb[i]) { bs[m] = b[i]; gs[m] = g[i]; ++m; }
        if (m >= 6) {
            RelativeRotation rr = solveRelativeRotation(bs, gs, m, nullptr);
            if (rr.ok && finite(rr.delta) && norm(rr.delta) < 0.5) {
                Quat dq = expq(rr.delta);
                for (int i = 0; i < nt_; ++i) gr[i] = rotate(dq, g[i]);
                haveRefined = true;
                stats_.rotation_correction_rad = norm(rr.delta);
            }
        }
    }
    uint8_t bestIn[kMaxTracks];
    int bestCount = -1;
    double bestThr = thr0;
    for (int set = 0; set < (haveRefined ? 2 : 1); ++set) {
        uint8_t inl[kMaxTracks];
        double thr = thr0;
        int count = translationRansac(b, set == 0 ? g : gr, okb, nt_, thr0, thrMin, thrMax, &rng_, inl, &thr);
        if (count > bestCount) {
            bestCount = count;
            bestThr = thr;
            for (int k = 0; k < nt_; ++k) bestIn[k] = inl[k];
        }
    }
    stats_.geometry_threshold_px = bestThr * f;
    int kept = 0;
    for (int i = 0; i < nt_; ++i) {
        if (!bestIn[i]) { ++stats_.lost_geometry; freeSlot(tracks_[i].slot); continue; }
        tracks_[kept++] = tracks_[i];
    }
    nt_ = kept;
}

void FrontEnd::detect(const FrontEndInput &in) {
    int target = stats_.target;
    // The grid: about one cell for every two features wanted, cells near square.
    double w = dbl(in.width), h = dbl(in.height);
    int cells = std::max(4, target / 2);
    int cols = std::max(2, static_cast<int>(std::lround(std::sqrt(dbl(cells) * w / h))));
    int rows = std::max(2, (cells + cols - 1) / cols);
    stats_.grid_cols = cols;
    stats_.grid_rows = rows;
    if (nt_ >= target) return;
    const int cap = 3;
    int counts[kMaxTracks * 2];
    int ncell = std::min(cols * rows, kMaxTracks * 2);
    for (int c = 0; c < ncell; ++c) counts[c] = 0;
    auto cellOf = [&](double x, double y) {
        int cx = std::min(cols - 1, std::max(0, static_cast<int>(x / w * dbl(cols))));
        int cy = std::min(rows - 1, std::max(0, static_cast<int>(y / h * dbl(rows))));
        return std::min(ncell - 1, cy * cols + cx);
    };
    for (int i = 0; i < nt_; ++i) ++counts[cellOf(tracks_[i].x, tracks_[i].y)];
    bool need = false;
    for (int c = 0; c < ncell; ++c) need = need || counts[c] < cap;
    if (!need) return;

    // Detection level: the finest whose width is under 640 (so the cost does not grow with
    // the image past that); positions come back to level 0 exactly.
    int dl = 0;
    while (dl + 1 < cur_.levels && cur_.level[dl].w >= 640) ++dl;
    const Plane &p = cur_.level[dl];
    double toL0 = std::ldexp(1.0, dl);
    if (!score_.resize(p.w, p.h) || !mask_.resize(p.w, p.h)) return;
    // Shi-Tomasi: the smaller eigenvalue of the gradient structure tensor over a 5x5 window.
    static constexpr int wr = 2;
    int W = p.w, H = p.h;
    for (long k = 0; k < long(W) * H; ++k) { score_.px[k] = 0; mask_.px[k] = 1; }
    {
        // Horizontal window sums of the gradient products per row, kept for the last 2 wr + 1
        // rows in a ring, then summed down the column.
        static constexpr int kRing = 2 * wr + 1;
        float sxx[kRing][1024], sxy[kRing][1024], syy[kRing][1024];
        // The detection level is under 640 wide unless the pyramid stopped early on an image of
        // extreme aspect (a short side under about 48 pixels, e.g. 4032 x 60; no camera format
        // is): nothing is detected then (stats: detected stays 0).
        if (W > 1024) return;
        auto rowSums = [&](int y, int slot) {
            float gxx[1024], gxy[1024], gyy[1024];
            const float *r = p.px + long(y) * W, *ru = r - W, *rd = r + W;
            for (int x = 0; x < W; ++x) {
                if (x == 0 || x == W - 1 || y == 0 || y == H - 1) { gxx[x] = gxy[x] = gyy[x] = 0; continue; }
                // Sobel, scaled to a central difference (it averages the noise down).
                float gx = 0.125f * ((ru[x + 1] - ru[x - 1]) + 2 * (r[x + 1] - r[x - 1]) + (rd[x + 1] - rd[x - 1]));
                float gy = 0.125f * ((rd[x - 1] - ru[x - 1]) + 2 * (rd[x] - ru[x]) + (rd[x + 1] - ru[x + 1]));
                gxx[x] = gx * gx; gxy[x] = gx * gy; gyy[x] = gy * gy;
            }
            for (int x = 0; x < W; ++x) {
                float a = 0, b = 0, c = 0;
                for (int d = -wr; d <= wr; ++d) {
                    int xx = x + d;
                    if (xx < 0 || xx >= W) continue;
                    a += gxx[xx]; b += gxy[xx]; c += gyy[xx];
                }
                sxx[slot][x] = a; sxy[slot][x] = b; syy[slot][x] = c;
            }
        };
        for (int y = 0; y < H; ++y) {
            if (y == 0) for (int d = 0; d <= wr && d < H; ++d) rowSums(d, d % kRing);
            int add = y + wr;
            if (y > 0 && add < H) rowSums(add, add % kRing);
            if (y < wr || y + wr >= H) continue;
            float *o = score_.px + long(y) * W;
            for (int x = wr; x + wr < W; ++x) {
                float a = 0, b = 0, c = 0;
                for (int d = -wr; d <= wr; ++d) { int s = (y + d) % kRing; a += sxx[s][x]; b += sxy[s][x]; c += syy[s][x]; }
                float half = 0.5f * (a - c);
                o[x] = 0.5f * (a + c) - std::sqrt(half * half + b * b);
            }
        }
    }
    // The threshold: a multiple of what noise alone gives. White noise of sigma s at level 0 is
    // s / 2^dl here; the scaled Sobel of it has variance 0.1875 s^2; 25 pixels in the window.
    double sd = stats_.noise_sigma / toL0;
    float thr = static_cast<float>(5.0 * 25.0 * 0.1875 * sd * sd);
    // And the patch the tracker will follow must stand out of the noise by enough that two
    // views of it still correlate well (see the photometric check in track()).
    double minContrast = 2.0 * stats_.noise_sigma;
    // Keep new features away from the border (the patch must fit) and from existing tracks.
    double cellW = w / dbl(cols), cellH = h / dbl(rows);
    double minDist = std::max(dbl(radius_ + 1), 0.3 * std::min(cellW, cellH)) / toL0;
    int md = std::max(1, static_cast<int>(std::ceil(minDist)));
    int border = static_cast<int>(std::ceil(dbl(radius_ + 3) / toL0)) + wr;
    auto stamp = [&](double x, double y) {
        int cx = static_cast<int>(x), cy = static_cast<int>(y);
        for (int yy = std::max(0, cy - md); yy <= std::min(H - 1, cy + md); ++yy)
            for (int xx = std::max(0, cx - md); xx <= std::min(W - 1, cx + md); ++xx) mask_.px[long(yy) * W + xx] = 0;
    };
    for (int i = 0; i < nt_; ++i) stamp(tracks_[i].x / toL0, tracks_[i].y / toL0);
    // Cells in a rotating order, so no corner of the image is always served first.
    int start = static_cast<int>(stats_.images % static_cast<int64_t>(ncell));
    for (int round = 0; round < cap && nt_ < target; ++round) {
        for (int k = 0; k < ncell && nt_ < target; ++k) {
            int c = (start + k) % ncell;
            if (counts[c] > round) continue;
            int cx = c % cols, cy = c / cols;
            // The pixels whose centres lie in the cell (as cellOf counts them).
            auto first = [&](double edge) { return static_cast<int>(std::ceil(edge / toL0 - 0.5)); };
            int x0 = std::max(border, first(dbl(cx) * cellW)), x1 = std::min(W - border, first(dbl(cx + 1) * cellW));
            int y0 = std::max(border, first(dbl(cy) * cellH)), y1 = std::min(H - border, first(dbl(cy + 1) * cellH));
            for (int attempt = 0; attempt < 3; ++attempt) {
                float best = thr;
                int bx = -1, by = -1;
                for (int y = y0; y < y1; ++y) {
                    const float *s = score_.px + long(y) * W;
                    const float *mk = mask_.px + long(y) * W;
                    for (int x = x0; x < x1; ++x) if (mk[x] > 0 && s[x] > best) { best = s[x]; bx = x; by = y; }
                }
                if (bx < 0) break;
                stamp(dbl(bx) + 0.5, dbl(by) + 0.5);
                Track t;
                t.x = (dbl(bx) + 0.5) * toL0;
                t.y = (dbl(by) + 0.5) * toL0;
                t.slot = takeSlot();
                if (t.slot < 0) break;
                Template &tp = refs_->t[t.slot];
                // An edge (gradient in one direction only) slides along itself: not a feature.
                if (!makeTemplate(cur_.level[0], t.x, t.y, radius_, &tp) || tp.stdev < minContrast || tp.cornerness < 0.1) { freeSlot(t.slot); continue; }
                t.id = nextId_++;
                t.age = 0;
                tracks_[nt_++] = t;
                ++counts[c];
                ++stats_.detected;
                break;
            }
        }
    }
}

}  // namespace ag
