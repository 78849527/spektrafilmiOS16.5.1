import Foundation
import CryptoKit

// BEGIN OPT_SOURCE_SPECTRAL_SIMD
/// Three independent Float64 spectral channels. Do not horizontally reduce
/// wavelengths, reassociate a sum, or use an explicitly fused multiply-add.
/// The scalar density and pow(10, -density) remain in the original caller.
enum SourceSpectralTriplet {
    @inline(__always)
    static func printAccumulate(_ sum: inout SIMD3<Double>, weights:[Double],
                                transmission:Double) {
        let products=SIMD3<Double>(weights[0],weights[1],weights[2]) * transmission
        sum = sum + products
    }

    @inline(__always)
    static func scanAccumulate(_ sum: inout SIMD3<Double>, weights:[Double],
                               transmission:Double) {
        let products=transmission * SIMD3<Double>(weights[0],weights[1],weights[2])
        sum = sum + products
    }

    static func channels(_ sum:SIMD3<Double>) -> [Double] {
        [sum[0],sum[1],sum[2]]
    }
}
/// Immutable ordered integration plan: each valid measured wavelength
/// supplies the exact existing base, three dyes and three weights.
/// No approximate exponential, reduction reassociation or spectral skipping.
struct SourcePreparedSpectralSum {
    struct Row {
        let base:Double
        let dye0:Double
        let dye1:Double
        let dye2:Double
        let weights:SIMD3<Double>
    }
    let rows:[Row]

    @inline(__always)
    func evaluate(_ densities:[Double],clampDensity:Bool,scan:Bool) -> [Double] {
        let sum=evaluateLanes(SIMD3<Double>(densities[0],densities[1],densities[2]),
                              clampDensity:clampDensity,scan:scan)
        return SourceSpectralTriplet.channels(sum)
    }

    @inline(__always)
    func evaluateLanes(_ densities:SIMD3<Double>,clampDensity:Bool,scan:Bool) -> SIMD3<Double> {
        let c0=densities[0],c1=densities[1],c2=densities[2]
        var sum=SIMD3<Double>(repeating:0.0)
        for row in rows {
            var density=row.base
            density += row.dye0*c0
            density += row.dye1*c1
            density += row.dye2*c2
            let transmitted=pow(10.0,-(clampDensity ? max(0,density) : density))
            let products=scan ? transmitted*row.weights : row.weights*transmitted
            sum = sum + products
        }
        return sum
    }
}
/// Original print exposure and scanner finish value-domain adapters.
/// Keep both epsilon floors, division, libm pow/log10 and exact order.
/// No vector approximation, FMA or reciprocal substitution.
enum OPTSourceOpticalTriplets {
    @inline(__always)
    static func paperLog(_ raw:SIMD3<Double>,reference:Double,
                         preflash:SIMD3<Double>,printEV:Double) -> SIMD3<Double> {
        let exposure=pow(2.0,printEV)
        let divisor=max(reference,1e-10)
        return paperLogPrepared(raw,divisor:divisor,preflash:preflash,exposure:exposure)
    }

    @inline(__always)
    static func paperLogPrepared(_ raw:SIMD3<Double>,divisor:Double,
                                 preflash:SIMD3<Double>,exposure:Double)->SIMD3<Double> {
        var result=SIMD3<Double>(repeating:0)
        for c in 0..<3 {
            let rawBeforeEnlarger=max(0,raw[c]/divisor+preflash[c])+1e-10
            let total=rawBeforeEnlarger*exposure
            result[c]=log10(max(0,total)+1e-10)
        }
        return result
    }

    @inline(__always)
    static func finishXYZ(_ sum:SIMD3<Double>,normalization:Double,
                          sourceLogEpsilon:Bool) -> SIMD3<Double> {
        let safe=max(normalization,1e-12)
        var xyz=SIMD3<Double>(repeating:0)
        for c in 0..<3 {
            let normalized=max(0.0,sum[c]/safe)
            xyz[c]=sourceLogEpsilon ? pow(10.0,log10(normalized+1e-10)) : normalized
        }
        return xyz
    }
}
/// Immutable measured-axis interval reciprocals. Never sorts or
/// replaces knots. The caller keeps the exact source upper-bound search.
/// Zero-width intervals keep the original +0.0 reciprocal.
enum SourcePreparedHDIntervals {
    static func prepare(_ axis:[Double]) -> [Double] {
        guard axis.count>1 else {return []}
        return (0..<(axis.count-1)).map { i in
            let dx=axis[i+1]-axis[i]
            return dx == 0 ? 0.0 : 1.0/dx
        }
    }

    @inline(__always)
    static func fraction(_ x:Double,axis:[Double],lower:Int,
                         prepared:[Double]?) -> Double {
        let reciprocal:Double
        if let prepared {reciprocal=prepared[lower]}
        else {
            let dx=axis[lower+1]-axis[lower]
            reciprocal=dx == 0 ? 0.0 : 1.0/dx
        }
        return (x-axis[lower])*reciprocal
    }
}
// END OPT_SOURCE_SPECTRAL_SIMD

/// iOS 16.5.1 measured-spectra photo simulation.
/// Ported ORIGINAL Spektrafilm components: Hanatos2025 colour-to-raw LUT,
/// reflected Mitchell cubic sampling with per-film sensitivity adaptation,
/// plus the alternative Mallett2019 basis integration,
/// D55 camera light, sample-wise log-sensitivity, normalized H-D interpolation,
/// spectral negative/paper Beer-Lambert density, Schott KG3 3400K enlarger
/// plus original 0/65/55 CMY filtration, D50 viewing and CIE 1931 2° CMFs.
/// Still pending: Hanatos2025 correction SURFACE (window is supported),
/// spatial DIR diffusion, print-curve morph, scattering/grain/halation, glare,
/// and full scanner calibration. Native original nonspatial DIR chemistry is included.
/// white/black correction and gamut mapping. Outputs are NOT byte-for-byte
/// identical to a full original Spektrafilm render.
/// The per-pixel calculation is accelerated through a dynamic CIColorCube.
struct SpectralPhysics {
    // Original runtime SettingsParams.rgb_to_raw_method choices.
    // Default source Hanatos LUT is unchanged; Mallett operates directly
    // on measured film Float64 spectral sensitivities.
    enum CameraRawMethod: String, CaseIterable, Hashable {
        case hanatos2025 = "hanatos2025"
        case mallett2019 = "mallett2019"

        var displayName: String {
            switch self {
            case .hanatos2025: return "Hanatos 2025（默认）"
            case .mallett2019: return "Mallett 2019（光谱积分）"
            }
        }
    }

    enum PhysicsError: LocalizedError {
        case invalid(String)
        var errorDescription: String? {
            if case let .invalid(message) = self { return message }
            return nil
        }
    }

    private struct Profile {
        let logSensitivity: [Float]       // 81 x 3, wavelength-major
        let channelDensity: [Float]       // 81 x 3, wavelength-major
        let baseDensity: [Float]          // 81; absent entries packed as zero
        let scannerWavelengthValid: [Bool] // 81 dye/base scanner validity
        // Build137: immutable per-stock scanner data, prepared once for
        // the whole RAW frame. Values keep their original Double bits.
        let preparedScannerValidWavelengths: [Int]
        let preparedScannerBaseDensity: [Double]
        let preparedScannerDyeAbsorbance: [Double]
        let baseWavelengthValid: [Bool]    // 81 base-only preflash validity
        let sensitivitySampleValid: [Bool] // 243 paper sensitivity validity
        let logExposure: [Float]          // 256
        let densityCurves: [Float]        // 256 x 3, exposure-major
        let densityCurvesLayers: [Float]  // 256 x 3 layers x 3 CMY
        let minimumDensity: [Double]    // upstream nanmin per colour channel
        let dirCorrectedCurves: [Float]  // upstream pre-DIR normalized H-D
        let dirMatrix: [Double]          // donor (row) -> receiver (column)
        let densityMaximum: [Double]
        // Source mode keeps the ORIGINAL upstream JSON Float64 bits. These
        // buffers are absent in mobile fast mode (which remains unchanged).
        let sourceLogSensitivityF64: [Double]?
        let sourceChannelDensityF64: [Double]?
        let sourceBaseDensityF64: [Double]?
        let sourceLogExposureF64: [Double]?
        let preparedSourceExposureReciprocals:[Double]?
        let sourceDensityCurvesF64: [Double]?
        let sourceDensityCurvesLayersF64: [Double]?
        let sourceCorrectedCurvesF64: [Double]?
        let polarity: String
        let referenceIlluminant: String
        let viewingIlluminant: String
        let id: String

        init(id: String, sourceMeasuredFloat64: Bool = false) throws {
            guard let record = GeneratedSpectralData.profiles[id] else {
                throw PhysicsError.invalid("没有该胶片／相纸的实测曲线：" + id)
            }
            self.id = id
            logSensitivity = try Self.decode(record.logSensitivity, count: 243)
            let channelDensitySamples = try Self.decode(record.channelDensity, count: 243)
            let baseDensitySamples = try Self.decode(record.baseDensity, count: 81)
            channelDensity = channelDensitySamples
            baseDensity = baseDensitySamples
            guard let valid = Data(base64Encoded: record.scannerValidWavelengths),
                  valid.count == 81,
                  valid.allSatisfy({ $0 == 0 || $0 == 1 }),
                  valid.contains(1) else {
                throw PhysicsError.invalid("原版扫描缺失波长标记无效：" + id)
            }
            let scannerMask = valid.map { $0 == 1 }
            scannerWavelengthValid = scannerMask
            preparedScannerValidWavelengths = (0..<81).filter { scannerMask[$0] }
            guard let baseMask = Data(base64Encoded: record.baseValidWavelengths),
                  baseMask.count == 81,
                  baseMask.allSatisfy({ $0 == 0 || $0 == 1 }),
                  baseMask.contains(1) else {
                throw PhysicsError.invalid("原版片基光谱缺失值掩码无效：" + id)
            }
            baseWavelengthValid = baseMask.map { $0 == 1 }
            guard let sensitivityMask = Data(base64Encoded: record.sensitivityValidSamples),
                  sensitivityMask.count == 243,
                  sensitivityMask.allSatisfy({ $0 == 0 || $0 == 1 }),
                  sensitivityMask.contains(1) else {
                throw PhysicsError.invalid("原版感光度光谱缺失值掩码无效：" + id)
            }
            sensitivitySampleValid = sensitivityMask.map { $0 == 1 }
            logExposure = try Self.decode(record.logExposure, count: 256)
            densityCurves = try Self.decode(record.densityCurves, count: 768)
            densityCurvesLayers = record.densityCurvesLayers.isEmpty
                ? [] : try Self.decode(record.densityCurvesLayers, count: 2304)
            sourceLogSensitivityF64 = try Self.decodeOptionalSource(
                record.sourceLogSensitivityF64, count:243,
                enabled:sourceMeasuredFloat64
            )
            let sourceDyeSamples = try Self.decodeOptionalSource(
                record.sourceChannelDensityF64, count:243,
                enabled:sourceMeasuredFloat64
            )
            let sourceBaseSamples = try Self.decodeOptionalSource(
                record.sourceBaseDensityF64, count:81,
                enabled:sourceMeasuredFloat64
            )
            sourceChannelDensityF64 = sourceDyeSamples
            sourceBaseDensityF64 = sourceBaseSamples
            // Only move data selection outside the per-pixel wavelength loop.
            // No rounding, spectral coefficients, or wavelength order changes.
            preparedScannerDyeAbsorbance = sourceDyeSamples ??
                channelDensitySamples.map(Double.init)
            preparedScannerBaseDensity = sourceBaseSamples ??
                baseDensitySamples.map(Double.init)
            let exposure64=try Self.decodeOptionalSource(
                record.sourceLogExposureF64, count:256,
                enabled:sourceMeasuredFloat64
            )
            sourceLogExposureF64=exposure64
            preparedSourceExposureReciprocals=exposure64.map(SourcePreparedHDIntervals.prepare)
            sourceDensityCurvesF64 = try Self.decodeOptionalSource(
                record.sourceDensityCurvesF64, count:768,
                enabled:sourceMeasuredFloat64
            )
            sourceDensityCurvesLayersF64 = try Self.decodeOptionalSource(
                record.sourceDensityCurvesLayersF64, count:2304,
                enabled:sourceMeasuredFloat64, allowEmpty:true
            )
            if sourceMeasuredFloat64 {
                // Build77: verify that the exact production buffers still have
                // the source JSON Float64 bytes. Fail closed on corruption.
                try Self.verifySourceProfileSHA(record, id: id)
            }
            if let dir = GeneratedDIRData.records[id] {
                dirCorrectedCurves = try Self.decode(dir.correctedCurves, count: 768)
                sourceCorrectedCurvesF64 = try Self.decodeOptionalSource(
                    dir.sourceCorrectedCurvesF64, count:768,
                    enabled:sourceMeasuredFloat64
                )
                dirMatrix = dir.donorReceiverMatrix
                densityMaximum = dir.sourceDensityMax
            } else {
                // Print media do not use negative-film DIR inhibition.
                dirCorrectedCurves = []
                sourceCorrectedCurvesF64 = nil
                dirMatrix = Array(repeating: 0.0, count: 9)
                densityMaximum = Array(repeating: 0.0, count: 3)
            }
            polarity = record.polarity
            referenceIlluminant = record.referenceIlluminant
            viewingIlluminant = record.viewingIlluminant
            guard logExposure[0] < logExposure[255] else {
                throw PhysicsError.invalid("光谱数据的曝光曲线无效：" + id)
            }
            // spektrafilm.model.develop.develop() subtracts the full channel
            // minimum (not just densityCurves[0]) before interpolating.
            // Use explicit scalar loops: the Swift 5.9 type checker cannot
            // reliably infer nested Optional<Double> / Float / map.min()
            // over the 256-node source optical density curves. These loops
            // preserve the same per-channel minima in source Float64.
            var materialMinima = [Double](repeating: 0, count: 3)
            for channel in 0..<3 {
                var channelMin = Double.infinity
                for node in 0..<256 {
                    let index = node * 3 + channel
                    let measured: Double
                    if let exact = sourceDensityCurvesF64 {
                        measured = exact[index]
                    } else {
                        measured = Double(densityCurves[index])
                    }
                    if measured < channelMin { channelMin = measured }
                }
                guard channelMin.isFinite else {
                    throw PhysicsError.invalid("原版 H-D 密度最小值无效：" + id)
                }
                materialMinima[channel] = channelMin
            }
            minimumDensity = materialMinima
        }

        /// Strict production-time source data integrity, including the
        /// original 20 film-only 3×3 measured sublayers. This is a DATA
        /// contract, not certification of every optical algorithm branch.
        private static func verifySourceProfileSHA(
            _ record: GeneratedSpectralData.Record, id: String
        ) throws {
            let fields: [(String, String, Int)] = [
                ("log_sensitivity", record.sourceLogSensitivityF64, 243),
                ("channel_density", record.sourceChannelDensityF64, 243),
                ("base_density", record.sourceBaseDensityF64, 81),
                ("log_exposure", record.sourceLogExposureF64, 256),
                ("density_curves", record.sourceDensityCurvesF64, 768)
            ]
            var payload = Data()
            for (label, encoded, count) in fields {
                guard let bytes = Data(base64Encoded: encoded),
                      bytes.count == count * 8 else {
                    throw PhysicsError.invalid(
                        "原版测量 Float64 数据缺失或损坏：" + id + "/" + label
                    )
                }
                payload.append(bytes)
            }
            // Source JSON carries 256×3×3 measured layers for all
            // 28 materials, including 8 print media. Never drop them.
            guard let layers = Data(
                base64Encoded: record.sourceDensityCurvesLayersF64
            ), layers.count == 2304 * 8 else {
                throw PhysicsError.invalid(
                    "原版 256×3×3 Float64 曲线缺失或损坏：" + id
                )
            }
            payload.append(layers)
            let actual = SHA256.hash(data: payload).map {
                String(format: "%02x", $0)
            }.joined()
            guard actual == record.sourceFloat64SHA256 else {
                throw PhysicsError.invalid(
                    "原版 Float64 SHA256 不匹配，拒绝静默降级：" + id
                )
            }
        }

        /// Explicit little-endian decode avoids unaligned Float pointers on
        /// some iOS 16 Data implementations.
        private static func decode(_ string: String, count: Int) throws -> [Float] {
            guard let data = Data(base64Encoded: string),
                  data.count == count * MemoryLayout<Float>.size else {
                throw PhysicsError.invalid("测量数据损坏或缺少：\(count) 个采样")
            }
            return data.withUnsafeBytes { unsafeBytes in
                let bytes = unsafeBytes.bindMemory(to: UInt8.self)
                return (0..<count).map { i in
                    let base = i * 4
                    let bits = UInt32(bytes[base])
                        | UInt32(bytes[base + 1]) << 8
                        | UInt32(bytes[base + 2]) << 16
                        | UInt32(bytes[base + 3]) << 24
                    return Float(bitPattern: bits)
                }
            }
        }

        /// Decode raw original JSON number binary64, never Float32-round
        /// first. The separate mobile arrays remain bit-for-bit unchanged.
        private static func decodeOptionalSource(
            _ string:String, count:Int, enabled:Bool,
            allowEmpty:Bool = false
        ) throws -> [Double]? {
            guard enabled else { return nil }
            if string.isEmpty && allowEmpty { return nil }
            guard let bytes=Data(base64Encoded:string),
                  bytes.count == count * MemoryLayout<Double>.size else {
                throw PhysicsError.invalid(
                    "原版 Float64 实测光谱或 H-D 缺失，禁止精确模式降级"
                )
            }
            return bytes.withUnsafeBytes { raw in
                (0..<count).map { i in
                    let offset=i*8
                    let value=raw.loadUnaligned(
                        fromByteOffset:offset,as:UInt64.self
                    )
                    return Double(bitPattern:UInt64(littleEndian:value))
                }
            }
        }

        var sourceExposureAxis: [Double] {
            sourceLogExposureF64 ?? logExposure.map(Double.init)
        }

        func densityAt(_ index:Int) -> Double {
            sourceDensityCurvesF64?[index] ?? Double(densityCurves[index])
        }

        func layerAt(_ index:Int) -> Double {
            sourceDensityCurvesLayersF64?[index] ??
                Double(densityCurvesLayers[index])
        }

