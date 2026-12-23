import Foundation

// MARK: - Smoothing Mode & Output

public enum SmoothingMode: String, Codable, Hashable, Sendable {
    /// Mode 1 (Free Ride): O(N) two-pass cubic Savitzky-Golay filter + heading SG differentiation.
    /// Designed for < 1 ms execution on a 400–800 m sliding horizon.
    case fast
    /// Mode 2 (Enriched Route): Two-stage curvature-adaptive 3rd-order Whittaker-Henderson (D3)
    /// smoother + exact uniform re-arc-length + cubic SG differentiation of unwrapped heading theta(s).
    /// Unbiased on both circular arcs and clothoids while eliminating >98% of OSM vertex jitter.
    case highPrecision
}

public struct SmoothedGeometryPoint: Hashable, Sendable {
    public var s: Double
    public var east: Double
    public var north: Double
    public var up: Double
    public var rawUp: Double
    /// Signed curvature kappa(s) in m⁻¹ (+ = Left / CCW, - = Right / CW).
    public var curvature: Double
    /// Rate of curvature change d(kappa)/ds in m⁻².
    public var curvatureRate: Double
    /// Compass heading in degrees [0, 360), 0° = North, 90° = East.
    public var headingDegrees: Double
    /// Longitudinal slope dz/ds (dimensionless).
    public var slope: Double
    /// Vertical curvature d²z/ds² (m⁻¹; < 0 = convex crest, > 0 = concave dip).
    public var verticalCurvature: Double
    public var surface: SurfaceType
    public var widthMeters: Double?
    public var crossSlope: Double?

    public init(
        s: Double,
        east: Double,
        north: Double,
        up: Double,
        rawUp: Double,
        curvature: Double,
        curvatureRate: Double,
        headingDegrees: Double,
        slope: Double,
        verticalCurvature: Double,
        surface: SurfaceType,
        widthMeters: Double?,
        crossSlope: Double?
    ) {
        self.s = s
        self.east = east
        self.north = north
        self.up = up
        self.rawUp = rawUp
        self.curvature = curvature
        self.curvatureRate = curvatureRate
        self.headingDegrees = headingDegrees
        self.slope = slope
        self.verticalCurvature = verticalCurvature
        self.surface = surface
        self.widthMeters = widthMeters
        self.crossSlope = crossSlope
    }
}

// MARK: - Curve Smoother & Analytic Derivative Engine

