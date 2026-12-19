// Cholesky for the small symmetric systems the core solves (up to 13 unknowns).
// SPDX-License-Identifier: AGPL-3.0-or-later
#pragma once
#include <cmath>

namespace ag {

// In-place Cholesky of a symmetric positive definite n x n (row-major): the lower triangle
// becomes L. False if the matrix is not positive definite.
inline bool cholesky(double *a, int n) {
    for (int j = 0; j < n; ++j) {
        double d = a[j * n + j];
        for (int k = 0; k < j; ++k) d -= a[j * n + k] * a[j * n + k];
        if (!(d > 1e-300) || !std::isfinite(d)) return false;
        d = std::sqrt(d);
        a[j * n + j] = d;
        for (int i = j + 1; i < n; ++i) {
            double s = a[i * n + j];
            for (int k = 0; k < j; ++k) s -= a[i * n + k] * a[j * n + k];
            a[i * n + j] = s / d;
        }
    }
    return true;
}

// Solves L L' x = b in place, with L from cholesky().
inline void cholSolve(const double *l, int n, double *x) {
    for (int i = 0; i < n; ++i) {
        double s = x[i];
        for (int k = 0; k < i; ++k) s -= l[i * n + k] * x[k];
        x[i] = s / l[i * n + i];
    }
    for (int i = n - 1; i >= 0; --i) {
        double s = x[i];
        for (int k = i + 1; k < n; ++k) s -= l[k * n + i] * x[k];
        x[i] = s / l[i * n + i];
    }
}

// Inverse of a symmetric positive definite n x n (n <= 16). a is destroyed. False if not SPD.
inline bool invertSpd(double *a, int n, double *inv) {
    if (n > 16 || !cholesky(a, n)) return false;
    for (int c = 0; c < n; ++c) {
        double col[16];
        for (int r = 0; r < n; ++r) col[r] = r == c ? 1.0 : 0.0;
        cholSolve(a, n, col);
        for (int r = 0; r < n; ++r) inv[r * n + c] = col[r];
    }
    return true;
}

}  // namespace ag
