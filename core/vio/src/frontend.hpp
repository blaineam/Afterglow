// The image front-end: 8-bit luma in, feature tracks out (the same ag_feature lists the filters
// already consume from ag_push_features).
//
// Per image:
//   0. The image is box-reduced first by the power of two the budget controller asks for (1
//      unless the measured frame cost says the full image does not fit). A change of that
//      reduction carries the tracks over: the previous pyramid is shifted a level (and its
//      finest level resampled when the image grows), so no track is lost to it.
//   1. A pyramid of 2x2 box reductions (float). Pixel convention as in ag_vio.h (origin at the
//      corner of the top-left pixel), so a position halves exactly from one level to the next.
//   2. Image noise, measured on this image (the lower quartile of the absolute response of a
//      mask that cancels smooth structure, on a sparse grid, so texture hardly moves it). Every
//      photometric threshold below is a multiple of it; nothing is an absolute grey level.
//   3. Tracking. Each track's next position is predicted by rotating its bearing by the gyro's
//      rotation between the two capture times (through the camera model), so a fast turn does
//      not have to be found by the image search. Then pyramidal Lucas-Kanade, inverse
//      compositional, translation only, on patches normalised to zero mean and unit variance
//      (a change of exposure or gain between images is not a residual). A track must come back
//      to where it started when tracked backwards (within the larger of a share of the image and
//      three sigmas of its own position noise), and its patch must still correlate as well as
//      its contrast against the noise allows. Against drift, the result is then refined on the
//      patch as it was when the track began, for as long as that still matches.
//   4. Geometry. The gyro's rotation is first corrected from the tracks themselves (the robust
//      relative rotation the rotation filter uses; the time offset and gyro bias may still be
//      far off at start). Then two-point RANSAC for the translation direction given that
//      rotation (with the gyro's own rotation as a second candidate, and rotation alone kept
//      unless a translation explains clearly more), with an inlier threshold taken from the
//      residuals: wrong matches and things that move on their own (hands) go.
//   5. Detection where tracks are missing: Shi-Tomasi minimum eigenvalue (Sobel gradients) on a
//      grid with a cap per cell, on the finest pyramid level under 640 pixels wide, above a
//      multiple of the noise floor, away from existing tracks; a candidate whose patch is an
//      edge or too faint against the noise is passed over.
//
// Sizes: the window half-size, the number of levels, the grid and every distance scale with
// the image (relative to its width), so a 320 or a 1280 pixel image behave alike; the feature
// count, and under pressure one level and one window step, follow the budget controller.
// Nothing here knows a frame rate or a device. Memory is allocated when the image size changes
// (no exceptions: a failed allocation makes the image refused), never per image otherwise.
// SPDX-License-Identifier: AGPL-3.0-or-later
#pragma once
#include <cstdint>

#include "ag_vio.h"
#include "math.hpp"

namespace ag {

// A float plane owned by the front-end.
class Plane {
public:
    Plane() = default;
    Plane(const Plane &) = delete;
    Plane &operator=(const Plane &) = delete;
    ~Plane();
    bool resize(int w, int h);   // false if memory could not be had
    void swap(Plane &o);
    int w = 0, h = 0;
    float *px = nullptr;
private:
    long cap_ = 0;
};

struct Pyramid {
    static constexpr int kMaxLevels = 7;
    Plane level[kMaxLevels];
    int levels = 0;
    void swap(Pyramid &o);
};

struct RefTemplates;   // the reference patch of each track (frontend.cpp)

// What the front-end needs from the tracker's current estimates for one image.
struct FrontEndInput {
    const uint8_t *luma = nullptr;
    int width = 0, height = 0, stride = 0;
    ag_camera camera;            // the tracker's current lens, in the configured camera's pixels
    Quat rotation;               // camera(this image) from camera(previous image), from the gyro
    bool haveRotation = false;
    int targetFeatures = 0;      // from the budget controller
    int pressure = 0;            // 0 none, 1 features at the floor, 2 updates being skipped
    int reduction = 1;           // power of two: the image is box-reduced by it first (the budget's choice)
};

class FrontEnd {
public:
    static constexpr int kMaxTracks = 320;