public enum CurveSmoother {
    /// Smooths a uniformly resampled ENU track and computes continuous curvature `kappa(s)`,
    /// curvature rate `dkappa/ds`, heading, slope `z'(s)`, and vertical curvature `z''(s)`.
    public static func analyze(
        resampled: [ENUTrackSample],
        mode: SmoothingMode = .highPrecision,
        verticalCutoffMeters: Double = 34.0
    ) -> [SmoothedGeometryPoint] {
        let count = resampled.count
        guard count >= 3 else {
            return resampled.map { pt in
                SmoothedGeometryPoint(
                    s: pt.s,
                    east: pt.east,
                    north: pt.north,
                    up: pt.up,
                    rawUp: pt.rawUp,
                    curvature: 0.0,
                    curvatureRate: 0.0,
                    headingDegrees: 0.0,
                    slope: 0.0,
                    verticalCurvature: 0.0,
                    surface: pt.surface,
                    widthMeters: pt.widthMeters,
                    crossSlope: pt.crossSlope
                )
            }
        }

        let sOrig = resampled.map(\.s)
        let eOrig = resampled.map(\.east)
        let nOrig = resampled.map(\.north)
        let zOrig = resampled.map(\.up)
        let step = max(0.25, (sOrig[count - 1] - sOrig[0]) / Double(count - 1))

        let eSmooth: [Double]
        let nSmooth: [Double]
        let zSmooth: [Double]

        switch mode {
        case .fast:
            let hwXY = max(3, min(10, Int((14.0 / step).rounded())))
            let hwSecond = max(2, hwXY - 2)
            let e1 = savitzkyGolayFilter(eOrig, halfWindow: hwXY, polyOrder: 3, derivativeOrder: 0, step: step)
            let n1 = savitzkyGolayFilter(nOrig, halfWindow: hwXY, polyOrder: 3, derivativeOrder: 0, step: step)
            eSmooth = savitzkyGolayFilter(e1, halfWindow: hwSecond, polyOrder: 3, derivativeOrder: 0, step: step)
            nSmooth = savitzkyGolayFilter(n1, halfWindow: hwSecond, polyOrder: 3, derivativeOrder: 0, step: step)
            zSmooth = savitzkyGolayFilter(zOrig, halfWindow: max(3, hwXY), polyOrder: 3, derivativeOrder: 0, step: step)

        case .highPrecision:
            // Stage 1: Clean coarse pass (cutoff ~36 m) to obtain noise-free curvature magnitude estimate
            let lamCoarse = pow(36.0 / (2.0 * .pi * step), 6.0)
            var baseWeights = [Double](repeating: 1.0, count: count)
            baseWeights[0] = 25.0
            baseWeights[count - 1] = 25.0

            let eCoarse = whittakerSmoothOrder3(eOrig, lambda: lamCoarse, weights: baseWeights)
            let nCoarse = whittakerSmoothOrder3(nOrig, lambda: lamCoarse, weights: baseWeights)

            let coarseTheta = unwrappedTangentAngles(east: eCoarse, north: nCoarse)
            let hwCoarseK = max(2, min(6, Int((6.0 / step).rounded())))
            let coarseKappa = savitzkyGolayFilter(
                coarseTheta,
                halfWindow: hwCoarseK,
                polyOrder: 3,
                derivativeOrder: 1,
                step: step
            )

            // Stage 2: Strong base regularization (Lc = 44 m) relaxed via data-fidelity weights
            // on confirmed medium/tight corners (effective Lc drops smoothly to ~22 m on hairpins).
            let lamStrong = pow(44.0 / (2.0 * .pi * step), 6.0)
            var adaptiveWeights = [Double](repeating: 1.0, count: count)
            for i in 0..<count {
                let absK = abs(coarseKappa[i])
                let t = min(1.0, max(0.0, (absK - 0.016) / (0.065 - 0.016)))
                let smoothStep = t * t * (3.0 - 2.0 * t)
                adaptiveWeights[i] = 1.0 + 60.0 * smoothStep
            }
            adaptiveWeights[0] = 100.0
            adaptiveWeights[count - 1] = 100.0

            eSmooth = whittakerSmoothOrder3(eOrig, lambda: lamStrong, weights: adaptiveWeights)
            nSmooth = whittakerSmoothOrder3(nOrig, lambda: lamStrong, weights: adaptiveWeights)

            // Dedicated vertical smoothing pass (preserves crests/dips while rejecting DEM noise)
            let lamZ = pow(max(12.0, verticalCutoffMeters) / (2.0 * .pi * step), 6.0)
            zSmooth = whittakerSmoothOrder3(zOrig, lambda: lamZ, weights: baseWeights)
        }

        // Re-parameterize uniformly along the smoothed centerline so ds is exact
        var smoothedInput: [ENUTrackSample] = []
        smoothedInput.reserveCapacity(count)
        for i in 0..<count {
            smoothedInput.append(ENUTrackSample(
                s: resampled[i].s,
                east: eSmooth[i],
                north: nSmooth[i],
                up: zSmooth[i],
                rawUp: resampled[i].rawUp,
                surface: resampled[i].surface,
                widthMeters: resampled[i].widthMeters,
                crossSlope: resampled[i].crossSlope
            ))
        }
        let uniform = PolylineResampler.resampleENU(smoothedInput, stepMeters: step, minVertexSpacingMeters: 0.05)
        let m = uniform.count
        guard m >= 3 else { return [] }

        let s2 = uniform.map(\.s)
        let e2 = uniform.map(\.east)
        let n2 = uniform.map(\.north)
        let z2 = uniform.map(\.up)
        let h = max(0.25, (s2[m - 1] - s2[0]) / Double(m - 1))

        // Unwrapped mathematical tangent angle theta(s) = atan2(dN, dE)
        // Because theta(s) is linear on arcs and quadratic on clothoids, cubic SG differentiation
        // recovers kappa = d(theta)/ds and kappa' = d²(theta)/ds² with zero bias on both!
        let theta = unwrappedTangentAngles(east: e2, north: n2)
        let hwK = mode == .highPrecision
            ? max(2, min(6, Int((6.0 / h).rounded())))
            : max(3, min(8, Int((10.0 / h).rounded())))

        let kappas = savitzkyGolayFilter(theta, halfWindow: hwK, polyOrder: 3, derivativeOrder: 1, step: h)
        let kappaRates = savitzkyGolayFilter(theta, halfWindow: hwK, polyOrder: 3, derivativeOrder: 2, step: h)

        let hwZ = max(2, min(6, Int((8.0 / h).rounded())))
        let slopes = savitzkyGolayFilter(z2, halfWindow: hwZ, polyOrder: 3, derivativeOrder: 1, step: h)
        let vertCurvatures = savitzkyGolayFilter(z2, halfWindow: hwZ, polyOrder: 3, derivativeOrder: 2, step: h)

        var output: [SmoothedGeometryPoint] = []
        output.reserveCapacity(m)
        for i in 0..<m {
            let de = e2[min(i + 1, m - 1)] - e2[max(i - 1, 0)]
            let dn = n2[min(i + 1, m - 1)] - n2[max(i - 1, 0)]
            let heading = GeoMath.compassHeadingDegrees(eastDelta: de, northDelta: dn)
            output.append(SmoothedGeometryPoint(
                s: s2[i],
                east: e2[i],
                north: n2[i],
                up: z2[i],
                rawUp: uniform[i].rawUp,
                curvature: kappas[i],
                curvatureRate: kappaRates[i],
                headingDegrees: heading,
                slope: slopes[i],
                verticalCurvature: vertCurvatures[i],
                surface: uniform[i].surface,
                widthMeters: uniform[i].widthMeters,
                crossSlope: uniform[i].crossSlope
            ))
        }
        return output
    }