        func curve(_ logE: Double, channel: Int,
                   correctedBeforeDIR: Bool = false,
                   usePreparedReciprocals:Bool=true) -> Double {
            let first = sourceLogExposureF64?[0] ?? Double(logExposure[0])
            let last = sourceLogExposureF64?[255] ?? Double(logExposure[255])
            let useCorrected = correctedBeforeDIR && !dirCorrectedCurves.isEmpty
            let curves = useCorrected ? dirCorrectedCurves : densityCurves
            let precise = useCorrected
                ? sourceCorrectedCurvesF64 : sourceDensityCurvesF64
            let minDensity = useCorrected ? 0 : minimumDensity[channel]
            func sample(_ index:Int) -> Double {
                precise?[index] ?? Double(curves[index])
            }
            if logE <= first {
                return max(0, sample(channel) - minDensity)
            }
            if logE >= last {
                return max(0, sample(255 * 3 + channel) - minDensity)
            }
            // Source fast_interp.py (Numba) does NOT assume uniformly
            // spaced bins: upper_bound side='right' on the ORIGINAL
            // binary64 exposure axis, then multiply by 1/dx before
            // mixing y0 + t*(y1-y0). Preserve repeated-node semantics.
            if let axis=sourceLogExposureF64 {
                var lo=0
                var hi=256
                while lo<hi {
                    let mid=(lo+hi)/2
                    if logE < axis[mid] { hi=mid }
                    else { lo=mid+1 }
                }
                let lower=lo-1
                let t=SourcePreparedHDIntervals.fraction(logE,axis:axis,lower:lower,
                    prepared:usePreparedReciprocals ? preparedSourceExposureReciprocals : nil)
                let y0=sample(lower*3+channel)
                let y1=sample(lo*3+channel)
                return max(0,y0+t*(y1-y0)-minDensity)
            }
            // Unchanged v1.8.24 mobile fast Float32-uniform-LUT pathway.
            let u = (logE - first) / (last - first) * 255
            let index = min(254, max(0, Int(floor(u))))
            let weight = min(1, max(0, u - Double(index)))
            let y0 = sample(index * 3 + channel)
            let y1 = sample((index + 1) * 3 + channel)
            return max(0, y0 + (y1 - y0) * weight - minDensity)
        }

        /// Original interp_density_cmy_layers(): invert each stock's
        /// measured normalized total H-D characteristic and sample its
        /// measured 3 separate sublayer densities at that same exposure.
        /// Reversal stocks invert with -density / -curve so the lookup
        /// direction is monotonically increasing (model/density_curves.py).
        func layerDensity(
            total: Double, channel: Int, sublayer: Int,
            sourceOriginal: Bool = false
        ) -> Double {
            guard !densityCurvesLayers.isEmpty else { return 0 }
            let sign = polarity == "positive" ? -1.0 : 1.0
            let desired = total * sign
            func domain(_ index: Int) -> Double {
                (densityAt(index * 3 + channel) -
                 minimumDensity[channel]) * sign
            }
            func value(_ index: Int) -> Double {
                layerAt(index * 9 + sublayer * 3 + channel)
            }
            // Source model/density_curves.py::interp_density_cmy_layers
            // delegates to fast_interp.py: endpoints are returned AS-IS,
            // without clipping physically measured signed layer density.
            // The old fast/mobile LUT keeps its historical zero clamp.
            if desired <= domain(0) {
                let sample=value(0)
                return sourceOriginal ? sample : max(0,sample)
            }
            if desired >= domain(255) {
                let sample=value(255)
                return sourceOriginal ? sample : max(0,sample)
            }
            if sourceOriginal {
                // Execute EXACTLY the original Numba fast_interp.py:
                // np.searchsorted(x_axis, desired, side='right'), with
                // [0,256) upper bound and comparison x < x_axis[mid].
                // Measured H-D curves have local non-monotonic nodes:
                // starting at [0,255] selects DIFFERENT 3x3 emulsion
                // sublayer values by as much as 4e-4 in real film data.
                var low=0
                var high=256
                while low<high {
                    let mid=(low+high)/2
                    if desired < domain(mid) { high=mid }
                    else { low=mid+1 }
                }
                let idx=low
                let previous=idx-1
                let delta=domain(idx)-domain(previous)
                let reciprocal=delta == 0 ? 0.0 : 1.0/delta
                let t=(desired-domain(previous))*reciprocal
                return value(previous)+t*(value(idx)-value(previous))
            }
            // Preserve original v1.8.49 mobile/fast LUT interpolation
            // behavior unchanged; no precision/algorithm downgrade.
            var lo = 0
            var hi = 255
            while lo + 1 < hi {
                let mid = (lo + hi) / 2
                if domain(mid) <= desired { lo = mid }
                else { hi = mid }
            }
            let delta = domain(hi) - domain(lo)
            if delta <= 1e-12 { return max(0, value(hi)) }
            let t = min(1, max(0, (desired-domain(lo))/delta))
            return max(0, value(lo)+(value(hi)-value(lo))*t)
        }

        var sublayerMaxima: [Double] {
            guard !densityCurvesLayers.isEmpty else { return [] }
            return (0..<9).map { k in
                (0..<256).reduce(0.0) { maximum, i in
                    max(maximum, layerAt(i*9+k))
                }
            }
        }

        func sensitivity(_ wavelengthIndex: Int, _ ch: Int) -> Double {
            // Original printing.py uses np.nan_to_num(10**log_sensitivity),
            // turning unavailable paper-sensitive bands into ZERO response.
            let sample = wavelengthIndex * 3 + ch
            guard sensitivitySampleValid[sample] else { return 0.0 }
            let logS=sourceLogSensitivityF64?[sample] ??
                Double(logSensitivity[sample])
            return pow(10.0, logS)
        }

        func dyeAbsorbance(_ wavelengthIndex: Int, _ ch: Int) -> Double {
            preparedScannerDyeAbsorbance[wavelengthIndex * 3 + ch]
        }

        func base(_ wavelengthIndex: Int) -> Double {
            preparedScannerBaseDensity[wavelengthIndex]
        }
    }

    private let film: Profile
    private let paper: Profile
    private let isPositive: Bool
    private let hanatos: OriginalHanatosResponse
    private let cameraRawMethod: CameraRawMethod
    private let cameraInputColorSpace: OriginalHanatosResponse.InputColorSpace
    private let filmMatrix: [[Double]]    // film channel -> source linear RGB
    // Exact upstream colour.RGB_to_RGB(sRGB→sRGB) row-transform,
    // retained even for nominal identity to avoid 5e-5 source mismatch.
    private let mallettSRGBConversion: [Double]
    private let paperWeights: [[Double]]  // wavelength -> paper channel
    private let opticalPreflashRaw: [Double]
    private let useOriginalPrintOptics: Bool
    private let scanWeights: [[Double]]   // wavelength -> CIE XYZ
    private let preparedPrintSum:SourcePreparedSpectralSum
    private let preparedScanSum:SourcePreparedSpectralSum
    private let mediaWhiteXYZ: [Double]
    private let printReference: Double
    private let neutralOutputRGB: [Double]
    private let useOriginalScanner: Bool
    /// Original scanning.py 10**log10(max(XYZ,0)+1e-10) is active only
    /// for the full Float64 measured source scanner, never mobile/legacy.
    private let sourceOriginalXYZLogEpsilon: Bool
    private let useReferenceBlackWhite: Bool
    private let useExposureCorrectedPrintReference: Bool
    private let printMorphCurve: OriginalPrintMorph.PreparedCurve?
    private let sourcePaperHDCurve: OriginalPrintMorph.SourceCurve?
    private var correctedPrintExposureEV = 0.0
    private var correctedReferenceBlack: Double?
    private var correctedReferenceWhite: Double?
    /// Build87 true source ColorReferenceService from printing or direct scan
    /// spectral Y endpoints. nil keeps legacy scanner behavior unchanged.
    private var sourceReferencePrepared: Build87OriginalColorReference.Prepared? = nil
    private var sourceFilmingExposureFactor: Double = 1.0
    // This source exposure reference does not depend on the pixel. Cache
    // log2 after preparing the reference rather than once per RGB sample.
    private var sourceFilmingExposureEVOffset: Double = 0.0
    private let defaultCAM16Gamut: Bool
    private let viewingStock: String
    private let viewingNormalization: Double
    // Python scanning.py illuminant XYZ; separate from medium white density.
    private let scannerIlluminantXYZ: [Double]
    private let scannedReferenceYBlack: Double
    private let scannedReferenceYWhite: Double

    /// Build137: verify every pre-resolved scanner value against the previous
    /// per-wavelength lookup, using Double.bitPattern for all 28 materials.
    /// This checks both source Float64 and historical mobile Float32 inputs.
    static func verifyPreparedScannerSamples() throws {
        for stock in supportedFilmIDs + supportedPaperIDs {
            for original in [false, true] {
                let material=try Profile(id:stock,sourceMeasuredFloat64:original)
                let ordered=(0..<81).filter {
                    material.scannerWavelengthValid[$0]
                }
                guard ordered==material.preparedScannerValidWavelengths else {
                    throw PhysicsError.invalid(
                        "Build137 valid scanner wavelength order changed: " + stock
                    )
                }
                for wl in 0..<81 {
                    let previousBase=material.sourceBaseDensityF64?[wl] ??
                        Double(material.baseDensity[wl])
                    guard material.base(wl).bitPattern==previousBase.bitPattern else {
                        throw PhysicsError.invalid(
                            "Build137 scanner base bits changed: " + stock
                        )
                    }
                    for ch in 0..<3 {
                        let k=wl*3+ch
                        let previousDye=material.sourceChannelDensityF64?[k] ??
                            Double(material.channelDensity[k])
                        guard material.dyeAbsorbance(wl,ch).bitPattern == previousDye.bitPattern else {
                            throw PhysicsError.invalid(
                                "Build137 scanner dye bits changed: " + stock
                            )
                        }
                    }
                }
            }
        }
    }

    /// Actual material spectra, in both source and compatibility precision,
    /// exercise the production print and scanner paths against the old
    /// scalar wavelength accumulation, including missing wavelengths.
    static func verifySpectralSIMD() throws {
        for stock in supportedFilmIDs + supportedPaperIDs {
            for original in [false,true] {
                let material=try Profile(id:stock,sourceMeasuredFloat64:original)
                let weights=(0..<81).map { i in
                    (0..<3).map { c in Double((i*17+c*11)%47-23)/37.0 }
                }
                let plan=Self.prepareSpectralSum(profile:material,weights:weights)
                for densities in [[0.0,-0.0,0.0],[-0.05,0.25,1.5],[0.7,1.0,2.1]] {
                    for clamp in [false,true] {
                        var scalar=[0.0,0.0,0.0]
                        for i in material.preparedScannerValidWavelengths {
                            var density=material.base(i)
                            for c in 0..<3 {density += material.dyeAbsorbance(i,c)*densities[c]}
                            let transmission=pow(10.0,-(clamp ? max(0,density) : density))
                            for c in 0..<3 {scalar[c] += weights[i][c]*transmission}
                        }
                        let actual=Self.printRaw(filmDensities:densities,film:material,
                                                 weights:weights,clampDensity:clamp)
                        let prepared=Self.printRaw(filmDensities:densities,film:material,
                            weights:weights,clampDensity:clamp,prepared:plan)
                        guard actual.map({$0.bitPattern})==scalar.map({$0.bitPattern}),
                              prepared.map({$0.bitPattern})==scalar.map({$0.bitPattern}) else {
                            throw PhysicsError.invalid("OPT spectral print SIMD bit mismatch: "+stock)
                        }
                        let rawLanes=plan.evaluateLanes(
                            SIMD3<Double>(densities[0],densities[1],densities[2]),
                            clampDensity:clamp,scan:false)
                        for ev in [-4.0,0.0,2.5] {
                            let flash=[0.0,0.02,-0.01]
                            let oldLog=OriginalPrintOptics.paperLogExposure(
                                raw:scalar,reference:0.37,preflash:flash,printEV:ev)
                            let newLog=OPTSourceOpticalTriplets.paperLog(rawLanes,
                                reference:0.37,preflash:SIMD3<Double>(flash[0],flash[1],flash[2]),printEV:ev)
                            let once=OPTSourceOpticalTriplets.paperLogPrepared(rawLanes,
                                divisor:max(0.37,1e-10),preflash:SIMD3<Double>(flash[0],flash[1],flash[2]),
                                exposure:pow(2.0,ev))
                            guard SourceSpectralTriplet.channels(once).map({$0.bitPattern})==oldLog.map({$0.bitPattern}),
                                  SourceSpectralTriplet.channels(newLog).map({$0.bitPattern}) ==
                                  oldLog.map({$0.bitPattern}) else {
                                throw PhysicsError.invalid("OPT source paper log exposure bits changed: "+stock)
                            }
                        }
                    }
                    var xyz=[0.0,0.0,0.0]
                    for wl in material.preparedScannerValidWavelengths {
                        var density=material.base(wl)
                        for c in 0..<3 {density += material.dyeAbsorbance(wl,c)*densities[c]}
                        let transmitted=pow(10.0,-density)
                        for c in 0..<3 {xyz[c] += transmitted*weights[wl][c]}
                    }
                    for epsilon in [false,true] {
                        let expected=Build88OriginalScannerSpectrum.finishXYZ(
                            xyz,normalization:2.0,sourceLogEpsilon:epsilon)
                        let actual=Self.scanPhysicalXYZ(densities:densities,paper:material,
                            weights:weights,normalization:2.0,sourceLogEpsilon:epsilon)
                        let prepared=Self.scanPhysicalXYZ(densities:densities,paper:material,
                            weights:weights,normalization:2.0,sourceLogEpsilon:epsilon,prepared:plan)
                        guard expected.map({$0.bitPattern})==actual.map({$0.bitPattern}),
                              expected.map({$0.bitPattern})==prepared.map({$0.bitPattern}) else {
                            throw PhysicsError.invalid("OPT spectral scan SIMD bit mismatch: "+stock)
                        }
                    }
                }
            }
        }
    }

    /// Real material knot and interior probes, including endpoints.
    /// The old scalar reciprocal is available solely for regression.
    static func verifyPreparedMeasuredHD() throws {
        for stock in supportedFilmIDs + supportedPaperIDs {
            let profile=try Profile(id:stock,sourceMeasuredFloat64:true)
            guard let axis=profile.sourceLogExposureF64,axis.count==256 else {
                throw PhysicsError.invalid("OPT source H-D missing axis "+stock)
            }
            let samples=axis+[axis[0]-1,axis[255]+1]+(0..<255).map { i in
                axis[i]+(axis[i+1]-axis[i])*0.37
            }
            for x in samples {
                for ch in 0..<3 {
                    for corrected in [false,true] {
                        let old=profile.curve(x,channel:ch,correctedBeforeDIR:corrected,
                                              usePreparedReciprocals:false)
                        let new=profile.curve(x,channel:ch,correctedBeforeDIR:corrected)
                        guard old.bitPattern==new.bitPattern else {
                            throw PhysicsError.invalid("OPT measured H-D bit mismatch "+stock)
                        }
                    }
                }
            }
        }
        // Production channel-only measured inversion versus the old
        // all-channel scalar path, using real negative and reversal stock.
        let representatives=["kodak_portra_400"]+Array(supportedFilmIDs.filter{isPositiveFilm($0)}.prefix(1))
        for stock in representatives {
            let engine=try SpectralPhysics(filmID:stock,paperID:"kodak_portra_endura",
                sourceScanner:true,sourceMeasuredFloat64:true,cameraInputColorSpace:.acesLinear)
            let scalar=try engine.sourceSpatialGrainLayers(usePreparedReciprocals:false)
            let prepared=try engine.sourceSpatialGrainLayers()
            guard let channelWriter=prepared.channelSublayersInto else {
                throw PhysicsError.invalid("OPT missing production grain channel writer")
            }
            for i in 0..<256 {
                let density=(0..<3).map { ch in
                    Double((i*17+ch*31)%256)/73.0-0.03
                }
                let expected=try scalar.sublayers(density)
                var actual=[Double](repeating:0,count:9)
                for ch in 0..<3 {try channelWriter(density,ch,&actual)}
                guard expected.map({$0.bitPattern})==actual.map({$0.bitPattern}) else {
                    throw PhysicsError.invalid("OPT grain inversion bit mismatch "+stock)
                }
            }
        }
    }

    /// Verify the production camera multiplier is bit-identical to the
    /// old per-pixel pow for the selected Portra 400 / Endura RAW path.
    static func verifyPreparedCameraMultiplier() throws {
        let engine=try SpectralPhysics(
            filmID:"kodak_portra_400",
            paperID:"kodak_portra_endura",
            sourceScanner:true,
            sourceMeasuredFloat64:true,
            cameraInputColorSpace:.acesLinear
        )
        let samples:[[Double]]=[
            [0.0,0.0,0.0],
            [0.05,0.15,0.25],
            [0.3,0.4,0.65],
            [0.9,0.7,0.2],
            [1.1,0.9,0.5]
        ]
        for ev in [-2.5,0.0,1.75] {
            let multiplier=try engine.prepareSourceSpatialExposureMultiplier(
                cameraEV:ev
            )
            for rgb in samples {
                let old=try engine.sourceSpatialInput(
                    encodedRGB:rgb,cameraEV:ev
                )
                let prepared=try engine.sourceSpatialInput(
                    encodedRGB:rgb,cameraEV:ev,
                    preparedExposureMultiplier:multiplier
                )
                guard old.rawLog.map({$0.bitPattern}) == prepared.rawLog.map({$0.bitPattern}),
                      old.initialDensity.map({$0.bitPattern}) == prepared.initialDensity.map({$0.bitPattern}) else {
                    throw PhysicsError.invalid(
                        "Build137 prepared RAW exposure changed the Float64 H-D bits"
                    )
                }
            }
        }
    }