    FrontEnd() = default;
    FrontEnd(const FrontEnd &) = delete;
    FrontEnd &operator=(const FrontEnd &) = delete;
    ~FrontEnd();
    void reset();
    // Processes one image; false if the image is refused (bad size, no memory). The tracks are
    // then out() / count().
    bool process(const FrontEndInput &in);
    int count() const { return n_; }
    const ag_feature *out() const { return out_; }
    const ag_frontend_stats &stats() const { return stats_; }

    // Exposed for the tests through the C ABI only indirectly; the pieces are plain functions.
    struct Track {
        int64_t id = 0;
        double x = 0, y = 0;     // image pixels
        int age = 0;             // images followed
        int slot = -1;           // its reference patch
    };

private:
    bool buildPyramid(const FrontEndInput &in);
    // The working image changed size by exactly a factor of two (the budget's reduction): the
    // previous pyramid and the tracks are carried over to the new size. False otherwise.
    bool rescaleTo(int newW, int newH);
    bool rescalePrevious(int newW, int newH);
    double measureNoise() const;
    void track(const FrontEndInput &in);
    void geometry(const FrontEndInput &in, const double *x0, const double *y0);
    void detect(const FrontEndInput &in);
    void toCamera(const FrontEndInput &in, double x, double y, double *u, double *v) const;
    void toImage(const FrontEndInput &in, double u, double v, double *x, double *y) const;
    int takeSlot();
    void freeSlot(int slot);

    Pyramid cur_, prev_;
    Plane score_;                // detection scores (detection level)
    Plane mask_;                 // 1 where a new feature may go (detection level)
    bool havePrev_ = false;
    int prevW_ = 0, prevH_ = 0;
    Track tracks_[kMaxTracks];
    int nt_ = 0;
    int64_t nextId_ = 1;
    ag_feature out_[kMaxTracks];
    int n_ = 0;
    ag_frontend_stats stats_ = ag_frontend_stats();
    uint64_t rng_ = 0x9E3779B97F4A7C15ull;
    double noise_ = 0;
    int levels_ = 1, radius_ = 4, reduction_ = 1;
    RefTemplates *refs_ = nullptr;   // allocated with the first image
};

// Pieces exposed for the unit tests (Tests/FrontEndProbe, a host-only shim; not in the ABI).
//
// Pyramidal Lucas-Kanade of one point. prev/cur: pyramids; (x0, y0) in prev at level 0; (*x, *y)
// in: the prediction in cur, out: the result. Returns the normalised correlation (-1..1) of the
// final level-0 patches, or a value below -1 when tracking failed. *contrast (optional): the
// standard deviation of the level-0 template, grey levels; *spread (optional): the position's
// standard deviation, pixels, per grey level of image noise (from the template's Hessian).
double trackPoint(const Pyramid &prev, const Pyramid &cur, int levels, int radius, double x0, double y0, double *x, double *y,
                  double *contrast = nullptr, double *spread = nullptr);

// Two-point RANSAC for the translation direction, given rotation-compensated bearings: b[k] in
// the previous view, g[k] the current one rotated into it. ok[k]: usable. The no-translation
// hypothesis is tried too, and wins unless a translation has clearly more inliers. Inlier threshold: thr0 (radians) for the search, then 4 robust sigmas
// of the best hypothesis' residuals clamped to [thrMin, thrMax], returned in *threshold.
// inlier[k] is set; returns the inlier count. n at most FrontEnd::kMaxTracks.
int translationRansac(const Vec3 *b, const Vec3 *g, const bool *ok, int n, double thr0, double thrMin, double thrMax, uint64_t *rng,
                      uint8_t *inlier, double *threshold);

// Builds a pyramid (levels >= 1) of an 8-bit image, its level 0 the image box-reduced by
// `reduction` (1: the image itself; the size is width / reduction, rounded down); false when
// memory could not be had.
bool buildPyramid(const uint8_t *luma, int width, int height, int stride, int levels, Pyramid *out, int reduction = 1);

}  // namespace ag