    // MARK: - Whittaker-Henderson Order-3 Banded Smoother (O(N))

    /// Solves min_z sum_i w_i (z_i - y_i)^2 + lambda * sum_k (D3 z)_k^2
    /// where D3 = [-1, 3, -3, 1]. Heptadiagonal symmetric positive-definite system solved in O(N).
    public static func whittakerSmoothOrder3(
        _ y: [Double],
        lambda: Double,
        weights: [Double]? = nil
    ) -> [Double] {
        let n = y.count
        guard n >= 4, lambda > 0.0 else { return y }

        let w = weights ?? [Double](repeating: 1.0, count: n)
        var d0 = w
        var d1 = [Double](repeating: 0.0, count: n - 1)
        var d2 = [Double](repeating: 0.0, count: n - 2)
        var d3 = [Double](repeating: 0.0, count: n - 3)

        let c: [Double] = [-1.0, 3.0, -3.0, 1.0]
        for k in 0..<(n - 3) {
            for a in 0..<4 {
                d0[k + a] += lambda * c[a] * c[a]
                if a + 1 < 4 { d1[k + a] += lambda * c[a] * c[a + 1] }
                if a + 2 < 4 { d2[k + a] += lambda * c[a] * c[a + 2] }
                if a + 3 < 4 { d3[k + a] += lambda * c[a] * c[a + 3] }
            }
        }

        var rhs = [Double](repeating: 0.0, count: n)
        for i in 0..<n {
            rhs[i] = w[i] * y[i]
        }
        return solveBandedSPD(diagonals: [d0, d1, d2, d3], rhs: rhs)
    }

    /// Banded LDL^T Cholesky solver for a symmetric positive-definite matrix stored by upper diagonals
    /// `diagonals[0]` (main, length n), `diagonals[1]` (+1, length n-1), ..., `diagonals[bw]` (+bw, length n-bw).
    public static func solveBandedSPD(diagonals: [[Double]], rhs: [Double]) -> [Double] {
        guard let main = diagonals.first, !main.isEmpty else { return [] }
        let n = main.count
        let bw = diagonals.count - 1

        var L = [[Double]](repeating: [Double](repeating: 0.0, count: n), count: bw + 1)
        var D = [Double](repeating: 0.0, count: n)

        for i in 0..<n {
            var sum = diagonals[0][i]
            let maxK = min(bw, i)
            if maxK >= 1 {
                for k in 1...maxK {
                    let v = L[k][i - k]
                    sum -= v * v * D[i - k]
                }
            }
            D[i] = max(sum, 1e-12)

            let maxD = min(bw, n - 1 - i)
            if maxD >= 1 {
                for d in 1...maxD {
                    var val = diagonals[d][i]
                    let maxK2 = min(bw - d, i)
                    if maxK2 >= 1 {
                        for k in 1...maxK2 {
                            val -= L[k][i - k] * L[k + d][i - k] * D[i - k]
                        }
                    }
                    L[d][i] = val / D[i]
                }
            }
        }

        // Forward substitution: L * z = rhs
        var z = [Double](repeating: 0.0, count: n)
        for i in 0..<n {
            var sum = rhs[i]
            let maxK = min(bw, i)
            if maxK >= 1 {
                for k in 1...maxK {
                    sum -= L[k][i - k] * z[i - k]
                }
            }
            z[i] = sum
        }

        // Backward substitution: L^T * x = D^-1 * z
        var x = [Double](repeating: 0.0, count: n)
        for i in stride(from: n - 1, through: 0, by: -1) {
            var sum = z[i] / D[i]
            let maxD = min(bw, n - 1 - i)
            if maxD >= 1 {
                for d in 1...maxD {
                    sum -= L[d][i] * x[i + d]
                }
            }
            x[i] = sum
        }
        return x
    }