    /// CI-only numeric probe of the exact same source Float64 H-D Profile.curve
    /// used in the production physical image engine. The reference values are
    /// independently generated by upstream Python fast_interp.
    static func sourceHDInterpolationProbe(
        filmID:String, exposures:[Double], correctedBeforeDIR:Bool
    ) throws -> [Double] {
        guard supportedFilmIDs.contains(filmID),
              !exposures.isEmpty,
              exposures.allSatisfy({ $0.isFinite }) else {
            throw PhysicsError.invalid("Invalid original H-D source probe input")
        }
        let profile=try Profile(id:filmID,sourceMeasuredFloat64:true)
        var result=[Double]()
        result.reserveCapacity(exposures.count*3)
        for exposure in exposures {
            for channel in 0..<3 {
                result.append(profile.curve(
                    exposure,channel:channel,
                    correctedBeforeDIR:correctedBeforeDIR
                ))
            }
        }
        return result
    }

    /// Independent source H-D layer interpolation diagnostics for v1.6.
    /// Each layer is in optical density (never display RGB).
    static func measuredSublayers(
        filmID: String, normalizedTotal: [Double]
    ) throws -> (layers: [Double], maxima: [Double]) {
        guard normalizedTotal.count == 3,
              normalizedTotal.allSatisfy({ $0.isFinite && $0 >= 0 }) else {
            throw PhysicsError.invalid("无效的测量亚层密度向量")
        }
        let measured = try Profile(id: filmID)
        guard measured.sublayerMaxima.count == 9 else {
            throw PhysicsError.invalid("缺少实测亚层曲线")
        }
        return (
            (0..<3).flatMap { layer in
                (0..<3).map { channel in
                    measured.layerDensity(
                        total: normalizedTotal[channel],
                        channel: channel,
                        sublayer: layer
                    )
                }
            },
            measured.sublayerMaxima
        )
    }

    static var supportedFilmIDs: [String] { GeneratedSpectralData.filmIDs }
    static var supportedPaperIDs: [String] { GeneratedSpectralData.printMediumIDs }
    static var positiveFilmIDs: [String] { GeneratedSpectralData.positiveFilmIDs }
    static func isPositiveFilm(_ id: String) -> Bool {
        positiveFilmIDs.contains(id)
    }

    init(filmID: String, paperID: String,
         sourceScanner: Bool = false, scannerBlackWhite: Bool = false,
         cam16Gamut: Bool = false,
         printReferenceCorrection: Bool = false,
         printMorph: OriginalPrintMorph.Settings = .init(),
         printOptics: OriginalPrintOptics.Settings = .init(),
         cameraExposureEV: Double = 0,
         hanatosPrecision: OriginalHanatosResponse.Precision = .originalFloat64,
         sourceMeasuredFloat64: Bool = false,
         cameraRawMethod: CameraRawMethod = .hanatos2025,
         cameraInputColorSpace: OriginalHanatosResponse.InputColorSpace = .sRGB,
         cameraBandpass: OriginalSourceCameraBandpass.Settings = .init(),
         hanatosSourceRecompute: Bool = false,
         sourceInputGamutAlgorithm: Build81OriginalInputGamut.Algorithm = .xy,
         sourceColorReference: Build87OriginalColorReference.Settings? = nil,
         sourceFilmDensityMin: [Double] = [0.03,0.03,0.03]) throws {
        guard Self.supportedFilmIDs.contains(filmID),
              Self.supportedPaperIDs.contains(paperID) else {
            throw PhysicsError.invalid("该胶片／相纸组合尚未接入光谱计算")
        }
        if let sourceColorReference,sourceColorReference.enabled {
            try sourceColorReference.validate()
            guard sourceMeasuredFloat64,sourceScanner,
                  sourceFilmDensityMin.count==3,
                  sourceFilmDensityMin.allSatisfy({$0.isFinite && $0>=0}) else {
                throw PhysicsError.invalid(
                    "Build87 原版黑白曝光校准只能运行在完整 Float64 原版扫描／胶片实测曲线"
                )
            }
        }
        let originalFilm = try Profile(
            id:filmID,sourceMeasuredFloat64:sourceMeasuredFloat64
        )
        let originalPaper = try Profile(
            id:paperID,sourceMeasuredFloat64:sourceMeasuredFloat64
        )
        try cameraBandpass.validate()
        // Build82 recomputes original Hanatos spectral TC sensor LUT
        // rather than silently substituting Mallett or old unfiltered data.
        if sourceInputGamutAlgorithm == .oklch &&
           cameraRawMethod != .hanatos2025 {
            throw PhysicsError.invalid(
                "原版输入 Oklch 需要 Hanatos2025 Float64 光谱 LUT；不能走 Mallett 近似"
            )
        }
        let rebuildHanatos = cameraRawMethod == .hanatos2025 &&
            (cameraBandpass.active || hanatosSourceRecompute ||
             sourceInputGamutAlgorithm == .oklch)
        if rebuildHanatos {
            guard case .originalFloat64 = hanatosPrecision else {
                throw PhysicsError.invalid(
                    "Build82 Hanatos UV/IR 和适应曲面需要 CPU Float64"
                )
            }
        }
        guard cameraInputColorSpace == .sRGB ||
                cameraRawMethod == .hanatos2025 else {
            throw PhysicsError.invalid(
                "原版 ProPhoto/ACES 输入尚未接入 Mallett 光谱反演，"
                + "只能选择精确 Hanatos，禁止默默当成 sRGB"
            )
        }
        var recomputedHanatos:[Double]?=nil
        if rebuildHanatos {
            let url = Bundle.main.url(
                forResource:"irradiance_xy_tc",withExtension:"npy"
            ) ?? ProcessInfo.processInfo.environment[
                "BUILD82_SOURCE_SPECTRA_NPY"
            ].map {URL(fileURLWithPath:$0)}
            guard let url,
                  let profile=Build82GeneratedHanatosProfiles.all[filmID] else {
                throw PhysicsError.invalid(
                    "原版 Hanatos 81 波长 npy 或胶片参数缺失，拒绝旧 LUT 降级"
                )
            }
            let grid=try Build82OriginalSpectralRuntime.loadOriginalNPY(url)
            recomputedHanatos=try Build82OriginalSpectralRuntime.make(
                profile:profile,grid:grid,filter:cameraBandpass,
                spectralGaussianBlur:0,applyWindow:true,applySurface:true,
                compressInputXY:true,
                inputGamutAlgorithm:sourceInputGamutAlgorithm
            )
        }
        let originalHanatos = try OriginalHanatosResponse(
            filmID: filmID, precision: hanatosPrecision,
            inputColorSpace:cameraInputColorSpace,
            sourceRecomputedLUT:recomputedHanatos
        )
        let positive = originalFilm.polarity == "positive"
        guard !printOptics.enabled || printOptics.isValid else {
            throw PhysicsError.invalid("原版印相滤色或预闪光参数超出范围")
        }
        useOriginalPrintOptics = !positive && printOptics.enabled
        let viewed = positive ? originalFilm : originalPaper
        film = originalFilm
        paper = originalPaper
        hanatos = originalHanatos
        self.cameraRawMethod = cameraRawMethod
        self.cameraInputColorSpace = cameraInputColorSpace
        isPositive = positive
        useOriginalScanner = sourceScanner
        sourceOriginalXYZLogEpsilon=sourceScanner && sourceMeasuredFloat64
        useReferenceBlackWhite = scannerBlackWhite ||
            (sourceColorReference?.enabled ?? false)
        defaultCAM16Gamut = cam16Gamut
        useExposureCorrectedPrintReference = !positive &&
            sourceScanner && (
                (sourceColorReference?.enabled ?? false) ||
                (scannerBlackWhite && printReferenceCorrection)
            )
        printMorphCurve = positive ? nil : OriginalPrintMorph.prepare(
            stock: paperID, logExposure: originalPaper.logExposure,
            settings: printMorph, positive: originalPaper.polarity == "positive"
        )
        if useOriginalPrintOptics {
            guard let source = OriginalPrintMorph.prepareSource(
                stock:paperID,logExposure:originalPaper.sourceExposureAxis,
                settings:printMorph,
                positive:originalPaper.polarity == "positive"
            ) else {
                throw PhysicsError.invalid("原版相纸 H-D 三层 CDF 曲线缺失或无效")
            }
            sourcePaperHDCurve = source
        } else {
            sourcePaperHDCurve = nil
        }

        let basis = try Self.readOriginalOptics(
            fast:GeneratedOriginalOptics.mallettBasis,
            source:GeneratedOriginalOptics.sourceF64_mallettBasis,
            count:81*3, original:sourceMeasuredFloat64
        )
        mallettSRGBConversion = try Self.readOriginalOptics(
            fast:GeneratedOriginalOptics.mallettSRGBConversion,
            source:GeneratedOriginalOptics.sourceF64_mallettSRGBConversion,
            count:9, original:sourceMeasuredFloat64
        )
        // Python FilmingStage reads EACH film's reference illuminant.
        // Tungsten stock "T" is the measured Incandescent source,
        // not D55. Never silently relight tungsten cinema film as daylight.
        let sourceIlluminantName = originalFilm.referenceIlluminant
        guard sourceIlluminantName == "D55" ||
              sourceIlluminantName == "T" else {
            throw PhysicsError.invalid(
                "Mallett 原版相机参考光源暂不支持：" + sourceIlluminantName
            )
        }
        let mallettIlluminant = try Self.readOriginalOptics(
            fast: sourceIlluminantName == "T" ?
                GeneratedOriginalOptics.t : GeneratedOriginalOptics.d55,
            source: sourceIlluminantName == "T" ?
                GeneratedOriginalOptics.sourceF64_t :
                GeneratedOriginalOptics.sourceF64_d55,
            count:81, original:sourceMeasuredFloat64
        )
        let stock = viewed.viewingIlluminant == "K75P" ? "K75P" : "D50"
        let viewing = try Self.readOriginalOptics(
            fast:stock == "K75P" ?
                GeneratedOriginalOptics.k75p : GeneratedOriginalOptics.d50,
            source:stock == "K75P" ?
                GeneratedOriginalOptics.sourceF64_k75p :
                GeneratedOriginalOptics.sourceF64_d50,
            count:81,original:sourceMeasuredFloat64
        )
        viewingStock = stock
        viewingNormalization = GeneratedScannerReference.xyzYNormalization[stock] ?? 1
        let cie = try Self.readOriginalOptics(
            fast:GeneratedOriginalOptics.cie1931,
            source:GeneratedOriginalOptics.sourceF64_cie1931,
            count:81*3,original:sourceMeasuredFloat64
        )
        // Source ScanningStage computes illuminant XYZ from ALL 81 CMFs
        // (not the dye-mask-limited transmission weights). This XYZ is
        // added to the developed *paper* scan BEFORE XYZ→linear sRGB.
        let scanNorm = GeneratedScannerReference.xyzYNormalization[stock] ?? 1
        guard scanNorm.isFinite, scanNorm > 1e-15 else {
            throw PhysicsError.invalid("原版扫描器光源 Y 归一化无效")
        }
        var scanIlluminant = [Double](repeating:0,count:3)
        for i in 0..<81 {
            for ch in 0..<3 {
                scanIlluminant[ch] += viewing[i] * cie[i*3+ch]
            }
        }
        let sourceScannerLampXYZ = scanIlluminant.map { $0 / scanNorm }
        guard sourceScannerLampXYZ.allSatisfy({ $0.isFinite }) else {
            throw PhysicsError.invalid("原版扫描器光源 XYZ 包含 NaN/Inf")
        }
        scannerIlluminantXYZ = sourceScannerLampXYZ
        // Original print balance database selects filter CC values per
        // film + printing-stock pair; do not reuse one neutral spectrum.
        let printKey = filmID + "|" + paperID
        let sourceIlluminant = sourceMeasuredFloat64
            ? (GeneratedOriginalOptics.sourceF64PrintIlluminantByPair[printKey]
               ?? GeneratedOriginalOptics.sourceF64_enlargerNeutral)
            : (GeneratedOriginalOptics.printIlluminantByPair[printKey]
               ?? GeneratedOriginalOptics.enlargerNeutral)
        let opticalLighting: OriginalPrintOptics.Prepared?
        if useOriginalPrintOptics {
            // Upstream standard_illuminant("TH-KG3-L") applies the
            // original measured Canon 24mm lens transmission to the
            // 3400K+Schott KG3 lamp before illuminant normalization.
            // The neutral-print database is keyed by illuminant name;
            // TH-KG3-L does not reuse TH-KG3 stock-specific CC values.
            let useLensLight = printOptics.illuminant == .thKG3L
            let unfiltered = try Self.readOriginalOptics(
                fast:useLensLight ?
                    GeneratedOriginalOptics.enlargerSourceLens :
                    GeneratedOriginalOptics.enlargerSource,
                source:useLensLight ?
                    GeneratedOriginalOptics.sourceF64_enlargerSourceLens :
                    GeneratedOriginalOptics.sourceF64_enlargerSource,
                count:81,original:sourceMeasuredFloat64
            )
            let mediaSensitivities = (0..<81).map { index in
                (0..<3).map { originalPaper.sensitivity(index, $0) }
            }
            opticalLighting = OriginalPrintOptics.prepare(
                source: unfiltered,
                neutralCC: try OriginalPrintOptics.sourceNeutralCC(
                    filmID:filmID,paperID:paperID,
                    settings:printOptics,
                    neutralByPair:GeneratedOriginalOptics.neutralCMYByPair
                ),
                settings: printOptics,
                filmBase: (0..<81).map { originalFilm.base($0) },
                filmBaseValid: originalFilm.baseWavelengthValid,
                paperSensitivity: mediaSensitivities
            )
        } else {
            opticalLighting = nil
        }
        opticalPreflashRaw = opticalLighting?.preflashRaw ?? [0, 0, 0]
        let enlarger = try opticalLighting?.printIlluminant ??
            (sourceMeasuredFloat64
                ? Self.readOriginalFloat64(sourceIlluminant,count:81)
                : Self.readOriginalFloat32(sourceIlluminant,count:81))
        var matrix = Array(repeating: Array(repeating: 0.0, count: 3), count: 3)
        var pWeights = Array(repeating: Array(repeating: 0.0, count: 3), count: 81)
        var xyzWeights = Array(repeating: Array(repeating: 0.0, count: 3), count: 81)
        var white = Array(repeating: 0.0, count: 3)

        // Original model.color_filters.compute_band_pass_filter:
        // each wavelength gets an independent UV/IR erf transmission.
        // Original FilmingStage normalizes S[wl,ch] separately for each
        // emulsion against the stock-specific viewing reference light.
        let bandpass = (0..<81).map { index in
            OriginalSourceCameraBandpass.transmission(
                wavelengthNM: Double(380 + index * 5),
                settings: cameraBandpass
            )
        }
        var bandpassNormalization = [Double](repeating:1.0,count:3)
        if cameraBandpass.active {
            for ch in 0..<3 {
                var originalSum = 0.0
                var filteredSum = 0.0
                for index in 0..<81 {
                    let exposure = originalFilm.sensitivity(index,ch) *
                        mallettIlluminant[index]
                    originalSum += exposure
                    filteredSum += exposure * bandpass[index]
                }
                guard originalSum > 1e-12, filteredSum > 1e-12,
                      originalSum.isFinite, filteredSum.isFinite else {
                    throw PhysicsError.invalid(
                        "原版相机 UV/IR 逐通道曝光归一化失败：" + filmID
                    )
                }
                bandpassNormalization[ch] = filteredSum / originalSum
            }
        }
        // Exact source rgb_to_raw_mallett2019 einsum and green-midgray
        // denominator, with optional source bandpass-normalized sensitivity.
        var midgrayGreen = 0.0
        for i in 0..<81 {
            let light = mallettIlluminant[i]
            for ch in 0..<3 {
                let sensitivity = originalFilm.sensitivity(i,ch) *
                    bandpass[i] / bandpassNormalization[ch]
                if ch == 1 { midgrayGreen += light * 0.184 * sensitivity }
                for rgb in 0..<3 {
                    matrix[ch][rgb] += basis[i*3+rgb] * light * sensitivity
                }
                pWeights[i][ch] = enlarger[i] *
                    originalPaper.sensitivity(i,ch)
            }
            // Original scanning density-to-light and spectral integration
            // uses the 1931 2-degree CMFs and D50 viewing illumination.
            // Original Python density_to_light: any NaN dye/base channel
            // means ZERO light for the entire wavelength, not 0 absorption.
            if viewed.scannerWavelengthValid[i] {
                for ch in 0..<3 {
                    xyzWeights[i][ch] = viewing[i] * cie[i * 3 + ch]
                    white[ch] += xyzWeights[i][ch] *
                        pow(10.0, -viewed.base(i))
                }
            }
        }
        guard midgrayGreen.isFinite && midgrayGreen > 1e-12 else {
            throw PhysicsError.invalid("原版 Mallett 光谱参考白归一化无效")
        }
        for ch in 0..<3 {
            for rgb in 0..<3 { matrix[ch][rgb] /= midgrayGreen }
        }
        filmMatrix = matrix
        paperWeights = pWeights
        scanWeights = xyzWeights
        preparedPrintSum=Self.prepareSpectralSum(profile:originalFilm,weights:pWeights)
        preparedScanSum=Self.prepareSpectralSum(profile:viewed,weights:xyzWeights)
        mediaWhiteXYZ = white

        // The upstream print reference uses develop_simple (NO couplers),
        // while the actual film processing uses the original DIR chemistry.
        let midFilmReference = Self.filmDensities(
            [0.184, 0.184, 0.184], film: originalFilm,
            hanatos: originalHanatos, exposureEV: 0,
            applyDIR: false
        )
        let midFilm = Self.filmDensities(
            [0.184, 0.184, 0.184], film: originalFilm,
            hanatos: originalHanatos, exposureEV: 0, applyDIR: true
        )
        let midMedium: [Double]
        if positive {
            // Original pipeline topology: positive reversal film is SCANNED
            // DIRECTLY after development. No printing medium or enlarger.
            printReference = 1.0
            midMedium = midFilm
        } else {
            let ref = Self.printRaw(
                filmDensities: midFilmReference, film: originalFilm,
                weights: pWeights, clampDensity: !useOriginalPrintOptics
            )
            if useOriginalPrintOptics {
                // Original four-mode branch in PrintingStage's midgray
                // exposure compensation. The source computes both 0 EV
                // and camera-compensated 18.4% gray using develop_simple.
                let referenceComp: [Double]
                if printOptics.printExposureCompensation {
                    let compensatedDensity = Self.filmDensities(
                        [0.184, 0.184, 0.184], film: originalFilm,
                        hanatos: originalHanatos,
                        exposureEV: cameraExposureEV,
                        applyDIR: false
                    )
                    referenceComp = Self.printRaw(
                        filmDensities: compensatedDensity,
                        film: originalFilm, weights: pWeights,
                        clampDensity: false
                    )
                } else {
                    referenceComp = ref
                }
                printReference = OriginalPrintOptics.referenceDivisor(
                    midgrayRaw: ref, compensatedRaw: referenceComp,
                    normalize: printOptics.normalizePrintExposure,
                    compensate: printOptics.printExposureCompensation
                )
            } else {
                printReference = exp(
                    ref.reduce(0.0) { $0 + log(max($1, 1e-14)) } / 3.0
                )
            }
            midMedium = Self.paperDensities(
                midFilm, film: originalFilm, paper: originalPaper,
                weights: pWeights, reference: printReference, printEV: 0.0,
                preflashRaw: opticalPreflashRaw,
                opticalPrint: useOriginalPrintOptics,
                sourceHD: sourcePaperHDCurve
            )
        }
        let midLinear = Self.scanLinear(
            midMedium, paper: viewed, weights: xyzWeights, mediaWhite: white
        )
        neutralOutputRGB = midLinear.map { max(1e-4, $0) }

        // In the original ColorReferenceService, the white/black
        // reference for printed negatives comes from printing calibrated
        // black/white densities; this mobile variant currently estimates
        // them from measured H-D endpoints and labels the UI accordingly.
        let densityMax = (0..<3).map { ch -> Double in
            let maximum = (0..<256).map { i in
                Double(viewed.densityCurves[i*3+ch])
            }.max() ?? 0
            return max(0, maximum-viewed.minimumDensity[ch])
        }
        let y0 = Self.scanPhysicalXYZ(
            densities: [0,0,0], paper: viewed, weights: xyzWeights,
            normalization: viewingNormalization
        )[1]
        let y1 = Self.scanPhysicalXYZ(
            densities: densityMax, paper: viewed, weights: xyzWeights,
            normalization: viewingNormalization
        )[1]
        scannedReferenceYBlack = min(y0, y1)
        scannedReferenceYWhite = max(y0, y1)

        // Original positive scan bypasses the enlarger. The source
        // corrects its *FILMING photon exposure*, then scans directly.
        if positive,let sourceColorReference,sourceColorReference.enabled {
            let maximum=(0..<3).map { ch in
                (0..<256).map { originalFilm.densityAt($0*3+ch) }
                    .filter({$0.isFinite}).max() ?? Double.nan
            }
            let yBlack=Self.scanPhysicalXYZ(
                densities:maximum,paper:originalFilm,
                weights:xyzWeights,normalization:viewingNormalization
            )[1]
            let yWhite=Self.scanPhysicalXYZ(
                densities:[0,0,0],paper:originalFilm,
                weights:xyzWeights,normalization:viewingNormalization
            )[1]
            let prepared=try Build87OriginalColorReference.prepare(
                settings:sourceColorReference,
                yBlack:yBlack,yWhite:yWhite
            )
            let factor=try prepared.filmingExposureFactor(
                logExposure:originalFilm.sourceExposureAxis,
                densityCurves:originalFilm.sourceDensityCurvesF64!,
                spectralBase:originalFilm.sourceBaseDensityF64!
            )
            sourceReferencePrepared=prepared
            sourceFilmingExposureFactor=factor
            sourceFilmingExposureEVOffset=log2(factor)
            correctedReferenceBlack=yBlack
            correctedReferenceWhite=yWhite
        }

        if useExposureCorrectedPrintReference {
            // Source PrintingStage.expose: film black = -grain density_min,
            // film white = raw maximum of the three measured density curves.
            // Unlike v1.2 endpoint-only calibration this runs both through
            // the film->enlarger->paper H-D response and then through the
            // CIE viewing scanner. It also inverts the H-D midgray response
            // to obtain the source-style print exposure compensation.
            let filmBlack=sourceFilmDensityMin.map { -$0 }
            let filmWhite=(0..<3).map { ch in
                (0..<256).map { originalFilm.densityAt($0*3+ch) }
                    .filter({$0.isFinite}).max() ?? Double.nan
            }
            let paperBlack:[Double]
            let paperWhite:[Double]
            if let sourceColorReference,sourceColorReference.enabled {
                // Upstream ColorReferenceService._update_cmy_black_white_references
                // deliberately invokes develop_simple on ORIGINAL MEASURED
                // paper.data.density_curves — NOT creative s023 morph.
                // It first samples the full spectral optical paper exposure
                // from film-black (-grain.density_min) and maximum film CMY.
                func sourcePaperReference(
                    _ filmDensity:[Double]
                ) throws -> [Double] {
                    let raw=Self.printRaw(
                        filmDensities:filmDensity,film:originalFilm,
                        weights:pWeights,clampDensity:false
                    )
                    let logRaw=try Build87OriginalColorReference
                        .referencePaperLogExposure(
                            raw:raw,reference:printReference,
                            preflash:opticalPreflashRaw
                        )
                    return try Build87OriginalColorReference.referencePaperDensity(
                        rawLog:logRaw,
                        logExposure:originalPaper.sourceExposureAxis,
                        densityCurves:originalPaper.sourceDensityCurvesF64!
                    )
                }
                paperBlack=try sourcePaperReference(filmBlack)
                paperWhite=try sourcePaperReference(filmWhite)
            } else {
                // Unchanged legacy approximate correction for callers
                // that explicitly select it without source calibration.
                paperBlack=Self.paperDensities(
                    filmBlack, film:originalFilm,paper:originalPaper,
                    weights:pWeights,reference:printReference,printEV:0,
                    preflashRaw:opticalPreflashRaw,
                    opticalPrint:useOriginalPrintOptics,
                    sourceHD:sourcePaperHDCurve
                )
                paperWhite=Self.paperDensities(
                    filmWhite,film:originalFilm,paper:originalPaper,
                    weights:pWeights,reference:printReference,printEV:0,
                    preflashRaw:opticalPreflashRaw,
                    opticalPrint:useOriginalPrintOptics,
                    sourceHD:sourcePaperHDCurve
                )
            }
            let measuredBlack=Self.scanPhysicalXYZ(
                densities:paperBlack,paper:originalPaper,
                weights:xyzWeights,normalization:viewingNormalization
            )[1]
            let measuredWhite=Self.scanPhysicalXYZ(
                densities:paperWhite,paper:originalPaper,
                weights:xyzWeights,normalization:viewingNormalization
            )[1]
            if let sourceColorReference,sourceColorReference.enabled {
                let prepared=try Build87OriginalColorReference.prepare(
                    settings:sourceColorReference,
                    yBlack:measuredBlack,yWhite:measuredWhite
                )
                let factor=try prepared.printExposureFactor(
                    logExposure:originalPaper.sourceExposureAxis,
                    densityCurves:originalPaper.sourceDensityCurvesF64!,
                    spectralBase:originalPaper.sourceBaseDensityF64!
                )
                sourceReferencePrepared=prepared
                correctedPrintExposureEV=log2(factor)
                correctedReferenceBlack=measuredBlack
                correctedReferenceWhite=measuredWhite
            } else if let correction=OriginalPrintReference.apply(
                yBlack:measuredBlack,yWhite:measuredWhite,
                logExposure:originalPaper.logExposure,
                rawCurves:originalPaper.densityCurves,
                spectralBase:originalPaper.baseDensity
            ) {
                correctedPrintExposureEV=correction.exposureEV
                correctedReferenceBlack=correction.yBlack
                correctedReferenceWhite=correction.yWhite
            }
        }
    }

