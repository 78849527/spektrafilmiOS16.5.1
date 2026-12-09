import Foundation

/// Exact source-supported output RGB ACES RGC v1.3 scalar formulation
/// and original colour-science XYZ-to-linear-sRGB viewing transforms.
/// Spektrafilm's source DEFAULT gamut algorithm is CAM16-UCS, which is
/// not silently substituted by ACES RGC in this optional experiment.
enum OriginalScannerMath {

    /// The original ScanningStage calls colour.XYZ_to_RGB(..., illuminant=
    /// viewing_illuminant_xy, apply_cctf_encoding=False). Build-time
    /// colour-science generates the full transform for D50 and K75P.
    static func linearSRGB(xyz: [Double], viewing: String) -> [Double] {
        guard xyz.count == 3,
              let m = GeneratedScannerReference.transformsXYZToLinearSRGB[viewing],
              m.count == 9 else { return [0,0,0] }
        return (0..<3).map { target in
            (0..<3).reduce(0.0) { sum, channel in
                sum + xyz[channel] * m[channel*3+target]
            }
        }
    }

    /// Source gamut_compression.reinhard_knee(d, threshold=0, limit=1,
    /// power=6) and compress_rgb_aces_rgc. This matches the ACES option,
    /// not the upstream default CAM16-UCS perceptual gamut compression.
    static func compressACESRGC(_ rgb: [Double]) -> [Double] {
        guard rgb.count == 3 else { return rgb }
        let achromatic = rgb.max() ?? 0
        if !achromatic.isFinite || achromatic <= 1e-12 { return rgb }
        return rgb.map { channel in
            let distance = (achromatic-channel)/achromatic
            if distance <= 0 { return channel }
            let amount = distance/pow(1+pow(distance,6),1.0/6.0)
            return achromatic*(1-amount)
        }
    }

    /// Original ColorReferenceService.black_white_xyz_correction:
    /// y' = clip((white_target-black_target)/(Yw-Yb) * y +
    ///            black_target - slope*Yb, 0,1)
    /// XYZ scaled by y'/(y+1e-10) to preserve chromaticities.
    ///
    /// Reference endpoint densities for this port are calculated from
    /// film / print H-D limits. Unlike original printing exposure-aware
    /// references, this is currently an ENDPOINT approximation.
    static func correctBlackWhiteXYZ(
        _ xyz: [Double], yBlack: Double, yWhite: Double,
        encodedBlack: Double = 0.01, encodedWhite: Double = 0.98
    ) -> [Double] {
        guard xyz.count == 3, yBlack.isFinite, yWhite.isFinite,
              yWhite > yBlack + 1e-10 else { return xyz }
        let targetBlack = decodeSRGB(encodedBlack)
        let targetWhite = decodeSRGB(encodedWhite)
        let slope = (targetWhite-targetBlack)/(yWhite-yBlack+1e-10)
        let intercept = targetBlack-slope*yBlack
        let newY = max(0, min(1, slope*xyz[1]+intercept))
        let multiplier = newY/(xyz[1]+1e-10)
        return xyz.map { $0*multiplier }
    }

    /// Exact original ScanningStage._apply_cctf_encoding:
    /// colour.RGB_to_RGB(rgb, sRGB, sRGB, decoding=False, encoding=True).
    /// Colour-science's 3x3 roundtrip is NOT identity at Float64;
    /// it must precede the sRGB transfer curve. Never silently replace
    /// this with three independent encodeSRGB() calls in source mode.
    static func sourceCCTFEncoding(_ linear:[Double]) -> [Double] {
        precondition(linear.count==3)
        let matrix=GeneratedScannerReference.sourceLinearIdentityRGBMatrix
        precondition(matrix.count==9)
        let converted=(0..<3).map { out in
            (0..<3).reduce(0.0) { value,input in
                value+linear[input]*matrix[input*3+out]
            }
        }
        return converted.map { encodeSRGB($0) }
    }