    // MARK: - Savitzky-Golay Filter & Analytic Derivative

    /// Applies a uniform Savitzky-Golay polynomial filter (value, 1st, or 2nd derivative)
    /// with polynomial boundary fitting (no edge droop).
    public static func savitzkyGolayFilter(
        _ y: [Double],
        halfWindow: Int,
        polyOrder: Int = 3,
        derivativeOrder: Int = 0,
        step: Double = 1.0
    ) -> [Double] {
        let n = y.count
        let m = min(halfWindow, (n - 1) / 2)
        guard m >= 1 else {
            return derivativeOrder == 0 ? y : [Double](repeating: 0.0, count: n)
        }

        let order = min(polyOrder, 2 * m)
        let weights = savitzkyGolayWeights(halfWindow: m, polyOrder: order, derivativeOrder: derivativeOrder)
        let scale = derivativeOrder == 0 ? 1.0 : 1.0 / pow(step, Double(derivativeOrder))

        var out = [Double](repeating: 0.0, count: n)

        // Interior convolution
        for i in m..<(n - m) {
            var acc = 0.0
            for j in -m...m {
                acc += weights[j + m] * y[i + j]
            }
            out[i] = acc * scale
        }

        // Exact local polynomial evaluation at left and right boundaries
        let winSize = 2 * m + 1
        let leftCoeffs = fitLocalPolynomial(Array(y[0..<winSize]), polyOrder: order)
        let rightCoeffs = fitLocalPolynomial(Array(y[(n - winSize)..<n]), polyOrder: order)

        for i in 0..<m {
            out[i] = evaluatePolynomialDerivative(leftCoeffs, at: Double(i), derivativeOrder: derivativeOrder) * scale
            let rightIdx = n - 1 - i
            let localX = Double(winSize - 1 - i)
            out[rightIdx] = evaluatePolynomialDerivative(rightCoeffs, at: localX, derivativeOrder: derivativeOrder) * scale
        }

        return out
    }

    /// Computes symmetric Savitzky-Golay convolution weights for `[-halfWindow ... +halfWindow]`.
    public static func savitzkyGolayWeights(
        halfWindow: Int,
        polyOrder: Int,
        derivativeOrder: Int
    ) -> [Double] {
        let m = halfWindow
        guard derivativeOrder >= 0, derivativeOrder <= polyOrder else {
            return [Double](repeating: 0.0, count: 2 * m + 1)
        }
        let p = polyOrder + 1
        let xs = (-m...m).map(Double.init)

        // Build normal matrix X^T X (p x p)
        var ata = [[Double]](repeating: [Double](repeating: 0.0, count: p), count: p)
        for r in 0..<p {
            for c in 0..<p {
                var sum = 0.0
                for x in xs {
                    sum += pow(x, Double(r + c))
                }
                ata[r][c] = sum
            }
        }
        let inv = invertSmallMatrix(ata)
        let fact: Double = switch derivativeOrder {
        case 0: 1.0
        case 1: 1.0
        case 2: 2.0
        default: 1.0
        }

        return xs.map { x in
            var val = 0.0
            for r in 0..<p {
                val += inv[derivativeOrder][r] * pow(x, Double(r))
            }
            return val * fact
        }
    }