    static func makeCubeData(filmID: String, paperID: String,
                             exposureEV: Double, paperEV: Double,
                             size: Int = 17,
                             sourceScanner: Bool = false,
                             scannerBlackWhite: Bool = false,
                             cam16Gamut: Bool = false,
                             printReferenceCorrection: Bool = false,
                             printMorph: OriginalPrintMorph.Settings = .init(),
                             printOptics: OriginalPrintOptics.Settings = .init(),
        hanatosPrecision: OriginalHanatosResponse.Precision = .originalFloat64
    ) throws -> Data {
        guard (9...33).contains(size),
              exposureEV.isFinite, paperEV.isFinite,
              abs(exposureEV) <= 4, abs(paperEV) <= 4 else {
            throw PhysicsError.invalid("无效的光谱模拟参数")
        }
        let engine = try SpectralPhysics(
            filmID: filmID, paperID: paperID,
            sourceScanner: sourceScanner, scannerBlackWhite: scannerBlackWhite,
            cam16Gamut: cam16Gamut,
            printReferenceCorrection: printReferenceCorrection,
            printMorph: printMorph, printOptics: printOptics,
            cameraExposureEV: exposureEV,
            hanatosPrecision: hanatosPrecision
        )
        let interval = 1.0 / Double(size - 1)
        var output = [Float]()
        output.reserveCapacity(size * size * size * 4)
        // Adobe .cube / Core Image: red changes fastest, then green, blue.
        for b in 0..<size {
            for g in 0..<size {
                for r in 0..<size {
                    let rgb = engine.render(
                        [Double(r) * interval, Double(g) * interval, Double(b) * interval],
                        exposureEV: exposureEV, paperEV: paperEV
                    )
                    output.append(contentsOf: [Float(rgb[0]), Float(rgb[1]),
                                               Float(rgb[2]), 1])
                }
            }
        }
        return output.withUnsafeBufferPointer {
            Data(bytes: $0.baseAddress!, count: $0.count * MemoryLayout<Float>.size)
        }
    }

    /// Build two native CIColorCube stages:
    /// sRGB -> original Hanatos + DIR film *densities* -> optical print/scan.
    /// Unlike putting noise on final RGB, this permits a stochastic density
    /// layer between physical film development and photographic printing.
    /// Cubic interpolation is the mobile approximation to full per-pixel
    /// spectral inversion, not byte-exact source rendering.
    struct DensityStageData {
        let inputCube: Data
        let printCube: Data
        let printFloat64Nodes: [Double]  // original Double results before CI packing
        let ranges: [Double]       // normalize 3 film optical-density channels
        let size: Int
        let sublayerCubes: [Data]    // each 3D cube: source total D -> one real sublayer
        let sublayerRawMaxima: [Double] // 3 sublayers x CMY
    }

    static func makeDensityStageData(
        filmID: String, paperID: String,
        exposureEV: Double, paperEV: Double, size: Int = 17,
        sourceScanner: Bool = false, scannerBlackWhite: Bool = false,
        cam16Gamut: Bool = false,
        printReferenceCorrection: Bool = false,
        printMorph: OriginalPrintMorph.Settings = .init(),
        printOptics: OriginalPrintOptics.Settings = .init(),
        hanatosPrecision: OriginalHanatosResponse.Precision = .originalFloat64
    ) throws -> DensityStageData {
        guard (9...33).contains(size), exposureEV.isFinite, paperEV.isFinite,
              abs(exposureEV) <= 4, abs(paperEV) <= 4 else {
            throw PhysicsError.invalid("无效的胶片密度分段计算参数")
        }
        let engine = try SpectralPhysics(
            filmID: filmID, paperID: paperID,
            sourceScanner: sourceScanner, scannerBlackWhite: scannerBlackWhite,
            cam16Gamut: cam16Gamut,
            printReferenceCorrection: printReferenceCorrection,
            printMorph: printMorph, printOptics: printOptics,
            cameraExposureEV: exposureEV,
            hanatosPrecision: hanatosPrecision
        )
        let ranges = engine.film.densityMaximum.map { max(0.25, $0 + 0.25) }
        let layerMaxima = engine.film.sublayerMaxima
        let step = 1.0 / Double(size-1)
        var input = [Float]()
        var printMap = [Float]()
        var printMapDouble = [Double]()
        var sublayerMaps = [[Float]](
            repeating: [], count: 3
        )
        input.reserveCapacity(size*size*size*4)
        printMap.reserveCapacity(size*size*size*4)
        printMapDouble.reserveCapacity(size*size*size*4)
        for sub in 0..<3 {
            sublayerMaps[sub].reserveCapacity(size*size*size*4)
        }
        for b in 0..<size {
            for g in 0..<size {
                for r in 0..<size {
                    let rgb = [Double(r)*step, Double(g)*step, Double(b)*step]
                    let linear = rgb.map { decodeSRGB(clamp($0)) }
                    let density = filmDensities(
                        linear, film: engine.film, hanatos: engine.hanatos,
                        exposureEV: exposureEV
                    )
                    for channel in 0..<3 {
                        input.append(Float(clamp(density[channel]/ranges[channel])))
                    }
                    input.append(1.0)
                    let filmDensity = (0..<3).map { rgb[$0] * ranges[$0] }
                    if layerMaxima.count == 9 {
                        for layer in 0..<3 {
                            for channel in 0..<3 {
                                let measured = engine.film.layerDensity(
                                    total: filmDensity[channel],
                                    channel: channel, sublayer: layer
                                )
                                // Normalize to per-layer raw optical maxima.
                                let peak = max(
                                    1e-5,
                                    layerMaxima[layer*3+channel]
                                )
                                sublayerMaps[layer].append(
                                    Float(clamp(measured/peak))
                                )
                            }
                            sublayerMaps[layer].append(1)
                        }
                    }
                    let finalRGB = engine.scanFilmDensity(filmDensity, paperEV: paperEV)
                    printMapDouble.append(contentsOf: finalRGB + [1.0])
                    printMap.append(Float(finalRGB[0]))
                    printMap.append(Float(finalRGB[1]))
                    printMap.append(Float(finalRGB[2]))
                    printMap.append(1.0)
                }
            }
        }
        let cubeA = input.withUnsafeBufferPointer {
            Data(bytes: $0.baseAddress!, count: $0.count * MemoryLayout<Float>.size)
        }
        let cubeB = printMap.withUnsafeBufferPointer {
            Data(bytes: $0.baseAddress!, count: $0.count * MemoryLayout<Float>.size)
        }
        let layerCubes = sublayerMaps.compactMap { values -> Data? in
            guard values.count == size*size*size*4 else { return nil }
            return values.withUnsafeBufferPointer { pointer in
                Data(bytes: pointer.baseAddress!,
                     count: pointer.count * MemoryLayout<Float>.size)
            }
        }
        return DensityStageData(
            inputCube: cubeA, printCube: cubeB,
            printFloat64Nodes: printMapDouble,
            ranges: ranges, size: size,
            sublayerCubes: layerCubes,
            sublayerRawMaxima: layerMaxima
        )
    }

    /// Build source DIR spatial inputs from the SAME Hanatos raw light
    /// and measured H-D curves used by the existing nonspatial branch.
    /// The iOS spatial GPU stage acts on intermediate *film* buffers;
    /// the final printCube remains the source spectral paper/scan route.
    static func makeSpatialDIRStageData(
        filmID: String, paperID: String,
        exposureEV: Double, paperEV: Double,
        size: Int = 17, correctedSize: Int = 33,
        sourceScanner: Bool = false, scannerBlackWhite: Bool = false,
        cam16Gamut: Bool = false,
        printReferenceCorrection: Bool = false,
        printMorph: OriginalPrintMorph.Settings = .init(),
        printOptics: OriginalPrintOptics.Settings = .init(),
        hanatosPrecision: OriginalHanatosResponse.Precision = .originalFloat64
    ) throws -> SpatialDIRStage {
        guard (9...33).contains(size), (17...33).contains(correctedSize),
              exposureEV.isFinite, abs(exposureEV) <= 4 else {
            throw PhysicsError.invalid("无效的 DIR 空间显影参数")
        }
        let pair = try makeDensityStageData(
            filmID: filmID, paperID: paperID, exposureEV: exposureEV,
            paperEV: paperEV, size: size,
            sourceScanner: sourceScanner, scannerBlackWhite: scannerBlackWhite,
            cam16Gamut: cam16Gamut,
            printReferenceCorrection: printReferenceCorrection,
            printMorph: printMorph, printOptics: printOptics,
            hanatosPrecision: hanatosPrecision
        )
        let stock = try Profile(id: filmID)
        let response = try OriginalHanatosResponse(
            filmID: filmID, precision: hanatosPrecision
        )
        guard !stock.dirCorrectedCurves.isEmpty &&
              stock.dirMatrix.count == 9 else {
            throw PhysicsError.invalid("缺失原版 DIR 化学数据：" + filmID)
        }
        let logMin = Double(stock.logExposure[0])
        let span = max(1e-5,
            Double(stock.logExposure[255]) - logMin
        )
        let spans = [Double](repeating: span, count: 3)
        let step = 1.0 / Double(size - 1)
        var rawMap = [Float]()
        var initialMap = [Float]()
        var rawMapDouble = [Double]()
        var initialMapDouble = [Double]()
        rawMap.reserveCapacity(size*size*size*4)
        initialMap.reserveCapacity(size*size*size*4)
        rawMapDouble.reserveCapacity(size*size*size*4)
        initialMapDouble.reserveCapacity(size*size*size*4)

        for b in 0..<size {
            for g in 0..<size {
                for r in 0..<size {
                    let rgb = [Double(r)*step, Double(g)*step,
                               Double(b)*step]
                    let linear = rgb.map { decodeSRGB(clamp($0)) }
                    let measuredRaw = response.raw(linearRGB: linear)
                    let sourceLog=filmLogExposure(
                        raw:measuredRaw,exposureEV:exposureEV
                    )
                    for channel in 0..<3 {
                        let logE=sourceLog[channel]
                        let rawValue = clamp((logE-logMin)/span)
                        rawMapDouble.append(rawValue)
                        rawMap.append(Float(rawValue))
                        let initial = stock.curve(logE, channel: channel)
                        let initialValue = clamp(initial/pair.ranges[channel])
                        initialMapDouble.append(initialValue)
                        initialMap.append(Float(initialValue))
                    }
                    rawMap.append(1)
                    initialMap.append(1)
                    rawMapDouble.append(1)
                    initialMapDouble.append(1)
                }
            }
        }

        // After subtracting spatially diffused inhibitors, apply the
        // *original* computed pre-DIR H-D characteristic (not an RGB curve).
        let correctedStep = 1.0 / Double(correctedSize-1)
        var developed = [Float]()
        var developedDouble = [Double]()
        developed.reserveCapacity(correctedSize*correctedSize*correctedSize*4)
        developedDouble.reserveCapacity(correctedSize*correctedSize*correctedSize*4)
        for b in 0..<correctedSize {
            for g in 0..<correctedSize {
                for r in 0..<correctedSize {
                    let normalized = [
                        Double(r)*correctedStep,
                        Double(g)*correctedStep,
                        Double(b)*correctedStep
                    ]
                    for channel in 0..<3 {
                        let logE = logMin + normalized[channel]*span
                        let opticalD = stock.curve(
                            logE, channel: channel, correctedBeforeDIR: true
                        )
                        let value = clamp(opticalD/pair.ranges[channel])
                        developedDouble.append(value)
                        developed.append(Float(value))
                    }
                    developed.append(1)
                    developedDouble.append(1)
                }
            }
        }
        func cube(_ values: [Float]) -> Data {
            values.withUnsafeBufferPointer { pointer in
                Data(bytes: pointer.baseAddress!,
                     count: pointer.count * MemoryLayout<Float>.size)
            }
        }
        var stage = SpatialDIRStage(
            rawLogCube: cube(rawMap),
            initialDensityCube: cube(initialMap),
            correctedDensityCube: cube(developed),
            printCube: pair.printCube,
            sourceCubeSize: size,
            correctedCubeSize: correctedSize,
            densityRanges: pair.ranges,
            densityMaximum: stock.densityMaximum,
            logExposureSpans: spans,
            donorReceiverMatrix: stock.dirMatrix,
            positive: stock.polarity == "positive"
        )
        stage.float64OpticalNodes = .init(
            raw: rawMapDouble, initial: initialMapDouble,
            corrected: developedDouble, printed: pair.printFloat64Nodes
        )
        guard stage.valid else {
            throw PhysicsError.invalid("原版 Float64 光学 LUT 生成失败／出现非有限数")
        }
        return stage
    }