    static func decodeSRGB(_ x: Double) -> Double {
        x <= 0.04045 ? x/12.92 : pow((x+0.055)/1.055,2.4)
    }

    static func encodeSRGB(_ x: Double) -> Double {
        x <= 0.0031308 ? 12.92*x : 1.055*pow(x,1.0/2.4)-0.055
    }

    // MARK: - Zero-allocation SIMD3<Double> lanes (bit-exact with [Double] paths)

    @inline(__always)
    static func linearSRGBLanes(xyz: SIMD3<Double>, viewing: String) -> SIMD3<Double> {
        guard let m = GeneratedScannerReference.transformsXYZToLinearSRGB[viewing],
              m.count == 9 else { return SIMD3<Double>(repeating: 0.0) }
        let r = ((0.0 + xyz[0] * m[0]) + xyz[1] * m[3]) + xyz[2] * m[6]
        let g = ((0.0 + xyz[0] * m[1]) + xyz[1] * m[4]) + xyz[2] * m[7]
        let b = ((0.0 + xyz[0] * m[2]) + xyz[1] * m[5]) + xyz[2] * m[8]
        return SIMD3<Double>(r, g, b)
    }

    @inline(__always)
    static func compressACESRGCLanes(_ rgb: SIMD3<Double>) -> SIMD3<Double> {
        let achromatic = max(rgb[0], max(rgb[1], rgb[2]))
        if !achromatic.isFinite || achromatic <= 1e-12 { return rgb }
        @inline(__always)
        func compressChannel(_ channel: Double) -> Double {
            let distance = (achromatic - channel) / achromatic
            if distance <= 0 { return channel }
            let amount = distance / pow(1 + pow(distance, 6), 1.0 / 6.0)
            return achromatic * (1 - amount)
        }
        return SIMD3<Double>(
            compressChannel(rgb[0]),
            compressChannel(rgb[1]),
            compressChannel(rgb[2])
        )
    }

    @inline(__always)
    static func correctBlackWhiteXYZLanes(
        _ xyz: SIMD3<Double>, yBlack: Double, yWhite: Double,
        encodedBlack: Double = 0.01, encodedWhite: Double = 0.98
    ) -> SIMD3<Double> {
        guard yBlack.isFinite, yWhite.isFinite,
              yWhite > yBlack + 1e-10 else { return xyz }
        let targetBlack = decodeSRGB(encodedBlack)
        let targetWhite = decodeSRGB(encodedWhite)
        let slope = (targetWhite - targetBlack) / (yWhite - yBlack + 1e-10)
        let intercept = targetBlack - slope * yBlack
        let newY = max(0, min(1, slope * xyz[1] + intercept))
        let multiplier = newY / (xyz[1] + 1e-10)
        return SIMD3<Double>(xyz[0] * multiplier, xyz[1] * multiplier, xyz[2] * multiplier)
    }

    @inline(__always)
    static func sourceCCTFEncoding(_ linear: SIMD3<Double>) -> SIMD3<Double> {
        sourceCCTFEncodingLanes(linear)
    }

    @inline(__always)
    static func sourceCCTFEncodingLanes(_ linear: SIMD3<Double>) -> SIMD3<Double> {
        let matrix = GeneratedScannerReference.sourceLinearIdentityRGBMatrix
        precondition(matrix.count == 9)
        let c0 = ((0.0 + linear[0] * matrix[0]) + linear[1] * matrix[3]) + linear[2] * matrix[6]
        let c1 = ((0.0 + linear[0] * matrix[1]) + linear[1] * matrix[4]) + linear[2] * matrix[7]
        let c2 = ((0.0 + linear[0] * matrix[2]) + linear[1] * matrix[5]) + linear[2] * matrix[8]
        return SIMD3<Double>(encodeSRGB(c0), encodeSRGB(c1), encodeSRGB(c2))
    }
}