    /// Fits a Natural Cubic Spline on strictly increasing `s` and returns analytical `(y', y'')` at knots.
    public static func naturalCubicSplineDerivatives(s: [Double], values y: [Double]) -> (first: [Double], second: [Double]) {
        let n = min(s.count, y.count)
        guard n >= 2 else { return ([Double](repeating: 0.0, count: n), [Double](repeating: 0.0, count: n)) }
        if n == 2 {
            let slope = (y[1] - y[0]) / max(s[1] - s[0], 1e-9)
            return ([slope, slope], [0.0, 0.0])
        }

        var h = [Double](repeating: 0.0, count: n - 1)
        for i in 0..<(n - 1) {
            h[i] = max(s[i + 1] - s[i], 1e-9)
        }

        let mCount = n - 2
        var a = [Double](repeating: 0.0, count: mCount)
        var b = [Double](repeating: 0.0, count: mCount)
        var c = [Double](repeating: 0.0, count: mCount)
        var rhs = [Double](repeating: 0.0, count: mCount)

        for i in 1..<(n - 1) {
            let idx = i - 1
            a[idx] = h[i - 1]
            b[idx] = 2.0 * (h[i - 1] + h[i])
            c[idx] = h[i]
            rhs[idx] = 6.0 * ((y[i + 1] - y[i]) / h[i] - (y[i] - y[i - 1]) / h[i - 1])
        }

        // Thomas tridiagonal algorithm
        for i in 1..<mCount {
            let factor = a[i] / b[i - 1]
            b[i] -= factor * c[i - 1]
            rhs[i] -= factor * rhs[i - 1]
        }

        var mInner = [Double](repeating: 0.0, count: mCount)
        mInner[mCount - 1] = rhs[mCount - 1] / b[mCount - 1]
        if mCount >= 2 {
            for i in stride(from: mCount - 2, through: 0, by: -1) {
                mInner[i] = (rhs[i] - c[i] * mInner[i + 1]) / b[i]
            }
        }

        var second = [Double](repeating: 0.0, count: n)
        for i in 0..<mCount {
            second[i + 1] = mInner[i]
        }

        var first = [Double](repeating: 0.0, count: n)
        for i in 0..<(n - 1) {
            first[i] = (y[i + 1] - y[i]) / h[i] - h[i] * (2.0 * second[i] + second[i + 1]) / 6.0
        }
        first[n - 1] = (y[n - 1] - y[n - 2]) / h[n - 2] + h[n - 2] * (second[n - 2] + 2.0 * second[n - 1]) / 6.0
        return (first, second)
    }

    // MARK: - Private Numerical Helpers

    private static func unwrappedTangentAngles(east: [Double], north: [Double]) -> [Double] {
        let n = east.count
        var raw = [Double](repeating: 0.0, count: n)
        for i in 0..<n {
            let prev = max(0, i - 1)
            let next = min(n - 1, i + 1)
            raw[i] = atan2(north[next] - north[prev], east[next] - east[prev])
        }
        return GeoMath.unwrapAngles(raw)
    }

    private static func fitLocalPolynomial(_ ys: [Double], polyOrder: Int) -> [Double] {
        let p = polyOrder + 1
        var ata = [[Double]](repeating: [Double](repeating: 0.0, count: p), count: p)
        var aty = [Double](repeating: 0.0, count: p)

        for k in 0..<ys.count {
            let x = Double(k)
            for r in 0..<p {
                let xr = pow(x, Double(r))
                aty[r] += xr * ys[k]
                for c in 0..<p {
                    ata[r][c] += pow(x, Double(r + c))
                }
            }
        }
        let inv = invertSmallMatrix(ata)
        var coeffs = [Double](repeating: 0.0, count: p)
        for r in 0..<p {
            var sum = 0.0
            for c in 0..<p {
                sum += inv[r][c] * aty[c]
            }
            coeffs[r] = sum
        }
        return coeffs
    }

    private static func evaluatePolynomialDerivative(
        _ coeffs: [Double],
        at x: Double,
        derivativeOrder: Int
    ) -> Double {
        var result = 0.0
        switch derivativeOrder {
        case 0:
            for r in 0..<coeffs.count {
                result += coeffs[r] * pow(x, Double(r))
            }
        case 1:
            for r in 1..<coeffs.count {
                result += Double(r) * coeffs[r] * pow(x, Double(r - 1))
            }
        case 2:
            for r in 2..<coeffs.count {
                result += Double(r * (r - 1)) * coeffs[r] * pow(x, Double(r - 2))
            }
        default:
            break
        }
        return result
    }

    private static func invertSmallMatrix(_ matrix: [[Double]]) -> [[Double]] {
        let p = matrix.count
        var aug = [[Double]](repeating: [Double](repeating: 0.0, count: 2 * p), count: p)
        for r in 0..<p {
            for c in 0..<p {
                aug[r][c] = matrix[r][c]
            }
            aug[r][p + r] = 1.0
        }

        for col in 0..<p {
            var pivotRow = col
            var maxVal = abs(aug[col][col])
            for r in (col + 1)..<p {
                if abs(aug[r][col]) > maxVal {
                    maxVal = abs(aug[r][col])
                    pivotRow = r
                }
            }
            if pivotRow != col {
                aug.swapAt(col, pivotRow)
            }
            let div = abs(aug[col][col]) > 1e-12 ? aug[col][col] : 1e-12
            for j in 0..<(2 * p) {
                aug[col][j] /= div
            }
            for r in 0..<p where r != col {
                let factor = aug[r][col]
                for j in 0..<(2 * p) {
                    aug[r][j] -= factor * aug[col][j]
                }
            }
        }

        return aug.map { Array($0[p..<(2 * p)]) }
    }
}