    /// Diagnostics: inspect the actual negative/reversal developed
    /// densities to compare CIColorCube source values against original maths.
    func developedFilmDensity(_ srgb: [Double], exposureEV: Double) -> [Double] {
        let linear = srgb.map { Self.decodeSRGB(Self.clamp($0)) }
        return Self.filmDensities(
            linear, film: film, hanatos: hanatos, exposureEV: exposureEV
        )
    }

    /// Encoded sRGB -> approximately measured negative and paper -> encoded sRGB.
    func render(_ srgb: [Double], exposureEV: Double, paperEV: Double) -> [Double] {
        let linear = srgb.map { Self.decodeSRGB(Self.clamp($0)) }
        let filmDensity = Self.filmDensities(
            linear, film: film, hanatos: hanatos, exposureEV: exposureEV
        )
        return scanFilmDensity(filmDensity, paperEV: paperEV)
    }

    /// After film development (and stochastic optical-density grain, if
    /// enabled), apply the original substrate-specific printing/scanning
    /// pipeline. A reversal film bypasses printing.
    /// Exact once-per-render prepared enlarger and fitted paper response.
    /// The signature contains the actual effective coefficients, not UI
    /// labels or a partial list of parameters. Used for cache dependency
    /// testing only; no persistent cache or approximate spectral LUT.
    struct PreparedSourcePaper {
        let spectral:SourcePreparedSpectralSum
        let curve:OriginalPrintMorph.SourceCurve
        let divisor:Double
        let preflash:SIMD3<Double>
        let exposure:Double
        let reciprocals:[Double]

        func density(_ cmy:[Double])throws->[Double] {
            guard cmy.count==3,cmy.allSatisfy({$0.isFinite}) else {
                throw PhysicsError.invalid("原版相纸输入密度无效")
            }
            let raw=spectral.evaluateLanes(SIMD3<Double>(cmy[0],cmy[1],cmy[2]),
                                           clampDensity:false,scan:false)
            let logE=OPTSourceOpticalTriplets.paperLogPrepared(
                raw,divisor:divisor,preflash:preflash,exposure:exposure)
            guard logE[0].isFinite,logE[1].isFinite,logE[2].isFinite else {
                throw PhysicsError.invalid("原版相纸曝光非有限")
            }
            return [develop(logE[0],0),develop(logE[1],1),develop(logE[2],2)]
        }

        @inline(__always)
        func densityLanes(_ cmy: SIMD3<Double>) throws -> SIMD3<Double> {
            guard cmy[0].isFinite, cmy[1].isFinite, cmy[2].isFinite else {
                throw PhysicsError.invalid("原版相纸输入密度无效")
            }
            let raw = spectral.evaluateLanes(cmy, clampDensity: false, scan: false)
            let logE = OPTSourceOpticalTriplets.paperLogPrepared(
                raw, divisor: divisor, preflash: preflash, exposure: exposure)
            guard logE[0].isFinite, logE[1].isFinite, logE[2].isFinite else {
                throw PhysicsError.invalid("原版相纸曝光非有限")
            }
            return SIMD3<Double>(develop(logE[0], 0), develop(logE[1], 1), develop(logE[2], 2))
        }
        @inline(__always)
        private func develop(_ x:Double,_ c:Int)->Double {
            let axis=curve.logExposure,ys=curve.channels[c]
            if x<=axis[0] {return ys[0]}
            if x>=axis[255] {return ys[255]}
            var lo=0,hi=256
            while lo<hi {
                let mid=(lo+hi)/2
                if x<axis[mid] {hi=mid} else {lo=mid+1}
            }
            let lower=lo-1
            let t=(x-axis[lower])*reciprocals[lower]
            return ys[lower]+t*(ys[lo]-ys[lower])
        }
        func signature()->[UInt64] {
            var bits=[divisor,preflash[0],preflash[1],preflash[2],exposure].map{$0.bitPattern}
            bits.append(UInt64(spectral.rows.count))
            for row in spectral.rows {
                bits.append(contentsOf:[row.base,row.dye0,row.dye1,row.dye2,
                    row.weights[0],row.weights[1],row.weights[2]].map{$0.bitPattern})
            }
            bits.append(contentsOf:curve.logExposure.map{$0.bitPattern})
            for channel in curve.channels {bits.append(contentsOf:channel.map{$0.bitPattern})}
            return bits
        }
    }

    func prepareSourcePaper(paperEV:Double)->PreparedSourcePaper? {
        guard !isPositive,useOriginalPrintOptics,useOriginalScanner,
              let curve=sourcePaperHDCurve,paperEV.isFinite,abs(paperEV)<=4 else{return nil}
        return .init(spectral:preparedPrintSum,curve:curve,
            divisor:max(printReference,1e-10),
            preflash:SIMD3<Double>(opticalPreflashRaw[0],opticalPreflashRaw[1],opticalPreflashRaw[2]),
            exposure:pow(2.0,paperEV+correctedPrintExposureEV),
            reciprocals:SourcePreparedHDIntervals.prepare(curve.logExposure))
    }

    func scanSourcePaperDensity(_ density:[Double],linear:Bool,xyz:Bool)throws->[Double] {
        guard !isPositive,useOriginalPrintOptics,useOriginalScanner,
              density.count==3,density.allSatisfy({$0.isFinite}) else {
            throw PhysicsError.invalid("原版相纸密度扫描输入无效")
        }
        let result=scanDevelopedSubstrateDensity(density,substrate:paper,
                                                sourceLinearOutput:linear,sourceXYZOutput:xyz)
        guard result.count==3,result.allSatisfy({$0.isFinite}) else {
            throw PhysicsError.invalid("原版相纸密度扫描输出无效")
        }
        return result
    }

    @inline(__always)
    func scanSourcePaperDensityLanes(
        _ density: SIMD3<Double>, linear: Bool, xyz: Bool
    ) throws -> SIMD3<Double> {
        guard !isPositive, useOriginalPrintOptics, useOriginalScanner,
              density[0].isFinite, density[1].isFinite, density[2].isFinite else {
            throw PhysicsError.invalid("原版相纸密度扫描输入无效")
        }
        let result = scanDevelopedSubstrateDensityLanes(
            density, substrate: paper,
            sourceLinearOutput: linear, sourceXYZOutput: xyz
        )
        guard result[0].isFinite, result[1].isFinite, result[2].isFinite else {
            throw PhysicsError.invalid("原版相纸密度扫描输出无效")
        }
        return result
    }

    @inline(__always)
    private func scanDevelopedSubstrateDensityLanes(
        _ resultDensity: SIMD3<Double>, substrate: Profile,
        sourceLinearOutput: Bool = false,
        sourceXYZOutput: Bool = false
    ) -> SIMD3<Double> {
        if useOriginalScanner {
            let sum = preparedScanSum.evaluateLanes(
                resultDensity, clampDensity: false, scan: true)
            var xyz = OPTSourceOpticalTriplets.finishXYZ(
                sum, normalization: viewingNormalization,
                sourceLogEpsilon: sourceOriginalXYZLogEpsilon)
            if let reference = sourceReferencePrepared {
                let corrected = reference.correctXYZAfterValidatedSpectralScan(
                    [xyz[0], xyz[1], xyz[2]])
                xyz = SIMD3<Double>(corrected[0], corrected[1], corrected[2])
            } else if useReferenceBlackWhite {
                xyz = OriginalScannerMath.correctBlackWhiteXYZLanes(
                    xyz,
                    yBlack: correctedReferenceBlack ?? scannedReferenceYBlack,
                    yWhite: correctedReferenceWhite ?? scannedReferenceYWhite
                )
            }
            if sourceXYZOutput { return xyz }
            let linear = OriginalScannerMath.linearSRGBLanes(
                xyz: xyz, viewing: viewingStock
            )
            let compressed: SIMD3<Double>
            if defaultCAM16Gamut {
                let c = OriginalCAM16Gamut.compress([linear[0], linear[1], linear[2]])
                compressed = SIMD3<Double>(c[0], c[1], c[2])
            } else {
                compressed = OriginalScannerMath.compressACESRGCLanes(linear)
            }
            if sourceLinearOutput { return compressed }
            if sourceOriginalXYZLogEpsilon {
                return OriginalScannerMath.sourceCCTFEncodingLanes(compressed)
            }
            return SIMD3<Double>(
                OriginalScannerMath.encodeSRGB(Self.clamp(compressed[0])),
                OriginalScannerMath.encodeSRGB(Self.clamp(compressed[1])),
                OriginalScannerMath.encodeSRGB(Self.clamp(compressed[2]))
            )
        }
        let linOutput = Self.scanLinear(
            [resultDensity[0], resultDensity[1], resultDensity[2]],
            paper: substrate, weights: scanWeights, mediaWhite: mediaWhiteXYZ
        )
        return SIMD3<Double>(
            Self.encodeSRGB(Self.clamp(linOutput[0] * (0.184 / neutralOutputRGB[0]))),
            Self.encodeSRGB(Self.clamp(linOutput[1] * (0.184 / neutralOutputRGB[1]))),
            Self.encodeSRGB(Self.clamp(linOutput[2] * (0.184 / neutralOutputRGB[2])))
        )
    }

    func scanFilmDensity(_ filmDensity: [Double], paperEV: Double,
                         sourceLinearOutput: Bool = false,
                         sourceXYZOutput: Bool = false,
                         paperStageObserver: (([Double], [Double]) -> Void)? = nil
    ) -> [Double] {
        let resultDensity: [Double]
        let substrate: Profile
        if isPositive {
            resultDensity = filmDensity
            substrate = film
        } else {
            resultDensity = Self.paperDensities(
                filmDensity, film: film, paper: paper, weights: paperWeights,
                reference: printReference,
                printEV: paperEV + correctedPrintExposureEV,
                morph: printMorphCurve,
                preflashRaw: opticalPreflashRaw,
                opticalPrint: useOriginalPrintOptics,
                sourceHD: sourcePaperHDCurve,
                paperStageObserver: paperStageObserver,
                prepared:preparedPrintSum
            )
            substrate = paper
        }
        return scanDevelopedSubstrateDensity(
            resultDensity, substrate:substrate,
            sourceLinearOutput:sourceLinearOutput,
            sourceXYZOutput:sourceXYZOutput
        )
    }

    /// Source-optical print and existing film/print scanning share EXACT
    /// same calculation, avoiding a duplicated CAM16/ACES/XYZ path.
    private func scanDevelopedSubstrateDensity(
        _ resultDensity:[Double],substrate:Profile,
        sourceLinearOutput:Bool=false,
        sourceXYZOutput:Bool=false
    ) -> [Double] {
        if useOriginalScanner {
            var xyz = Self.scanPhysicalXYZ(
                densities: resultDensity, paper: substrate,
                weights: scanWeights, normalization: viewingNormalization,
                sourceLogEpsilon:sourceOriginalXYZLogEpsilon,
                prepared:preparedScanSum
            )
            if let reference=sourceReferencePrepared {
                xyz=reference.correctXYZAfterValidatedSpectralScan(xyz)
            } else if useReferenceBlackWhite {
                xyz = OriginalScannerMath.correctBlackWhiteXYZ(
                    xyz,
                    yBlack: correctedReferenceBlack ?? scannedReferenceYBlack,
                    yWhite: correctedReferenceWhite ?? scannedReferenceYWhite
                )
            }
            // In the opt-in controlled scanner glare production path the
            // entire 2D paper XYZ image is assembled first, then the true
            // source field is added before any RGB/gamut conversion.
            if sourceXYZOutput { return xyz }
            let linear = OriginalScannerMath.linearSRGB(
                xyz: xyz, viewing: viewingStock
            )
            // Source default output option CAM16-UCS (64×720 Cmax +
            // Reinhard knees) is precomputed into a 33³ extended-gamut
            // table from the upstream Python implementation. Native
            // trilinear interpolation is an approximation between nodes.
            // ACES is the original source's supported alternative.
            let compressed = defaultCAM16Gamut
                ? OriginalCAM16Gamut.compress(linear)
                : OriginalScannerMath.compressACESRGC(linear)
            // Original ScanningStage applies lens blur/unsharp to this
            // LINEAR RGB, and encodes CCTF only after the full-frame filter.
            // All existing call sites preserve their exact old encoding.
            if sourceLinearOutput { return compressed }
            if sourceOriginalXYZLogEpsilon {
                // True source Colour RGB_to_RGB same-space Float64 roundtrip
                // before sRGB CCTF; never clamp already-source gamut output.
                return OriginalScannerMath.sourceCCTFEncoding(compressed)
            }
            // Untouched legacy optical/mobile encoded output.
            return compressed.map {
                OriginalScannerMath.encodeSRGB(Self.clamp($0))
            }
        }
        let linOutput = Self.scanLinear(
            resultDensity, paper: substrate,
            weights: scanWeights, mediaWhite: mediaWhiteXYZ
        )
        // This display neutralisation is the existing mobile approximation,
        // not the full original Python scanning/colour-reference module.
        return (0..<3).map { ch in
            let balanced = linOutput[ch] * (0.184 / neutralOutputRGB[ch])
            return Self.encodeSRGB(Self.clamp(balanced))
        }
    }

    // v1.8.22: new source-ordered WHOLE-IMAGE engine. These real optical
    // functions are called at EACH pixel; no 3D colour cube exists between
    // Hanatos, measured H-D and paper/scanner spectra. This fixes the
    // nonlinear interpolation gap left in the v1.8.21 optical LUT nodes.
    // The underlying measured profile remains Float32-packed and its
    // quantization is still explicitly NOT original source Float64.
    struct SourceSpatialFilmParams {
        let matrix: [Double]
        let densityMaximum: [Double]
        let positive: Bool
    }

    /// Upstream grain.py layer inversion uses the SAME measured 256×3×3
    /// Float64 original film curves as the H-D development engine.
    /// Distinct from the old approximate 3D colour-cube grain inputs.
    /// grain.sublayers_active=false uses 3 film-H-D channel maxima,
    /// not the sum of nine measured emulsion sublayer density maxima.
    func sourceSpatialGrainSingleLayerMaximum() throws -> [Double] {
        let source=try sourceSpatialMeasuredHDCurves()
        guard source.densityMaximum.allSatisfy({
            $0.isFinite && $0>0
        }) else {
            throw PhysicsError.invalid("源单层胶片颗粒 H-D 最大密度非法")
        }
        return source.densityMaximum
    }

    func sourceSpatialGrainLayers(usePreparedReciprocals:Bool=true) throws -> OriginalSourcePhysicalGrain.MeasuredLayers {
        let maxima=film.sublayerMaxima
        guard useOriginalScanner,
              film.sourceDensityCurvesLayersF64 != nil,
              film.sourceDensityCurvesF64 != nil,
              film.sourceLogExposureF64 != nil,
              maxima.count==9,
              maxima.allSatisfy({$0.isFinite && $0>0}) else {
            throw PhysicsError.invalid(
                "原版三亚层颗粒需要完整 Float64 原始实测密度曲线，禁止使用 Float32 LUT"
            )
        }
        // Python original fast_interp.py runs 3 channel-specific
        // np.searchsorted(x_axis, x, side='right') lookups per pixel.
        // The former Swift implementation did 9 *identical* searches
        // for each of the 3 sublayers. Precompute source Float64 axes
        // once per rendered frame, then search each channel only once.
        // Preserve non-monotonic measured H-D data, endpoint order,
        // [0,256) right-biased search and reciprocal interpolation.
        let profile=film
        let sign=profile.polarity == "positive" ? -1.0 : 1.0
        let axes=(0..<3).map { ch in
            (0..<256).map { i in
                (profile.densityAt(i*3+ch) -
                 profile.minimumDensity[ch]) * sign
            }
        }
        let reciprocals=axes.map(SourcePreparedHDIntervals.prepare)
        let layers=(0..<(256*9)).map { profile.layerAt($0) }
        func writeSourceSublayers(
            _ density:[Double],_ result:inout [Double],
            channel:Int?=nil
        ) throws {
            guard density.count==3,result.count==9,
                  density.allSatisfy({$0.isFinite}),
                  channel.map({(0..<3).contains($0)}) ?? true else {
                throw PhysicsError.invalid("原版三亚层 CMY 输入错误")
            }
            let channels=channel.map {$0..<($0+1)} ?? (0..<3)
            for ch in channels {
                let desired=density[ch]*sign
                let axis=axes[ch]
                let first:Int
                let second:Int
                let t:Double
                if desired<=axis[0] {
                    first=0;second=0;t=0
                } else if desired>=axis[255] {
                    first=255;second=255;t=0
                } else {
                    var low=0
                    var high=256
                    while low<high {
                        let mid=(low+high)/2
                        if desired<axis[mid] {high=mid}
                        else {low=mid+1}
                    }
                    first=low-1
                    second=low
                    t=SourcePreparedHDIntervals.fraction(desired,axis:axis,lower:first,
                        prepared:usePreparedReciprocals ? reciprocals[ch] : nil)
                }
                for sl in 0..<3 {
                    let li=sl*3+ch
                    let y0=layers[first*9+li]
                    let y1=layers[second*9+li]
                    result[li]=y0+t*(y1-y0)
                }
            }
        }
        let channelTables=(0..<3).map { ch in
            OriginalSourcePhysicalGrain.MeasuredLayers.ChannelTable(
                sign:sign,
                axis:axes[ch],
                reciprocals:usePreparedReciprocals ? reciprocals[ch] : nil,
                layer0:(0..<256).map { layers[$0*9+ch] },
                layer1:(0..<256).map { layers[$0*9+3+ch] },
                layer2:(0..<256).map { layers[$0*9+6+ch] }
            )
        }
        return OriginalSourcePhysicalGrain.MeasuredLayers(
            maxima:maxima,
            sublayers:{ density in
                var output=[Double](repeating:0,count:9)
                try writeSourceSublayers(density,&output)
                return output
            },
            sublayersInto:{ density,output in
                try writeSourceSublayers(density,&output)
            },
            channelSublayersInto:{ density,channel,output in
                try writeSourceSublayers(density,&output,channel:channel)
            },
            channelTables:channelTables
        )
    }

