// Robust relative rotation between two views from bearing pairs, with the head's translation
// as a nuisance. Model, for a pair (b in the reference view, f in the current view):
//     b  is parallel to  R f + rho * tau
// where tau is the translation between the views divided by the mean scene depth and rho is
// that point's (mean depth / depth), unknown. Across the epipolar line a pair constrains the
// rotation with the full bearing precision whatever its depth; along the line it is trusted
// only as far as the depth spread allows. So with no translation this is a pure rotation fit,
// and with translation it tends to the epipolar constraint, with no switch between the two.
// Moving points (hands) are handled by a Cauchy kernel on a robust scale taken from the
// residuals themselves, so no pixel-noise constant is assumed.
// SPDX-License-Identifier: AGPL-3.0-or-later
#pragma once
#include <cstdint>

#include "math.hpp"

namespace ag {

constexpr int kMaxPairs = 256;
constexpr uint8_t kPairDoubtful = 0, kPairInlier = 1, kPairOutlier = 2;

struct RelativeRotation {
    bool ok = false;
    Vec3 delta;                // the rotation found is exp(delta) * R0
    Vec3 tau;                  // translation over mean depth, reference frame
    double cov[9] = {0, 0, 0, 0, 0, 0, 0, 0, 0};  // of delta, rad^2; translation marginalised
    double scale = 0;          // robust bearing residual, rad (one sigma)
    int inliers = 0;
};

// b[i]: unit bearings in the reference view. g[i]: the current view's unit bearings already
// rotated into the reference view by the predicted rotation R0; rotated further in place by the
// correction found. flags (optional, n entries) receives kPair* per pair. n in [6, kMaxPairs].
RelativeRotation solveRelativeRotation(const Vec3 *b, Vec3 *g, int n, uint8_t *flags);

}  // namespace ag