    /// Original 256-node measured film H-D data for custom DIR chemistry.
    /// Fails rather than silently reading compact mobile Float32 profiles.
    func sourceSpatialMeasuredHDCurves() throws -> (
        logExposure:[Double],normalizedDensityCurves:[Double],
        densityMaximum:[Double]
    ) {
        guard useOriginalScanner,
              film.sourceDensityCurvesF64 != nil,
              film.sourceLogExposureF64 != nil else {
            throw PhysicsError.invalid(
                "自定义 DIR 要求全部 Float64 原版实测胶片 H-D 曲线"
            )
        }
        let axis=(0..<256).map {
            film.sourceLogExposureF64![$0]
        }
        let curves=(0..<256).flatMap { i in
            (0..<3).map { ch in
                film.densityAt(i*3+ch)-film.minimumDensity[ch]
            }
        }
        let maximum=(0..<3).map { ch in
            (0..<256).reduce(-Double.infinity) {
                max($0,curves[$1*3+ch])
            }
        }
        guard (axis+curves+maximum).allSatisfy({ $0.isFinite }) else {
            throw PhysicsError.invalid("源 H-D 数值含 NaN/Inf，禁止降精度")
        }
        return (axis,curves,maximum)
    }

    func sourceSpatialFilmParameters() throws -> SourceSpatialFilmParams {
        guard useOriginalScanner &&
              (!useReferenceBlackWhite || sourceReferencePrepared != nil) &&
              !defaultCAM16Gamut,
              (isPositive || (useOriginalPrintOptics && sourcePaperHDCurve != nil)),
              film.dirCorrectedCurves.count == 768,
              film.dirMatrix.count == 9,
              film.densityMaximum.count == 3 else {
            throw PhysicsError.invalid(
                "逐像素原版光学需要 Hanatos Float64、原版 DIR、" +
                "原版 ACES 扫描及负片的原版印相 H-D；" +
                "黑白参考和 CAM16 仍需独立认证，禁止降级"
            )
        }
        return SourceSpatialFilmParams(
            matrix: film.dirMatrix,
            densityMaximum: film.densityMaximum,
            positive: isPositive
        )
    }

    struct SourceSpatialInput {
        let rawLog: [Double]
        let initialDensity: [Double]
    }

    /// Original FilmingStage._rgb_to_film_raw, after the optional
    /// full-frame RGB autoexposure, BEFORE exposure EV/boost/lens blur.
    /// Unlike the LUT path, source RGB may legitimately exceed one after
    /// auto exposure. No implicit clipping or mobile colour fallback.
    func sourceCameraRaw(
        encodedRGB:[Double],cameraEV:Double,preparedCameraScale:Double?=nil
    ) throws -> [Double] {
        guard encodedRGB.count==3,
              encodedRGB.allSatisfy({ $0.isFinite }),
              cameraEV.isFinite && abs(cameraEV)<=4 else {
            throw PhysicsError.invalid("原版自动测光后的相机 RGB 或曝光无效")
        }
        let linear: [Double]
        switch cameraInputColorSpace {
        case .sRGB: linear=encodedRGB.map { Self.decodeSRGB($0) }
        case .proPhotoLinear, .acesLinear: linear=encodedRGB
        }
        let raw: [Double]
        switch cameraRawMethod {
        case .hanatos2025:
            raw = hanatos.raw(linearRGB:linear)
        case .mallett2019:
            raw = sourceMallettRaw(linearRGB:linear)
        }
        let irradiance:[Double]
        if let scale=preparedCameraScale {
            guard scale.isFinite,scale>0,raw.allSatisfy({$0.isFinite}) else {
                throw PhysicsError.invalid("原版预计算相机倍率无效")
            }
            irradiance=raw.map {$0*scale}
        } else {
            irradiance=try Build83OriginalCameraPhoton.exposureCompensated(raw,ev:cameraEV)
        }
        guard irradiance.count==3,
              irradiance.allSatisfy({ $0.isFinite }) else {
            throw PhysicsError.invalid("原版相机 Hanatos 光子输出非有限")
        }
        return irradiance
    }

    /// Raw-stage input after global Python boost and source lens Gaussian,
    /// converting photons to log10 and applying the source film H-D.
    func sourceSpatialInputFromCameraRaw(
        _ raw:[Double],filmingReferenceScale:Double = 1.0
    ) throws -> SourceSpatialInput {
        guard raw.count==3 && raw.allSatisfy({ $0.isFinite }) else {
            throw PhysicsError.invalid("原版相机镜头后曝光数据无效")
        }
        let logRaw=try Build83OriginalCameraPhoton.logExposure(
            photons:raw,
            filmingReferenceScale:filmingReferenceScale*sourceFilmingExposureFactor
        )
        let initial=(0..<3).map {
            film.curve(logRaw[$0],channel:$0)
        }
        guard logRaw.allSatisfy({$0.isFinite}),initial.allSatisfy({$0.isFinite}) else {
            throw PhysicsError.invalid("原版镜头后 H-D 出现 Inf/NaN")
        }
        return SourceSpatialInput(
            rawLog:logRaw,initialDensity:initial
        )
    }

    /// Source camera EV and reference are constant for the entire image.
    /// Preparing this multiplier once avoids millions of identical pow calls.
    /// The exact old pow(2, cameraEV + log2(reference)) is retained.
    func prepareSourceSpatialExposureMultiplier(cameraEV:Double) throws -> Double {
        guard cameraEV.isFinite && abs(cameraEV)<=4 else {
            throw PhysicsError.invalid("源逐像素 Hanatos 输入或曝光无效")
        }
        return pow(2.0,cameraEV+sourceFilmingExposureEVOffset)
    }

    func sourceSpatialInput(
        encodedRGB: [Double], cameraEV: Double,
        preparedExposureMultiplier: Double? = nil
    ) throws -> SourceSpatialInput {
        guard encodedRGB.count == 3,
              encodedRGB.allSatisfy({ $0.isFinite }),
              cameraEV.isFinite && abs(cameraEV) <= 4 else {
            throw PhysicsError.invalid("源逐像素 Hanatos 输入或曝光无效")
        }
        let linear: [Double]
        switch cameraInputColorSpace {
        case .sRGB: linear=encodedRGB.map { Self.decodeSRGB($0) }
        case .proPhotoLinear, .acesLinear: linear=encodedRGB
        }
        let raw: [Double]
        switch cameraRawMethod {
        case .hanatos2025:
            raw = hanatos.raw(linearRGB: linear)
        case .mallett2019:
            raw = sourceMallettRaw(linearRGB: linear)
        }
        guard raw.count == 3 && raw.allSatisfy({ $0.isFinite }) else {
            throw PhysicsError.invalid("原版相机光谱重建响应非有限")
        }
        let logE: [Double]
        if let multiplier=preparedExposureMultiplier {
            logE=Self.filmLogExposure(raw:raw,multiplier:multiplier)
        } else {
            logE=Self.filmLogExposure(
                raw:raw,exposureEV:cameraEV+sourceFilmingExposureEVOffset
            )
        }
        let initial = (0..<3).map {
            film.curve(logE[$0],channel:$0)
        }
        guard logE.allSatisfy({$0.isFinite}),initial.allSatisfy({$0.isFinite}) else {
            throw PhysicsError.invalid("源胶片 H-D 输入或输出非有限")
        }
        return SourceSpatialInput(rawLog:logE,initialDensity:initial)
    }

    /// Source DirCouplersParams.active=false: return initial film H-D density;
    /// never use a corrected-before-DIR H-D curve when couplers are inactive.
    func sourceSpatialDevelopInitialLog(
        _ logRaw:[Double]
    ) throws -> [Double] {
        guard logRaw.count == 3, logRaw.allSatisfy({ $0.isFinite }) else {
            throw PhysicsError.invalid("原版非 DIR H-D 曝光无效")
        }
        let density = (0..<3).map {
            film.curve(logRaw[$0],channel:$0)
        }
        guard density.allSatisfy({ $0.isFinite }) else {
            throw PhysicsError.invalid("原版非 DIR H-D 输出非有限")
        }
        return density
    }

    func sourceSpatialDevelopCorrectedLog(
        _ logRaw: [Double]
    ) throws -> [Double] {
        guard logRaw.count == 3,
              logRaw.allSatisfy({ $0.isFinite }),
              film.dirCorrectedCurves.count == 768 else {
            throw PhysicsError.invalid("原版校正前 H-D 曲线或 DIR 曝光缺失")
        }
        let density = (0..<3).map {
            film.curve(
                logRaw[$0],channel:$0,correctedBeforeDIR:true
            )
        }
        guard density.allSatisfy({ $0.isFinite }) else {
            throw PhysicsError.invalid("原版校正前 H-D 产生非有限密度")
        }
        return density
    }

    /// Source PrintingStage._film_cmy_to_print_log_raw, followed by
    /// 10**log exposure BEFORE the full-image enlarger diffusion PSF.
    /// The per-pixel printing path still uses this same printRaw,
    /// reference, exposure and preflash formula.
    struct PreparedPrintPhotonConstants {
        let divisor:Double
        let preflash:SIMD3<Double>
        let exposure:Double
    }

    func prepareSourcePrintPhotonConstants(paperEV:Double)->PreparedPrintPhotonConstants {
        .init(divisor:max(printReference,1e-10),
              preflash:SIMD3<Double>(opticalPreflashRaw[0],opticalPreflashRaw[1],opticalPreflashRaw[2]),
              exposure:pow(2.0,paperEV+correctedPrintExposureEV))
    }

    func sourceSpatialPrintPhoton(
        filmDensity:[Double],paperEV:Double,prepared:PreparedPrintPhotonConstants?=nil
    ) throws -> [Double] {
        guard !isPositive,useOriginalPrintOptics,
              filmDensity.count==3,filmDensity.allSatisfy({ $0.isFinite }),
              paperEV.isFinite,abs(paperEV)<=4,
              sourcePaperHDCurve != nil else {
            throw PhysicsError.invalid(
                "原版放大机扩散只能接入负片→原版光学印相→相纸 H-D 链，禁止近似")
        }
        // The engine's preparedPrintSum is always present; the scalar
        // reference remains in printRaw(...prepared:nil) for regression.
        let raw=preparedPrintSum.evaluateLanes(
            SIMD3<Double>(filmDensity[0],filmDensity[1],filmDensity[2]),
            clampDensity:false,scan:false)
        let constants=prepared ?? prepareSourcePrintPhotonConstants(paperEV:paperEV)
        let sourceLog=OPTSourceOpticalTriplets.paperLogPrepared(raw,divisor:constants.divisor,
            preflash:constants.preflash,exposure:constants.exposure)
        let irradiance=[pow(10.0,sourceLog[0]),pow(10.0,sourceLog[1]),pow(10.0,sourceLog[2])]
        guard irradiance.allSatisfy({ $0.isFinite && $0>=0 }) else {
            throw PhysicsError.invalid("原版相纸曝光之前光谱 RAW 非有限")
        }
        return irradiance
    }

    /// After full-frame source print diffusion:
    ///   paper log10 photons -> fitted source CDF H-D -> ORIGINAL
    ///   scanner XYZ/ACES without a second reprint or LUT interpolation.
    func sourceSpatialScanPrintedPhoton(
        _ photon:[Double],sourceLinearOutput:Bool=false,
        sourceXYZOutput:Bool=false,
        paperStageObserver: (([Double], [Double]) -> Void)? = nil
    ) throws -> [Double] {
        guard !isPositive,useOriginalPrintOptics,
              let sourcePaperHDCurve,
              photon.count==3,
              photon.allSatisfy({$0.isFinite}) else {
            throw PhysicsError.invalid("原版放大机扩散后相纸光子或 H-D 无效")
        }
        let rawLog=photon.map { log10(max(0,$0)+1e-10) }
        let density=(0..<3).map {
            sourcePaperHDCurve.density(rawLog[$0],channel:$0)
        }
        guard density.allSatisfy({$0.isFinite}) else {
            throw PhysicsError.invalid("原版印相扩散后相纸 H-D 非有限")
        }
        // Actual production PrintingStage boundaries, not synthetic taps:
        // source log10-photon exposure and its exact 256-node H-D output.
        // This observer never recomputes or substitutes either computation.
        paperStageObserver?(rawLog,density)
        let output=scanDevelopedSubstrateDensity(
            density,substrate:paper,
            sourceLinearOutput:sourceLinearOutput,
            sourceXYZOutput:sourceXYZOutput
        )
        guard output.count==3,output.allSatisfy({$0.isFinite}) else {
            throw PhysicsError.invalid("原版印相扩散扫描输出非法")
        }
        return output
    }

    func sourceSpatialScan(
        filmDensity: [Double], paperEV: Double,
        paperStageObserver: (([Double], [Double]) -> Void)? = nil
    ) throws -> [Double] {
        guard filmDensity.count == 3,
              filmDensity.allSatisfy({ $0.isFinite }),
              paperEV.isFinite && abs(paperEV) <= 4 else {
            throw PhysicsError.invalid("原版相纸及扫描输入密度无效")
        }
        let output = scanFilmDensity(
            filmDensity,paperEV:paperEV,
            paperStageObserver:paperStageObserver
        )
        guard output.count == 3,
              output.allSatisfy({ $0.isFinite }) else {
            throw PhysicsError.invalid("原版相纸 H-D 或光谱扫描输出非有限")
        }
        return output
    }

    /// Paper/film density→original corrected XYZ BEFORE glare and gamut.
    /// Uses the EXACT scanFilmDensity printing path; only the return
    /// boundary changes. In source physical mode B/W reference and CAM16
    /// LUT are explicitly forbidden rather than silently approximated.

    // MARK: - Zero-allocation SIMD3<Double> production hot-path methods (bit-exact)

    @inline(__always)
    func sourceCameraRawLanes(
        _ encodedRGB: SIMD3<Double>, cameraEV: Double, preparedCameraScale: Double? = nil
    ) throws -> SIMD3<Double> {
        guard encodedRGB[0].isFinite, encodedRGB[1].isFinite, encodedRGB[2].isFinite,
              cameraEV.isFinite && abs(cameraEV) <= 4 else {
            throw PhysicsError.invalid("原版自动测光后的相机 RGB 或曝光无效")
        }
        let linear: SIMD3<Double>
        switch cameraInputColorSpace {
        case .sRGB:
            linear = SIMD3<Double>(
                Self.decodeSRGB(encodedRGB[0]),
                Self.decodeSRGB(encodedRGB[1]),
                Self.decodeSRGB(encodedRGB[2])
            )
        case .proPhotoLinear, .acesLinear:
            linear = encodedRGB
        }
        let raw: SIMD3<Double>
        switch cameraRawMethod {
        case .hanatos2025:
            raw = hanatos.rawLanes(linear)
        case .mallett2019:
            let m = sourceMallettRaw(linearRGB: [linear[0], linear[1], linear[2]])
            raw = SIMD3<Double>(m[0], m[1], m[2])
        }
        let scale: Double
        if let prepared = preparedCameraScale {
            guard prepared.isFinite, prepared > 0,
                  raw[0].isFinite, raw[1].isFinite, raw[2].isFinite else {
                throw PhysicsError.invalid("原版预计算相机倍率无效")
            }
            scale = prepared
        } else {
            scale = pow(2.0, cameraEV)
            guard scale.isFinite, scale > 0,
                  raw[0].isFinite, raw[1].isFinite, raw[2].isFinite else {
                throw PhysicsError.invalid("原版相机 Hanatos 光子输出非有限")
            }
        }
        let irradiance = SIMD3<Double>(raw[0] * scale, raw[1] * scale, raw[2] * scale)
        guard irradiance[0].isFinite, irradiance[1].isFinite, irradiance[2].isFinite else {
            throw PhysicsError.invalid("原版相机 Hanatos 光子输出非有限")
        }
        return irradiance
    }

    @inline(__always)
    func sourceSpatialInputFromCameraRawLanes(
        _ raw: SIMD3<Double>, filmingReferenceScale: Double = 1.0
    ) throws -> (rawLog: SIMD3<Double>, initialDensity: SIMD3<Double>) {
        guard raw[0].isFinite, raw[1].isFinite, raw[2].isFinite else {
            throw PhysicsError.invalid("原版相机镜头后曝光数据无效")
        }
        let refScale = filmingReferenceScale * sourceFilmingExposureFactor
        guard refScale.isFinite, refScale >= 0 else {
            throw PhysicsError.invalid("Build83 原版 RAW film reference 参数无效")
        }
        let a0 = raw[0] * refScale, a1 = raw[1] * refScale, a2 = raw[2] * refScale
        guard a0.isFinite, a1.isFinite, a2.isFinite else {
            throw PhysicsError.invalid("Build83 source RAW reference photons overflow")
        }
        let l0 = log10(max(a0, 0.0) + 1e-10)
        let l1 = log10(max(a1, 0.0) + 1e-10)
        let l2 = log10(max(a2, 0.0) + 1e-10)
        guard l0.isFinite, l1.isFinite, l2.isFinite else {
            throw PhysicsError.invalid("Build83 source log10 photons nonfinite")
        }
        let d0 = film.curve(l0, channel: 0)
        let d1 = film.curve(l1, channel: 1)
        let d2 = film.curve(l2, channel: 2)
        guard d0.isFinite, d1.isFinite, d2.isFinite else {
            throw PhysicsError.invalid("原版镜头后 H-D 出现 Inf/NaN")
        }
        return (SIMD3<Double>(l0, l1, l2), SIMD3<Double>(d0, d1, d2))
    }

    @inline(__always)
    func sourceSpatialInputLanes(
        _ encodedRGB: SIMD3<Double>, cameraEV: Double,
        preparedExposureMultiplier: Double? = nil
    ) throws -> (rawLog: SIMD3<Double>, initialDensity: SIMD3<Double>) {
        guard encodedRGB[0].isFinite, encodedRGB[1].isFinite, encodedRGB[2].isFinite,
              cameraEV.isFinite && abs(cameraEV) <= 4 else {
            throw PhysicsError.invalid("源逐像素 Hanatos 输入或曝光无效")
        }
        let linear: SIMD3<Double>
        switch cameraInputColorSpace {
        case .sRGB:
            linear = SIMD3<Double>(
                Self.decodeSRGB(encodedRGB[0]),
                Self.decodeSRGB(encodedRGB[1]),
                Self.decodeSRGB(encodedRGB[2])
            )
        case .proPhotoLinear, .acesLinear:
            linear = encodedRGB
        }
        let raw: SIMD3<Double>
        switch cameraRawMethod {
        case .hanatos2025:
            raw = hanatos.rawLanes(linear)
        case .mallett2019:
            let m = sourceMallettRaw(linearRGB: [linear[0], linear[1], linear[2]])
            raw = SIMD3<Double>(m[0], m[1], m[2])
        }
        guard raw[0].isFinite, raw[1].isFinite, raw[2].isFinite else {
            throw PhysicsError.invalid("原版相机光谱重建响应非有限")
        }
        let multiplier = preparedExposureMultiplier ?? pow(2.0, cameraEV + sourceFilmingExposureEVOffset)
        let l0 = log10(max(0, raw[0] * multiplier) + 1e-10)
        let l1 = log10(max(0, raw[1] * multiplier) + 1e-10)
        let l2 = log10(max(0, raw[2] * multiplier) + 1e-10)
        let d0 = film.curve(l0, channel: 0)
        let d1 = film.curve(l1, channel: 1)
        let d2 = film.curve(l2, channel: 2)
        guard l0.isFinite, l1.isFinite, l2.isFinite,
              d0.isFinite, d1.isFinite, d2.isFinite else {
            throw PhysicsError.invalid("源胶片 H-D 输入或输出非有限")
        }
        return (SIMD3<Double>(l0, l1, l2), SIMD3<Double>(d0, d1, d2))
    }

    @inline(__always)
    func sourceSpatialDevelopInitialLogLanes(_ logRaw: SIMD3<Double>) throws -> SIMD3<Double> {
        guard logRaw[0].isFinite, logRaw[1].isFinite, logRaw[2].isFinite else {
            throw PhysicsError.invalid("原版非 DIR H-D 曝光无效")
        }
        let d0 = film.curve(logRaw[0], channel: 0)
        let d1 = film.curve(logRaw[1], channel: 1)
        let d2 = film.curve(logRaw[2], channel: 2)
        guard d0.isFinite, d1.isFinite, d2.isFinite else {
            throw PhysicsError.invalid("原版非 DIR H-D 输出非有限")
        }
        return SIMD3<Double>(d0, d1, d2)
    }

    @inline(__always)
    func sourceSpatialDevelopCorrectedLogLanes(_ logRaw: SIMD3<Double>) throws -> SIMD3<Double> {
        guard logRaw[0].isFinite, logRaw[1].isFinite, logRaw[2].isFinite,
              film.dirCorrectedCurves.count == 768 else {
            throw PhysicsError.invalid("原版校正前 H-D 曲线或 DIR 曝光缺失")
        }
        let d0 = film.curve(logRaw[0], channel: 0, correctedBeforeDIR: true)
        let d1 = film.curve(logRaw[1], channel: 1, correctedBeforeDIR: true)
        let d2 = film.curve(logRaw[2], channel: 2, correctedBeforeDIR: true)
        guard d0.isFinite, d1.isFinite, d2.isFinite else {
            throw PhysicsError.invalid("原版校正前 H-D 产生非有限密度")
        }
        return SIMD3<Double>(d0, d1, d2)
    }

    @inline(__always)
    func sourceSpatialPrintPhotonLanes(
        filmDensity: SIMD3<Double>, paperEV: Double,
        prepared: PreparedPrintPhotonConstants? = nil
    ) throws -> SIMD3<Double> {
        guard !isPositive, useOriginalPrintOptics,
              filmDensity[0].isFinite, filmDensity[1].isFinite, filmDensity[2].isFinite,
              paperEV.isFinite, abs(paperEV) <= 4,
              sourcePaperHDCurve != nil else {
            throw PhysicsError.invalid(
                "原版放大机扩散只能接入负片→原版光学印相→相纸 H-D 链，禁止近似")
        }
        let raw = preparedPrintSum.evaluateLanes(
            filmDensity, clampDensity: false, scan: false)
        let constants = prepared ?? prepareSourcePrintPhotonConstants(paperEV: paperEV)
        let sourceLog = OPTSourceOpticalTriplets.paperLogPrepared(
            raw, divisor: constants.divisor,
            preflash: constants.preflash, exposure: constants.exposure)
        let i0 = pow(10.0, sourceLog[0])
        let i1 = pow(10.0, sourceLog[1])
        let i2 = pow(10.0, sourceLog[2])
        guard i0.isFinite && i0 >= 0, i1.isFinite && i1 >= 0, i2.isFinite && i2 >= 0 else {
            throw PhysicsError.invalid("原版相纸曝光之前光谱 RAW 非有限")
        }
        return SIMD3<Double>(i0, i1, i2)
    }

    @inline(__always)
    func sourceSpatialScanPrintedPhotonLanes(
        _ photon: SIMD3<Double>, sourceLinearOutput: Bool = false,
        sourceXYZOutput: Bool = false
    ) throws -> SIMD3<Double> {
        guard !isPositive, useOriginalPrintOptics,
              let sourcePaperHDCurve,
              photon[0].isFinite, photon[1].isFinite, photon[2].isFinite else {
            throw PhysicsError.invalid("原版放大机扩散后相纸光子或 H-D 无效")
        }
        let l0 = log10(max(0, photon[0]) + 1e-10)
        let l1 = log10(max(0, photon[1]) + 1e-10)
        let l2 = log10(max(0, photon[2]) + 1e-10)
        let d0 = sourcePaperHDCurve.density(l0, channel: 0)
        let d1 = sourcePaperHDCurve.density(l1, channel: 1)
        let d2 = sourcePaperHDCurve.density(l2, channel: 2)
        guard d0.isFinite, d1.isFinite, d2.isFinite else {
            throw PhysicsError.invalid("原版印相扩散后相纸 H-D 非有限")
        }
        let output = scanDevelopedSubstrateDensityLanes(
            SIMD3<Double>(d0, d1, d2), substrate: paper,
            sourceLinearOutput: sourceLinearOutput,
            sourceXYZOutput: sourceXYZOutput
        )
        guard output[0].isFinite, output[1].isFinite, output[2].isFinite else {
            throw PhysicsError.invalid("原版印相扩散扫描输出非法")
        }
        return output
    }

    func sourceSpatialScanXYZ(
        filmDensity:[Double],paperEV:Double,
        paperStageObserver: (([Double], [Double]) -> Void)? = nil
    ) throws -> [Double] {
        guard useOriginalScanner,
              (!useReferenceBlackWhite || sourceReferencePrepared != nil),
              !defaultCAM16Gamut,
              filmDensity.count==3,
              filmDensity.allSatisfy({ $0.isFinite }),
              paperEV.isFinite, abs(paperEV)<=4 else {
            throw PhysicsError.invalid(
                "源扫描眩光只支持有效的原版光谱 XYZ，关闭 CAM16／黑白校准"
            )
        }
        let xyz=scanFilmDensity(
            filmDensity,paperEV:paperEV,sourceXYZOutput:true,
            paperStageObserver:paperStageObserver
        )
        guard xyz.count==3,xyz.allSatisfy({ $0.isFinite }) else {
            throw PhysicsError.invalid("原版光谱 XYZ 生成失败")
        }
        return xyz
    }

    /// True Python normalized scanner lamp XYZ, NEVER medium base white.
    func sourceSpatialScannerIlluminantXYZ() throws -> [Double] {
        guard useOriginalScanner,
              (!useReferenceBlackWhite || sourceReferencePrepared != nil),
              !defaultCAM16Gamut,
              scannerIlluminantXYZ.count==3,
              scannerIlluminantXYZ.allSatisfy({ $0.isFinite }) else {
            throw PhysicsError.invalid("原版扫描器光源 XYZ 未就绪")
        }
        return scannerIlluminantXYZ
    }

    /// Build89 original ScanningStage: return actual colour-science
    /// XYZ→LINEAR RGB BEFORE source output gamut compression. This is
    /// intentionally not the legacy ACES method below; CAM16/Open-off
    /// must receive untouched negative and overwhite linear channels.
    func sourceSpatialXYZToRawLinearRGB(_ xyz:[Double]) throws->[Double] {
        guard useOriginalScanner,!defaultCAM16Gamut,
              (!useReferenceBlackWhite ||
               sourceReferencePrepared != nil),
              xyz.count==3,xyz.allSatisfy({$0.isFinite}) else {
            throw PhysicsError.invalid(
                "原版扫描色域压缩只能接收通过实测 81 波长的 XYZ"
            )
        }
        let linear=OriginalScannerMath.linearSRGB(
            xyz:xyz,viewing:viewingStock
        )
        guard linear.count==3,
              linear.allSatisfy({$0.isFinite}) else {
            throw PhysicsError.invalid(
                "原版扫描 XYZ→线性 RGB 非有限，禁止调用近似色域"
            )
        }
        return linear
    }

    /// RGB is intentionally computed AFTER the *whole image* gets the
    /// source glare field in XYZ, before source scanner lens FIR/YVV.
    func sourceSpatialXYZToLinearRGB(_ xyz:[Double]) throws -> [Double] {
        guard useOriginalScanner,
              (!useReferenceBlackWhite || sourceReferencePrepared != nil),
              !defaultCAM16Gamut,xyz.count==3,
              xyz.allSatisfy({$0.isFinite}) else {
            throw PhysicsError.invalid("源扫描 XYZ→RGB 输入无效或色域模式未实现")
        }
        let rgb=OriginalScannerMath.compressACESRGC(
            OriginalScannerMath.linearSRGB(xyz:xyz,viewing:viewingStock)
        )
        guard rgb.count==3,rgb.allSatisfy({$0.isFinite}) else {
            throw PhysicsError.invalid("源扫描 XYZ→ACES 线性 RGB 输出非有限")
        }
        return rgb
    }

    /// True original linear RGB before scanner lens Gaussian and unsharp.
    /// Requires source optical scan, not the mobile scanner fallback.
    func sourceSpatialScanLinear(
        filmDensity:[Double],paperEV:Double,
        paperStageObserver: (([Double], [Double]) -> Void)? = nil
    ) throws -> [Double] {
        guard useOriginalScanner && !defaultCAM16Gamut else {
            throw PhysicsError.invalid(
                "原版扫描镜头 FIR/YVV 仅支持当前源 ACES 线性 RGB"
            )
        }
        let linear=scanFilmDensity(
            filmDensity,paperEV:paperEV,sourceLinearOutput:true,
            paperStageObserver:paperStageObserver
        )
        guard linear.count==3,linear.allSatisfy({ $0.isFinite }) else {
            throw PhysicsError.invalid("源扫描模糊前的真实线性 RGB 无效")
        }
        return linear
    }

    /// Stage-level numerical probe for a source positive-film scan.
    /// This runs the same native functions as scanFilmDensity and does not
    /// change the production image-rendering path or enable approximation.
    struct DirectPositiveScannerStages {
        let xyz: [Double]
        let linear: [Double]
        let compressed: [Double]
        let encoded: [Double]
    }

    /// Stage-scoped paper / movie-print scanner diagnostic. Production
    /// scanFilmDensity() uses the same scanPhysicalXYZ, linearSRGB, ACES
    /// and CCTF operations after paper development. This deliberately
    /// accepts already-developed print density: NOT negative->paper
    /// H-D/print exposure/full RAW equivalence.
    struct DirectPrintScannerStages {
        let xyz: [Double]
        let linear: [Double]
        let compressed: [Double]
        let encoded: [Double]
    }

    /// 1.8.12 source-contiguous negative film CMY -> enlarger optical
    /// raw -> log paper exposure -> source 256-node CDF H-D -> paper
    /// XYZ -> linear sRGB -> ACES -> display-encoded sRGB. This uses
    /// the same printRaw, paperDensities and scanner stages as production.
    /// Input is already developed film CMY; camera RAW/film development,
    /// spatial diffusion and default CAM16 are intentionally outside scope.
    struct SourceNegativePrintStages {
        let enlargerRaw: [Double]
        let paperLogExposure: [Double]
        let paperDensity: [Double]
        let xyz: [Double]
        let linear: [Double]
        let compressed: [Double]
        let encoded: [Double]
    }

    /// Full source-order scalar response: linear sRGB → original Hanatos
    /// camera response → original negative H-D/DIR → optical paper/scan RGB.
    /// No spatial/grain/Numba/whole-image certification.
    struct SourceCameraFilmPrintStages {
        let hanatosRaw:[Double]
        let filmLogRaw:[Double]
        let developed:SourceFilmDIRPrintStages
    }

    func sourceCameraFilmPrintStages(
        linearRGB:[Double],cameraEV:Double,paperEV:Double
    ) throws -> SourceCameraFilmPrintStages {
        guard !isPositive,linearRGB.count==3,
              linearRGB.allSatisfy({ $0.isFinite && $0>=0 && $0<=1 }),
              cameraEV.isFinite,abs(cameraEV)<=4 else {
            throw PhysicsError.invalid("Hanatos 相机曝光源诊断需有限线性 RGB/EV")
        }
        let raw=hanatos.raw(linearRGB:linearRGB)
        guard raw.count==3 && raw.allSatisfy({ $0.isFinite }) else {
            throw PhysicsError.invalid("原版 Hanatos 曝光包含 NaN/Inf")
        }
        let logRaw=Self.filmLogExposure(raw:raw,exposureEV:cameraEV)
        let developed=try sourceFilmDIRPrintStages(logRaw,paperEV:paperEV)
        let production=Self.filmDensities(
            linearRGB,film:film,hanatos:hanatos,exposureEV:cameraEV
        )
        guard zip(production,developed.filmDIR.developedDensity)
            .allSatisfy({ abs($0.0-$0.1)<1e-12 }) else {
            throw PhysicsError.invalid("Hanatos 分段与生产显影输出不一致")
        }
        return SourceCameraFilmPrintStages(
            hanatosRaw:raw,filmLogRaw:logRaw,developed:developed
        )
    }

    /// Contiguous source stage from already-computed CAMERA FILM log10 RAW
    /// exposure through original measured negative H-D, non-spatial DIR,
    /// source enlarger, fitted paper H-D, print scan and encoded RGB.
    /// Traces the same developLogExposureStages/developLogExposure used by
    /// production image LUT; no second, approximate film-DIR algorithm.
    struct SourceFilmDIRPrintStages {
        let filmDIR: FilmDIRStages
        let printStages: SourceNegativePrintStages
    }

    func sourceFilmDIRPrintStages(
        _ filmLogRaw: [Double], paperEV: Double
    ) throws -> SourceFilmDIRPrintStages {
        guard !isPositive,filmLogRaw.count==3,
              filmLogRaw.allSatisfy({ $0.isFinite }) else {
            throw PhysicsError.invalid(
                "负片 H-D/DIR→印相链诊断输入需三个有限 log10 曝光分量")
        }
        let filmStages=Self.developLogExposureStages(
            filmLogRaw,film:film,applyDIR:true
        )
        let measuredByProduction=dirDevelopedDensity(logRaw:filmLogRaw)
        guard zip(filmStages.developedDensity,measuredByProduction)
            .allSatisfy({ abs($0.0-$0.1) < 1e-12 }) else {
            throw PhysicsError.invalid("负片原版 DIR 分段与生产显影路径不一致")
        }
        let printed=try sourceNegativePrintStages(
            filmStages.developedDensity,paperEV:paperEV
        )
        return SourceFilmDIRPrintStages(
            filmDIR:filmStages,printStages:printed
        )
    }

    func sourceNegativePrintStages(
        _ filmDensity: [Double], paperEV: Double
    ) throws -> SourceNegativePrintStages {
        guard !isPositive, useOriginalPrintOptics, useOriginalScanner,
              !useReferenceBlackWhite, !defaultCAM16Gamut,
              sourcePaperHDCurve != nil,
              filmDensity.count == 3,
              filmDensity.allSatisfy({ $0.isFinite }),
              paperEV.isFinite && abs(paperEV) <= 4 else {
            throw PhysicsError.invalid(
                "负片印相整链分段诊断要求原版光学＋ACES 扫描和有效 CMY 密度")
        }
        let raw = Self.printRaw(
            filmDensities: filmDensity, film: film,
            weights: paperWeights, clampDensity:false
        )
        let logE = OriginalPrintOptics.paperLogExposure(
            raw:raw, reference:printReference,
            preflash:opticalPreflashRaw,printEV:paperEV+correctedPrintExposureEV
        )
        let developed = Self.paperDensities(
            filmDensity, film:film, paper:paper, weights:paperWeights,
            reference:printReference,
            printEV:paperEV+correctedPrintExposureEV,
            morph:printMorphCurve,preflashRaw:opticalPreflashRaw,
            opticalPrint:true,sourceHD:sourcePaperHDCurve
        )
        let scan = try directPrintScannerStages(developed)
        let actualEncoded = scanFilmDensity(filmDensity,paperEV:paperEV)
        guard zip(actualEncoded,scan.encoded).allSatisfy({
            abs($0.0-$0.1) < 1e-12
        }) else {
            throw PhysicsError.invalid("原版负片整链诊断与实际生产 RGB 路径不一致")
        }
        return SourceNegativePrintStages(
            enlargerRaw:raw,paperLogExposure:logE,paperDensity:developed,
            xyz:scan.xyz,linear:scan.linear,
            compressed:scan.compressed,encoded:scan.encoded
        )
    }

    func directPrintScannerStages(
        _ paperDensity: [Double]
    ) throws -> DirectPrintScannerStages {
        guard !isPositive, useOriginalScanner, !useReferenceBlackWhite,
              !defaultCAM16Gamut, paperDensity.count == 3,
              paperDensity.allSatisfy({ $0.isFinite }) else {
            throw PhysicsError.invalid(
                "相纸扫描分段诊断仅支持负片配置、关闭黑白校准及 ACES RGC")
        }
        let xyz = Self.scanPhysicalXYZ(
            densities: paperDensity, paper: paper,
            weights: scanWeights, normalization: viewingNormalization
        )
        let linear = OriginalScannerMath.linearSRGB(
            xyz: xyz, viewing: viewingStock
        )
        let compressed = OriginalScannerMath.compressACESRGC(linear)
        let encoded = compressed.map {
            OriginalScannerMath.encodeSRGB(Self.clamp($0))
        }
        guard (xyz + linear + compressed + encoded)
            .allSatisfy({ $0.isFinite }) else {
            throw PhysicsError.invalid("相纸扫描 RGB 分段诊断产生非有限数值")
        }
        return DirectPrintScannerStages(
            xyz: xyz, linear: linear, compressed: compressed, encoded: encoded
        )
    }

    func directPositiveScannerStages(
        _ filmDensity: [Double]
    ) throws -> DirectPositiveScannerStages {
        guard isPositive, useOriginalScanner, !useReferenceBlackWhite,
              !defaultCAM16Gamut, filmDensity.count == 3,
              filmDensity.allSatisfy({ $0.isFinite }) else {
            throw PhysicsError.invalid(
                "原版 RGB 分段诊断仅支持正片直扫、关闭黑白校准、源 ACES RGC")
        }
        let xyz = Self.scanPhysicalXYZ(
            densities: filmDensity, paper: film,
            weights: scanWeights, normalization: viewingNormalization
        )
        let linear = OriginalScannerMath.linearSRGB(
            xyz: xyz, viewing: viewingStock
        )
        let compressed = OriginalScannerMath.compressACESRGC(linear)
        let encoded = compressed.map {
            OriginalScannerMath.encodeSRGB(Self.clamp($0))
        }
        guard (xyz + linear + compressed + encoded)
            .allSatisfy({ $0.isFinite }) else {
            throw PhysicsError.invalid("原版扫描 RGB 分段诊断产生非有限数值")
        }
        return DirectPositiveScannerStages(
            xyz: xyz, linear: linear, compressed: compressed,
            encoded: encoded
        )
    }

    /// Diagnostic source references, independent of any image output.
    func originalPrintCalibration() -> (yBlack:Double,yWhite:Double,ev:Double)? {
        guard let b=correctedReferenceBlack,
              let w=correctedReferenceWhite else { return nil }
        return (b,w,correctedPrintExposureEV)
    }

    func originalPrintMorphDelta(logExposure: Double, channel: Int) -> Double {
        printMorphCurve?.densityDelta(logExposure,channel:channel) ?? 0
    }

    /// Original DIR nonspatial inhibition chemistry from
    /// model/couplers.py with film-specific params_builder presets.
    /// Spatial diffusion disabled in debug.lut_mode. Keep diagnostics
    /// on EXACTLY the same native routine used by production LUT/preview.
    struct FilmDIRStages {
        let initialDensity: [Double]
        let correctedLogRaw: [Double]
        let developedDensity: [Double]
    }

    private static func developLogExposureStages(
        _ logRaw: [Double], film: Profile, applyDIR: Bool
    ) -> FilmDIRStages {
        let densityInitial=(0..<3).map { ch in
            film.curve(logRaw[ch],channel:ch)
        }
        guard applyDIR, !film.dirCorrectedCurves.isEmpty else {
            return FilmDIRStages(
                initialDensity:densityInitial,correctedLogRaw:logRaw,
                developedDensity:densityInitial
            )
        }
        // Source model/couplers.py: positive silver=dmax-D, otherwise D.
        let silver=(0..<3).map { donor -> Double in
            film.polarity == "positive"
                ? film.densityMaximum[donor]-densityInitial[donor]
                : densityInitial[donor]
        }
        // Original np.einsum('ijk,km->ijm'): donor rows, receiver columns.
        let logCorrected=(0..<3).map { receiver -> Double in
            let inhibitor=(0..<3).reduce(0.0) { total,donor in
                total+silver[donor]*film.dirMatrix[donor*3+receiver]
            }
            return logRaw[receiver]-inhibitor
        }
        let afterDIR=(0..<3).map { channel in
            film.curve(
                logCorrected[channel],channel:channel,
                correctedBeforeDIR:true
            )
        }
        return FilmDIRStages(
            initialDensity:densityInitial,correctedLogRaw:logCorrected,
            developedDensity:afterDIR
        )
    }

    private static func developLogExposure(
        _ logRaw: [Double], film: Profile, applyDIR: Bool
    ) -> [Double] {
        developLogExposureStages(
            logRaw,film:film,applyDIR:applyDIR
        ).developedDensity
    }

    /// Unit-test access to film chemistry independently of RGB/scan math.
    func dirDevelopedDensity(logRaw: [Double]) -> [Double] {
        guard logRaw.count == 3 else { return [] }
        return Self.developLogExposure(logRaw, film: film, applyDIR: true)
    }

    /// Source FilmingStage.expose ordering: raw *= 2**EV, then
    /// log10(fmax(raw,0)+1e-10). Keep production and parity identical.
    private static func filmLogExposure(
        raw: [Double], exposureEV: Double
    ) -> [Double] {
        let multiplier=pow(2.0,exposureEV)
        return filmLogExposure(raw:raw,multiplier:multiplier)
    }

    private static func filmLogExposure(
        raw: [Double], multiplier: Double
    ) -> [Double] {
        return raw.map { log10(max(0,$0*multiplier)+1e-10) }
    }

    private static func filmDensities(_ linear: [Double],
                                      film: Profile,
                                      hanatos: OriginalHanatosResponse,
                                      exposureEV: Double,
                                      applyDIR: Bool = true) -> [Double] {
        let raw = hanatos.raw(linearRGB: linear)
        return developLogExposure(
            filmLogExposure(raw:raw,exposureEV:exposureEV),
            film:film,applyDIR:applyDIR
        )
    }

    private static func prepareSpectralSum(profile:Profile,weights:[[Double]]) -> SourcePreparedSpectralSum {
        SourcePreparedSpectralSum(rows:profile.preparedScannerValidWavelengths.map { i in
            .init(base:profile.base(i),dye0:profile.dyeAbsorbance(i,0),
                  dye1:profile.dyeAbsorbance(i,1),dye2:profile.dyeAbsorbance(i,2),
                  weights:SIMD3<Double>(weights[i][0],weights[i][1],weights[i][2]))
        })
    }

    private static func printRaw(filmDensities: [Double], film: Profile,
                                 weights: [[Double]],
                                 clampDensity: Bool = true,
                                 prepared:SourcePreparedSpectralSum?=nil) -> [Double] {
        if let prepared {return prepared.evaluate(filmDensities,clampDensity:clampDensity,scan:false)}
        var raw = SIMD3<Double>(repeating:0.0)
        for i in film.preparedScannerValidWavelengths {
            // Source PrintingStage._film_cmy_to_print_log_raw calls
            // compute_density_spectral, then density_to_light. Any absent
            // CMY dye measurement makes that wavelength NaN (even NaN*0);
            // density_to_light sets its *transmitted light* to zero.
            // Previously packing null -> Float32(0) added false exposure.
            var spectralDensity = film.base(i)
            for c in 0..<3 {
                spectralDensity += film.dyeAbsorbance(i, c) * filmDensities[c]
            }
            let adjustedDensity = clampDensity ? max(0, spectralDensity) : spectralDensity
            let transmission = pow(10.0, -adjustedDensity)
            SourceSpectralTriplet.printAccumulate(&raw,weights:weights[i],
                                                  transmission:transmission)
        }
        return SourceSpectralTriplet.channels(raw)
    }

    private static func paperDensities(_ filmDensities: [Double], film: Profile,
                                       paper: Profile, weights: [[Double]],
                                       reference: Double, printEV: Double,
                                       morph: OriginalPrintMorph.PreparedCurve? = nil,
                                       preflashRaw: [Double] = [0, 0, 0],
                                       opticalPrint: Bool = false,
                                       sourceHD: OriginalPrintMorph.SourceCurve? = nil,
                                       paperStageObserver: (([Double], [Double]) -> Void)? = nil,
                                       prepared:SourcePreparedSpectralSum?=nil
    ) -> [Double] {
        // Exact prepared source path keeps the spectral sum and paper
        // log exposure in fixed-size values. Only materialize log exposure
        // if the real paper stage observer requested it.
        if opticalPrint,let prepared,let sourceHD {
            let density=SIMD3<Double>(filmDensities[0],filmDensities[1],filmDensities[2])
            let raw=prepared.evaluateLanes(density,clampDensity:false,scan:false)
            let exposure=OPTSourceOpticalTriplets.paperLog(raw,reference:reference,
                preflash:SIMD3<Double>(preflashRaw[0],preflashRaw[1],preflashRaw[2]),printEV:printEV)
            let developed=[sourceHD.density(exposure[0],channel:0),
                           sourceHD.density(exposure[1],channel:1),
                           sourceHD.density(exposure[2],channel:2)]
            if let paperStageObserver {
                paperStageObserver(SourceSpectralTriplet.channels(exposure),developed)
            }
            return developed
        }
        // Original scalar/array reference remains available via nil plan,
        // and compatibility print morphology is unchanged.
        let raw = printRaw(
            filmDensities: filmDensities, film: film, weights: weights,
            clampDensity: !opticalPrint,prepared:prepared
        )
        let originalExposure = opticalPrint
            ? OriginalPrintOptics.paperLogExposure(
                raw: raw, reference: reference, preflash: preflashRaw,
                printEV: printEV
              ) : []
        let developed=(0..<3).map { c in
            let logE = opticalPrint ? originalExposure[c]
                : log10(max(1e-14, raw[c]) / reference) +
                    printEV * 0.301029995664
            // Original printing.py: absolute source fitted 3-layer CDF,
            // sampled at 256 exposure nodes and linearly interpolated.
            // Never substitute measured curve or apply a delta in source mode.
            if opticalPrint {
                guard let sourceHD else {
                    preconditionFailure("原版相纸 CDF H-D 数据缺失")
                }
                return sourceHD.density(logE, channel:c)
            }
            let measured = paper.curve(logE, channel: c)
            guard let morph else { return measured }
            // Apply the ORIGINAL s023 CDF morphology delta on top of
            // previously verified measured H-D response. The source
            // fitted CDF baseline is not bit-identical to the measured
            // 256 sample curve, so delta is needed for zero-effect parity.
            let maximum = (0..<256).map {
                Double(paper.densityCurves[$0*3+c])
            }.max() ?? paper.minimumDensity[c]
            let limit = max(0,maximum-paper.minimumDensity[c])
            return max(0,min(limit,measured +
                morph.densityDelta(logE,channel:c)))
        }
        // Observe the ACTUAL Python-equivalent no-diffusion source
        // paper log exposure and fitted density, before any scanner work.
        // Direct-positive scan does not have a paper stage.
        if opticalPrint { paperStageObserver?(originalExposure,developed) }
        return developed
    }

    /// Source _return_callable_cmy_to_log_xyz exact spectral sum:
    /// sum_wl(viewing * CIE1931 * 10^(-film dye density)) /
    /// sum_wl(viewing * CIE1931 Ybar), before output color transforms.
    private static func scanPhysicalXYZ(
        densities: [Double], paper: Profile, weights: [[Double]],
        normalization: Double,sourceLogEpsilon:Bool=false,
        prepared:SourcePreparedSpectralSum?=nil
    ) -> [Double] {
        if let prepared {
            let sum=prepared.evaluateLanes(
                SIMD3<Double>(densities[0],densities[1],densities[2]),
                clampDensity:false,scan:true)
            let xyz=OPTSourceOpticalTriplets.finishXYZ(sum,normalization:normalization,
                                                       sourceLogEpsilon:sourceLogEpsilon)
            return SourceSpectralTriplet.channels(xyz)
        }
        var xyz = SIMD3<Double>(repeating:0.0)
        for wl in paper.preparedScannerValidWavelengths {
            var density = paper.base(wl)
            for channel in 0..<3 {
                density += paper.dyeAbsorbance(wl,channel)*densities[channel]
            }
            let transmitted = pow(10.0,-density)
            SourceSpectralTriplet.scanAccumulate(&xyz,weights:weights[wl],
                                                 transmission:transmitted)
        }
        return Build88OriginalScannerSpectrum.finishXYZ(
            SourceSpectralTriplet.channels(xyz),normalization:normalization,
            sourceLogEpsilon:sourceLogEpsilon
        )
    }

    private static func scanLinear(_ densities: [Double], paper: Profile,
                                   weights: [[Double]], mediaWhite: [Double]) -> [Double] {
        var xyz = [0.0, 0.0, 0.0]
        for i in paper.preparedScannerValidWavelengths {
            var density = paper.base(i)
            for c in 0..<3 {
                density += paper.dyeAbsorbance(i, c) * densities[c]
            }
            let trans = pow(10.0, -max(0, density))
            for c in 0..<3 { xyz[c] += trans * weights[i][c] }
        }
        // Adapt measured paper base white to display D65. This is a simple
        // white calibration, not upstream CAT16 / glare / gamut compression.
        let x = xyz[0] / max(mediaWhite[0], 1e-14) * 0.95047
        let y = xyz[1] / max(mediaWhite[1], 1e-14)
        let z = xyz[2] / max(mediaWhite[2], 1e-14) * 1.08883
        return [
            3.2406 * x - 1.5372 * y - 0.4986 * z,
           -0.9689 * x + 1.8758 * y + 0.0415 * z,
            0.0557 * x - 0.2040 * y + 1.0570 * z,
        ]
    }

    /// Unaligned-safe little-endian Float32 decode, shared by the original
    /// reference spectra compiled into GeneratedOriginalOptics.swift.
    /// Fast optics still decode the original packed Float32 constants.
    /// The exact optical mode switches every wavelength to source binary64.
    private static func readOriginalOptics(
        fast:String,source:String,count:Int,original:Bool
    ) throws -> [Double] {
        if original {
            return try readOriginalFloat64(source,count:count)
        }
        return try readOriginalFloat32(fast,count:count)
    }

    private static func readOriginalFloat64(
        _ encoded:String,count:Int
    ) throws -> [Double] {
        guard let data=Data(base64Encoded:encoded),
              data.count == count*MemoryLayout<Double>.size else {
            throw PhysicsError.invalid(
                "原版光谱 Float64 常量缺失，禁止回退 Float32"
            )
        }
        return data.withUnsafeBytes { raw in
            (0..<count).map { i in
                let word=raw.loadUnaligned(
                    fromByteOffset:i*8,as:UInt64.self
                )
                return Double(bitPattern:UInt64(littleEndian:word))
            }
        }
    }

    private static func readOriginalFloat32(_ encoded: String,
                                            count: Int) throws -> [Double] {
        guard let bytes = Data(base64Encoded: encoded),
              bytes.count == count * 4 else {
            throw PhysicsError.invalid("原版光谱参考数组数据损坏")
        }
        return bytes.withUnsafeBytes { raw in
            let data = raw.bindMemory(to: UInt8.self)
            return (0..<count).map { i in
                let j = i * 4
                let word = UInt32(data[j]) |
                    (UInt32(data[j + 1]) << 8) |
                    (UInt32(data[j + 2]) << 16) |
                    (UInt32(data[j + 3]) << 24)
                return Double(Float(bitPattern: word))
            }
        }
    }

    /// Production original Mallett 2019 raw response. The source einsum
    /// does NOT clamp negative channels here; the following film log10
    /// exposure uses max(raw,0)+1e-10. Keep that operation order intact.
    private func sourceMallettRaw(linearRGB: [Double]) -> [Double] {
        guard linearRGB.count == 3 else { return [] }
        // Original rgb_to_raw_mallett2019 explicitly calls
        // colour.RGB_to_RGB(... 'sRGB' → 'sRGB') before its spectral
        // einsum. Use its source Float64 conversion matrix from colour;
        // even same-space round trips differ from identity at ~1e-4.
        // Row-vector output order matches colour's 3×3 evaluation.
        let sourceRGB=(0..<3).map { output in
            (0..<3).reduce(0.0) { result, input in
                result + linearRGB[input] *
                    mallettSRGBConversion[input*3+output]
            }
        }
        return (0..<3).map { channel in
            (0..<3).reduce(0.0) {
                $0 + filmMatrix[channel][$1] * sourceRGB[$1]
            }
        }
    }

    /// Legacy clipped diagnostic only. Actual source production uses the
    /// original *unclipped* response method directly above.
    func mallettRaw(linearRGB: [Double]) -> [Double] {
        guard linearRGB.count == 3 else { return [] }
        return (0..<3).map { channel in
            max(0, (0..<3).reduce(0.0) {
                $0 + filmMatrix[channel][$1] * linearRGB[$1]
            })
        }
    }

    private static func clamp(_ x: Double) -> Double {
        min(1, max(0, x.isFinite ? x : 0))
    }
    private static func decodeSRGB(_ x: Double) -> Double {
        x <= 0.04045 ? x / 12.92 : pow((x + 0.055) / 1.055, 2.4)
    }
    private static func encodeSRGB(_ x: Double) -> Double {
        x <= 0.0031308 ? 12.92 * x : 1.055 * pow(x, 1.0 / 2.4) - 0.055
    }
}
