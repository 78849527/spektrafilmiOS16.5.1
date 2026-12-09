import Foundation
import CryptoKit
import CoreGraphics
import ImageIO
#if os(iOS)
import os
#endif

// BEGIN OPT_DETERMINISTIC_PIXEL_WORKERS
/// Synchronous disjoint RGB spans. No full-frame output copy, no shared
/// mutable engine state, no spatial stencil or stochastic draw in a worker.
/// The caller must supply a read-only transform; both buffers are uniquely
/// borrowed for the lifetime of concurrentPerform. Only the failure lock
/// is shared. Parent cancellation is checked at each bounded wave.
enum OPTDeterministicPixels {
    enum Failure:Error {case shape}
    typealias Transform=(Int,[Double]) throws -> (rgb:[Double],auxiliary:[Double]?)
    private final class Wave:@unchecked Sendable {
        let rgb:UnsafeMutablePointer<Double>
        let aux:UnsafeMutablePointer<Double>?
        let transform:Transform
        private let lock=NSLock()
        private var failure:(Int,Error)?
        init(rgb:UnsafeMutablePointer<Double>,aux:UnsafeMutablePointer<Double>?,
             transform:@escaping Transform) {
            self.rgb=rgb;self.aux=aux;self.transform=transform
        }
        func run(_ pixels:Range<Int>) {
            var sample=[Double](repeating:0,count:3)
            for p in pixels {
                let k=p*3
                sample[0]=rgb[k];sample[1]=rgb[k+1];sample[2]=rgb[k+2]
                do {
                    let result=try transform(p,sample)
                    guard result.rgb.count==3,
                          (aux == nil ? result.auxiliary==nil : result.auxiliary?.count==3)
                    else {throw Failure.shape}
                    for c in 0..<3 {
                        rgb[k+c]=result.rgb[c]
                        if let aux,let values=result.auxiliary {aux[k+c]=values[c]}
                    }
                } catch {
                    lock.lock()
                    if failure == nil || p<failure!.0 {failure=(p,error)}
                    lock.unlock()
                    return
                }
            }
        }
        func check() throws {
            lock.lock();defer{lock.unlock()}
            if let failure {throw failure.1}
        }
    }
    static func apply(_ rgb:inout [Double],auxiliary:inout [Double],
                      workers:Int,transform:@escaping Transform) throws {
        guard !rgb.isEmpty,rgb.count%3==0,
              auxiliary.isEmpty || auxiliary.count==rgb.count,
              (1...4).contains(workers) else {throw Failure.shape}
        let pixels=rgb.count/3
        try rgb.withUnsafeMutableBufferPointer { rb in
            try auxiliary.withUnsafeMutableBufferPointer { ab in
                guard let base=rb.baseAddress else {throw Failure.shape}
                let wave=Wave(rgb:base,aux:ab.isEmpty ? nil : ab.baseAddress,transform:transform)
                let chunk=32768
                var start=0
                while start<pixels {
                    try Task.checkCancellation()
                    let first=start
                    let end=min(pixels,first+workers*chunk)
                    DispatchQueue.concurrentPerform(iterations:workers) { worker in
                        let lo=first+worker*chunk
                        if lo<end {wave.run(lo..<min(end,lo+chunk))}
                    }
                    try wave.check()
                    try Task.checkCancellation()
                    start=end
                }
            }
        }
    }

    typealias LaneTransform = (Int, SIMD3<Double>) throws -> (rgb: SIMD3<Double>, auxiliary: SIMD3<Double>?)
    private final class LaneWave: @unchecked Sendable {
        let rgb: UnsafeMutablePointer<Double>
        let aux: UnsafeMutablePointer<Double>?
        let transform: LaneTransform
        private let lock = NSLock()
        private var nextStart = 0
        private var failure: (Int, Error)?
        init(rgb: UnsafeMutablePointer<Double>, aux: UnsafeMutablePointer<Double>?,
             transform: @escaping LaneTransform) {
            self.rgb = rgb; self.aux = aux; self.transform = transform
        }
        func nextRange(total: Int, chunk: Int) -> Range<Int>? {
            lock.lock()
            defer { lock.unlock() }
            if let f = failure, nextStart >= f.0 { return nil }
            guard nextStart < total else { return nil }
            let lo = nextStart
            let hi = min(total, lo + chunk)
            nextStart = hi
            return lo..<hi
        }
        func run(_ pixels: Range<Int>) {
            for p in pixels {
                if p & 4095 == 0 && Task.isCancelled { return }
                let k = p * 3
                let sample = SIMD3<Double>(rgb[k], rgb[k + 1], rgb[k + 2])
                do {
                    let result = try transform(p, sample)
                    if aux == nil {
                        guard result.auxiliary == nil else { throw Failure.shape }
                    } else {
                        guard let values = result.auxiliary else { throw Failure.shape }
                        aux![k] = values[0]; aux![k + 1] = values[1]; aux![k + 2] = values[2]
                    }
                    rgb[k] = result.rgb[0]; rgb[k + 1] = result.rgb[1]; rgb[k + 2] = result.rgb[2]
                } catch {
                    lock.lock()
                    if failure == nil || p < failure!.0 { failure = (p, error) }
                    lock.unlock()
                    return
                }
            }
        }
        func check() throws {
            lock.lock(); defer { lock.unlock() }
            if let failure { throw failure.1 }
        }
    }
    static func applyLanes(_ rgb: inout [Double], auxiliary: inout [Double],
                           workers: Int, transform: @escaping LaneTransform) throws {
        guard !rgb.isEmpty, rgb.count % 3 == 0,
              auxiliary.isEmpty || auxiliary.count == rgb.count,
              (1...4).contains(workers) else { throw Failure.shape }
        let pixels = rgb.count / 3
        try rgb.withUnsafeMutableBufferPointer { rb in
            try auxiliary.withUnsafeMutableBufferPointer { ab in
                guard let base = rb.baseAddress else { throw Failure.shape }
                let wave = LaneWave(rgb: base, aux: ab.isEmpty ? nil : ab.baseAddress, transform: transform)
                try Task.checkCancellation()
                if workers == 1 || pixels <= 16384 {
                    wave.run(0..<pixels)
                } else {
                    let chunk = 16384
                    DispatchQueue.concurrentPerform(iterations: workers) { _ in
                        while !Task.isCancelled, let span = wave.nextRange(total: pixels, chunk: chunk) {
                            wave.run(span)
                        }
                    }
                }
                try wave.check()
                try Task.checkCancellation()
            }
        }
    }
}
// END OPT_DETERMINISTIC_PIXEL_WORKERS

/// v1.8.22: opt-in full-source *nonlinear* optical spatial image pipeline.
/// It calls the ACTUAL Swift production Hanatos, H-D, optical enlarger,
/// s023 paper development and measured-spectrum scanner for EACH pixel.
/// Unlike the older exact-DIR path, it never creates or interpolates a
/// colour 3D LUT. Only original 2D FIR/YVV is used for spatial DIR.
/// Unsupported stochastic grain, RAW and post-scanner effects
/// remain deliberately unavailable, without a silent approximate fallback.
///
/// Remaining limits: some original measured data are Float32-packed; this
/// is not all-modules Float64 parity or source Numba stochastic emulation.
enum OriginalSourcePhysicalImage {
    enum Failure: LocalizedError {
        case invalid(String)
        var errorDescription: String? {
            if case .invalid(let message) = self { return message }
            return nil
        }
    }

    /// 13 MP is a metadata ceiling, NOT a promise of enough device memory.
    /// Unlike v1.8.23, actual process and physical memory budgets are checked
    /// before any full-size ImageIO decode. This includes the user's
    /// 3888x2592 (10.08MP) only when measured available memory permits.
    static let maximumPixels = 13_000_000
    // Build114: full-frame DIR now uses an in-place channel accumulator.
    // The original conservative 120 B/pixel was reduced by ONLY the 8 B/pixel
    // measured-array peak delta from replacing the 3-channel result array
    // with per-channel source + accumulator. Build133 removes the remaining
    // 1-channel source snapshot (8 B/px), without changing FIR/YVV order.
    // Total retained reduction against the prior 120 B/px baseline is 16.
    // Real-device RSS/Jetsam evidence is still required.
    static let estimatedPeakBytesPerPixel: UInt64 = 104
    // Full-size scanner finish requires an additional 3-channel Double
    // filtered result and two 1-channel Double Gaussian workspaces.
    static let scannerFinishExtraBytesPerPixel: UInt64 = 40
    // Controlled source glare currently retains a 3-channel Double
    // source field, full-frame filtered output and two 1-channel works.
    // Conservative peak budget; no automatic smaller-image fallback.
    static let scannerGlareExtraBytesPerPixel: UInt64 = 96
    static let cameraLensExtraBytesPerPixel: UInt64 = 40
    static let filmHalationExtraBytesPerPixel: UInt64 = 120
    static let printDiffusionExtraBytesPerPixel: UInt64 = 40

    static func validateMemoryBudget(
        width:Int,height:Int,
        additionalBytesPerPixel:UInt64=0,
        alreadyCommittedInputBytes:UInt64=0,
        physicalMemory:UInt64?=nil,
        processAvailableMemory:UInt64?=nil,
        cameraDiffusion:(settings:OriginalSourceDiffusion.Settings,pixelUM:Double)?=nil,
        paperDiffusion:(settings:OriginalSourceDiffusion.Settings,pixelUM:Double)?=nil,
        compactSequentialFFT:Bool=false,
        retainedFFTBytesPerPixel:UInt64=0,
        useRealFFT2D:Bool=false
    ) throws {
        guard width>0,height>0,width<=8192,height<=8192,
              width<=maximumPixels/height else {
            throw Failure.invalid(
                "逐像素全光学（实验）：当前最大 1300 万像素，单边不超过 8192。" +
                "禁止自动缩图或切换快速算法。"
            )
        }
        let physical=physicalMemory ?? ProcessInfo.processInfo.physicalMemory
        let headroom:UInt64?
        if let explicit=processAvailableMemory {
            headroom=explicit
        } else {
            #if os(iOS)
            headroom=UInt64(os_proc_available_memory())
            #else
            headroom=nil
            #endif
        }
        // Build91 preflight includes original reflect FFT full-frame
        // complex scratch and PSF for CAMERA and PAPER diffusion.
        // Do it before decoding or allocating photon/density frames.
        let plan=try Build91PhysicalMemory.plan(
            width:width,height:height,
            baseBytesPerPixel:estimatedPeakBytesPerPixel,
            additionalBytesPerPixel:additionalBytesPerPixel,
            physicalMemory:physical,processAvailable:headroom,
            camera:cameraDiffusion,paper:paperDiffusion,
            compactSequentialFFT:compactSequentialFFT,
            retainedFFTBytesPerPixel:retainedFFTBytesPerPixel,
            useRealFFT2D:useRealFFT2D
        )
        try Build91PhysicalMemory.validate(
            plan,alreadyCommittedInputBytes:alreadyCommittedInputBytes
        )
    }

    /// Build140: one source-of-truth for opt-in FULL-OPTICAL memory.
    /// The UI, predecode and renderer must use identical switches/FFT
    /// geometry. A peak is stage-local: camera/paper FFT work SEQUENTIALLY.
    struct MemoryEnvelope {
        let additionalBytesPerPixel: UInt64
        let compactSequentialFFT:Bool
        let phaseModel: Build106SourceMemoryLedger.PhaseModel
        let cameraDiffusion: (settings:OriginalSourceDiffusion.Settings,
                              pixelUM:Double)?
        let paperDiffusion: (settings:OriginalSourceDiffusion.Settings,
                             pixelUM:Double)?
    }

    static func memoryEnvelope(
        width:Int,height:Int,parameters:Parameters,
        stageObserver:Bool=false
    ) -> MemoryEnvelope {
        let paperActive=parameters.printDiffusion.active &&
            parameters.printDiffusion.strength>0 &&
            parameters.printDiffusion.spatialScale>0
        let cameraActive=(parameters.cameraOptics.active ||
                          parameters.filmHalation.active) &&
            parameters.cameraOptics.diffusion.active &&
            parameters.cameraOptics.diffusion.strength>0 &&
            parameters.cameraOptics.diffusion.spatialScale>0
        let pixelUM=parameters.cameraOptics.filmFormatMM * 1000.0 /
            Double(max(1,max(width,height)))
        let camera:(settings:OriginalSourceDiffusion.Settings,
                    pixelUM:Double)?=cameraActive
            ? (parameters.cameraOptics.diffusion,pixelUM) : nil
        let paper:(settings:OriginalSourceDiffusion.Settings,
                   pixelUM:Double)?=paperActive
            ? (parameters.printDiffusion,pixelUM) : nil
        let grainPixelUM=parameters.dir.referencePixelSizeUM ?? pixelUM
        let microStd=parameters.sourceGrain.microstructureNM*0.001/grainPixelUM
        let serialMicrostructureActive = !grainPixelUM.isFinite || grainPixelUM<=0 ||
            !microStd.isFinite || microStd>0.05
        let sequentialOptics = !stageObserver &&
            (!parameters.sourceGrain.active || parameters.sourceGrain.sublayersActive) &&
            parameters.sourceOutputGamut == nil && parameters.deterministicPixelWorkers==1
        let extra=Build106SourceMemoryLedger.productionAdditional(
            scannerFinish:parameters.scannerOptics.active,
            scannerGlare:parameters.scannerGlare.active &&
                parameters.scannerGlare.percent>0,
            grain:parameters.sourceGrain.active,
            grainSublayers:parameters.sourceGrain.sublayersActive,
            cameraActive:parameters.cameraOptics.active,
            cameraLens:parameters.cameraOptics.needsWholeImageBlur,
            filmHalation:parameters.filmHalation.active,
            paperDiffusion:parameters.printDiffusion.active,
            stageObserver:stageObserver,
            paperStageObserver:stageObserver &&
                !SpectralPhysics.isPositiveFilm(parameters.filmID),
            outputGamut:parameters.sourceOutputGamut != nil,
            parallelGrain:parameters.sourceGrain.useUnseededParallel,
            serialMicrostructureActive:serialMicrostructureActive,
            sequentialOptics:sequentialOptics,
            allowParallelGrainSequential:true
        )
        let phases=Build106SourceMemoryLedger.phaseModel(
            base:estimatedPeakBytesPerPixel,admittedAdditional:extra,
            scannerFinish:parameters.scannerOptics.active,
            scannerGlare:parameters.scannerGlare.active && parameters.scannerGlare.percent>0,
            grain:parameters.sourceGrain.active,
            cameraLens:parameters.cameraOptics.needsWholeImageBlur,
            filmHalation:parameters.filmHalation.active,
            paperDiffusion:parameters.printDiffusion.active,
            stageObserver:stageObserver,
            paperStageObserver:stageObserver && !SpectralPhysics.isPositiveFilm(parameters.filmID),
            parallelGrain:parameters.sourceGrain.useUnseededParallel,
            sequentialOptics:sequentialOptics,
            serialMicrostructureActive:serialMicrostructureActive,
            allowParallelGrainSequential:true
        )
        return MemoryEnvelope(
            additionalBytesPerPixel:extra,compactSequentialFFT:sequentialOptics,phaseModel:phases,
            cameraDiffusion:camera,paperDiffusion:paper
        )
    }

    /// Never replace the live 80% Jetsam gate or arbitrarily credit future
    /// scratch. The renderer may credit ONLY its already allocated RGB24 B/px.
    static func validateMemoryBudget(
        width:Int,height:Int,parameters:Parameters,
        stageObserver:Bool=false,
        alreadyCommittedInputBytes:UInt64=0,
        useRealFFT2D:Bool=false
    ) throws {
        let envelope=memoryEnvelope(
            width:width,height:height,parameters:parameters,
            stageObserver:stageObserver
        )
        try validateMemoryBudget(
            width:width,height:height,
            additionalBytesPerPixel:envelope.additionalBytesPerPixel,
            alreadyCommittedInputBytes:alreadyCommittedInputBytes,
            cameraDiffusion:envelope.cameraDiffusion,
            paperDiffusion:envelope.paperDiffusion,
            compactSequentialFFT:envelope.compactSequentialFFT,
            useRealFFT2D:useRealFFT2D
        )
    }

    /// Single-entry session, used by diagnostics and admitted reduced RAW
    /// preview only. Full-resolution preview/export remain uncached.
    /// Only the no-grain, no-camera-preoptics, negative Hanatos subset is
    /// eligible. SHA256 covers actual Float64 frame bytes, including crop
    /// and reducer output, rather than a path or mutable RAW identity.
    final class FilmDensityReuse {
        struct Key:Equatable {
            let inputSHA256:[UInt8]
            let width:Int
            let height:Int
            let filmID:String
            let colorSpace:Int
            let filmBits:[UInt64]
            let flags:[Bool]
            let referencePixelSize:UInt64?
        }
        private let lock=NSLock()
        private var entry:(Key,[Double])?
        private var generation:UInt64=0
        func lease()->UInt64 {
            lock.lock();defer{lock.unlock()}
            return generation
        }
        func hasEntry(expectedGeneration:UInt64)->Bool {
            lock.lock();defer{lock.unlock()}
            return generation==expectedGeneration && entry != nil
        }
        // The isolated full RAW diagnostic may credit this allocation.
        // Return a strong snapshot, not a guessed byte count or future release.
        func existingDensity(expectedGeneration:UInt64)->[Double]? {
            lock.lock();defer{lock.unlock()}
            return generation==expectedGeneration ? entry?.1 : nil
        }
        // Read-only exact key lookup, no change to the cache generation.
        func matchingDensity(_ key:Key,expectedGeneration:UInt64)->[Double]? {
            lock.lock();defer{lock.unlock()}
            guard generation==expectedGeneration,let entry,entry.0==key else{return nil}
            return entry.1
        }
        func takeMatchingDensity(_ key:Key,expectedGeneration:UInt64)->[Double]? {
            lock.lock();defer{lock.unlock()}
            guard generation==expectedGeneration,let entry,entry.0==key else{return nil}
            generation &+= 1
            self.entry=nil
            return entry.1
        }
        @discardableResult
        func clear(expectedGeneration:UInt64?=nil)->UInt64 {
            lock.lock();defer{lock.unlock()}
            if let expectedGeneration,expectedGeneration != generation {
                return expectedGeneration
            }
            generation &+= 1
            entry=nil
            return generation
        }
        // A single transaction per render. Invalidations or another
        // transaction prevent an older render from repopulating the cache.
        func begin(_ key:Key,expectedGeneration:UInt64?=nil)->(generation:UInt64,density:[Double]?) {
            lock.lock();defer{lock.unlock()}
            if let expectedGeneration,expectedGeneration != generation {
                return (expectedGeneration,nil)
            }
            generation &+= 1
            if let entry,entry.0==key {return (generation,entry.1)}
            entry=nil
            return (generation,nil)
        }
        func store(_ key:Key,_ density:[Double],generation expected:UInt64)->Bool {
            lock.lock();defer{lock.unlock()}
            guard generation==expected else {return false}
            entry=(key,density)
            return true
        }
    }

    static func canReuseFilmDensity(_ p:Parameters,allowSeededGrain:Bool=false)->Bool {
        // Grain remains AFTER the cache boundary. Until independent
        // device evidence exists, only the diagnostic may opt in to
        // explicitly seeded serial grain. Never cache grain output.
        let opticalEligible = (!p.cameraOptics.active && !p.filmHalation.active) ||
            (p.enableFullOpticalDensityCache &&
             (!p.sourceGrain.active || p.sourceGrain.sublayersActive) &&
             !p.sourceGrain.useUnseededParallel && p.sourceOutputGamut==nil)
        let grainEligible = !p.sourceGrain.active ||
            (allowSeededGrain && !p.sourceGrain.useUnseededParallel &&
             p.sourceGrain.numbaSeed != nil &&
             (!p.sourceGrain.useFastStats ||
              p.sourceGrain.fastStatsSeed == p.sourceGrain.numbaSeed))
        return !SpectralPhysics.isPositiveFilm(p.filmID) &&
        grainEligible &&
        opticalEligible &&
        !p.sourceColorReference.enabled && p.sourceDIR==nil &&
        p.cameraRawMethod == .hanatos2025 &&
        !p.cameraBandpass.active && !p.hanatosSourceRecompute &&
        p.sourceInputGamutAlgorithm == .xy &&
        p.deterministicPixelWorkers==1
    }

    static func filmDensityReuseKey(
        frame:OriginalSourcePixelIO.Frame,parameters:Parameters,
        allowSeededGrain:Bool=false
    ) throws -> FilmDensityReuse.Key {
        var hasher=SHA256()
        frame.rgb.withUnsafeBytes {hasher.update(bufferPointer:$0)}
        return try filmDensityReuseKey(inputSHA256:Array(hasher.finalize()),
            width:frame.width,height:frame.height,parameters:parameters,
            allowSeededGrain:allowSeededGrain)
    }

    static func filmDensityReuseKey(inputSHA256:[UInt8],width:Int,height:Int,
        parameters:Parameters,allowSeededGrain:Bool=false) throws -> FilmDensityReuse.Key {
        guard inputSHA256.count==32,width>0,height>0 else {
            throw Failure.invalid("胶片密度缓存输入摘要无效")
        }
        // Reject unsupported dependencies rather than claiming that a
        // downstream setting cannot affect a source filming calibration.
        guard canReuseFilmDensity(parameters,allowSeededGrain:allowSeededGrain) else {
            throw Failure.invalid("胶片密度复用候选仅支持无相机前级及参考校准的负片 Hanatos 串行；颗粒需单独显式受控种子诊断")
        }
        try parameters.validate()
        let space:Int
        switch parameters.cameraInputColorSpace {
        case .sRGB:space=0
        case .proPhotoLinear:space=1
        case .acesLinear:space=2
        }
        var bits=([parameters.cameraEV,parameters.cameraFilmingReferenceScale,
                   parameters.dir.diffusionRadiusScale,parameters.dir.tailWeight]
                  + parameters.sourceGrain.densityMin).map{$0.bitPattern}
        var flags=[parameters.dir.enabled,parameters.dir.sourceConvolutionEnabled,
                   parameters.sourceCouplersActive,parameters.sourceSpatialDiffusionEnabled]
        // All upstream camera optics and routed stock halation parameters
        // are keyed, including inactive settings (conservative misses).
        // No paper/scanner/particle RNG parameters enter this pre-grain key.
        if parameters.enableFullOpticalDensityCache {
            let c=parameters.cameraOptics,h=parameters.filmHalation,d=c.diffusion
            let cameraValues=[c.boostEV,c.boostRange,c.protectEV,c.lensBlurUM,c.filmFormatMM,
                d.strength,d.spatialScale,d.haloWarmth,d.coreIntensity,d.coreSize,
                d.haloIntensity,d.haloSize,d.bloomIntensity,d.bloomSize]
            let halationValues=[h.scatterAmount,h.scatterSpatialScale,h.halationAmount,
                h.halationSpatialScale,h.filmFormatMM,h.bounceDecay] +
                h.scatterCoreUM + h.scatterTailUM + h.scatterTailWeight +
                h.halationStrength + h.halationFirstSigmaUM
            bits += (cameraValues+halationValues).map{$0.bitPattern}
            bits.append(UInt64(OriginalSourceCameraOptics.Metering.allCases.firstIndex(of:c.metering)!))
            bits.append(UInt64(OriginalSourceDiffusion.Family.allCases.firstIndex(of:d.family)!))
            bits.append(UInt64(h.bounceCount))
            flags += [true,c.active,d.active,h.active,h.renormalize]
        }
        return .init(inputSHA256:inputSHA256,width:width,height:height,
            filmID:parameters.filmID,colorSpace:space,filmBits:bits,
            flags:flags,referencePixelSize:parameters.dir.referencePixelSizeUM?.bitPattern)
    }

    struct Parameters {
        let filmID: String
        let paperID: String
        let cameraEV: Double
        let paperEV: Double
        let dir: SpatialDIRSettings
        let print: OriginalPrintOptics.Settings
        let morph: OriginalPrintMorph.Settings
        /// Original DirCouplersParams.active=false bypasses BOTH chemistry
        /// and pre-DIR corrected curves. Default preserves prior production.
        var sourceCouplersActive: Bool = true
        /// Original diffusion_size_um=0 runs non-spatial DIR chemistry but
        /// skips FIR/YVV, without dividing by pixel_size_um.
        var sourceSpatialDiffusionEnabled: Bool = true
        /// Explicit original custom film DIR parameters. nil preserves the
        /// verified stock-specific original path without recalibration.
        var sourceDIR: Build84OriginalFilmDIR.RuntimeSettings? = nil
        // Separate opt-in deterministic Python source scan finishing.
        // Defaults preserve all user-validated v1.8.25 RGB and memory paths.
        var scannerOptics: OriginalSourceScannerOptics.Settings = .init()
        // OFF unless user explicitly chooses controlled *single-worker*
        // glare. This is NOT unseeded original prange equivalence.
        var scannerGlare: OriginalSourceScannerGlare.Settings = .init(active:false)
        var scannerGlareSeed: UInt32? = nil
        /// Source ScannerParams black_correction / white_correction.
        /// Default false/false preserves the v1.8.58 imaging baseline;
        /// opt-in executes source per-stock Y calibration in true XYZ.
        var sourceColorReference: Build87OriginalColorReference.Settings = .init()
        /// Exact io.output_cctf_encoding. true is the existing default
        /// (encoded display sRGB); false preserves source LINEAR RGB
        /// after gamut compression and optional scan-lens filtering.
        var sourceOutputCCTFEncoding = true
        /// Opt-in original source output gamut dispatcher. nil preserves
        /// the existing Build88 ACES and CI image behaviour. A nonnil
        /// setting receives RAW linear sRGB after true spectral XYZ;
        /// CAM16-UCS executes Float64 appearance per pixel, NOT 33³ LUT.
        var sourceOutputGamut: Build89OriginalOutputGamut.Settings? = nil
        // Original grain.py 3x3 sublayer SciPy counts + dye clouds +
        // controlled one-worker Numba microstructure + final blur.
        // OFF by default, separate from Gaussian/Metal fast grain.
        var sourceGrain: OriginalSourcePhysicalGrain.Settings = .init()
        var cameraOptics: OriginalSourceCameraOptics.Settings = .init()
        var filmHalation: OriginalSourceFilmHalation.Settings = .init()
        // Full RAW candidate only. Reduced preview and legacy diagnostics
        // keep their existing eligibility unless explicitly opted in.
        var enableFullOpticalDensityCache:Bool=false
        // Upstream SettingsParams.rgb_to_raw_method plus camera UV/IR
        // spectral bandpass; all stages remain per-pixel Double.
        var cameraRawMethod: SpectralPhysics.CameraRawMethod = .hanatos2025
        // The app's current strict 8-bit ingress is explicitly sRGB.
        // ProPhoto linear is a separate *numerical engine* source branch
        // until real ICC/raw ingress has passed independent verification.
        var cameraInputColorSpace: OriginalHanatosResponse.InputColorSpace = .sRGB
        /// Source InputGamutCompressSpec().algorithm. Default .xy unchanged.
        /// .oklch REBUILDS the original Hanatos TC LUT (not post RGB).
        var sourceInputGamutAlgorithm: Build81OriginalInputGamut.Algorithm = .xy
        var cameraBandpass: OriginalSourceCameraBandpass.Settings = .init()
        /// Build83 literal original source post-optics film-reference photon
        /// multiplier. 1.0 is an explicit uncalibrated diagnostic default;
        /// the Python source calibration service is NOT yet ported.
        var cameraFilmingReferenceScale: Double = 1.0
        /// Explicit original 81-wavelength Hanatos TC LUT full recompute,
        /// exposing the source poly4 surface even when UV/IR is off.
        var hanatosSourceRecompute: Bool = false
        // Original PrintingStage.expose: optical paper photon domain,
        // after enlarger/preflash/EV and before paper H-D.
        var printDiffusion: OriginalSourceDiffusion.Settings = .init()
        // Explicit candidate only. Production retains serial default until
        // independent device parity, performance and headroom are measured.
        var deterministicPixelWorkers:Int=1
        // Diagnostic stage selection: 1 camera, 2 H-D, 4 print/scan.
        // No production caller opts into workers > 1.
        var deterministicPixelStageMask:Int=7

        func validate() throws {
            guard (1...4).contains(deterministicPixelWorkers),
                  (1...7).contains(deterministicPixelStageMask) else {
                throw Failure.invalid("原版确定性像素线程数无效")
            }
            guard SpectralPhysics.supportedFilmIDs.contains(filmID),
                  SpectralPhysics.supportedPaperIDs.contains(paperID),
                  cameraEV.isFinite && abs(cameraEV) <= 4,
                  paperEV.isFinite && abs(paperEV) <= 4,
                  dir.enabled && dir.valid && dir.sourceConvolutionEnabled,
                  print.isValid else {
                throw Failure.invalid(
                    "原版逐像素物理模式需要有效胶片/相纸、源 DIR 和原版光学参数"
                )
            }
            if let sourceDIR {
                try sourceDIR.validate()
                guard sourceCouplersActive else {
                    throw Failure.invalid(
                        "自定义 DIR 与旧版关闭 DIR 开关冲突，请明确选择一种模式"
                    )
                }
            }
            try sourceColorReference.validate()
            if let sourceOutputGamut {
                try sourceOutputGamut.validate()
                // Source destination matrices are implemented for wide
                // output colours, but physical JPEG ICC tagging is NOT.
                // Avoid exporting P3/BT2020 numeric values as sRGB bytes.
                guard sourceOutputGamut.outputSpace == .sRGB else {
                    throw Failure.invalid(
                        "Build89 Display P3/BT.2020 数值色域算法已单独验证，" +
                        "但真实图像 ICC 与文件标记未验收，" +
                        "禁止将广色域线性 RGB 当 sRGB JPEG 导出"
                    )
                }
            }
            // Source scanning.py order is:
            // measured XYZ -> B/W Y transform -> stochastic XYZ glare
            // -> XYZ_to_RGB -> gamut -> FIR/YVV -> output CCTF.
            // Build88 source-stage tests cover the combined operations.
            try scannerOptics.validate()
            try scannerGlare.validate()
            try sourceGrain.validate()
            if scannerGlare.active && scannerGlare.percent > 0 {
                guard !SpectralPhysics.isPositiveFilm(filmID),
                      (!scannerGlare.consumesNumbaRandomness ||
                       scannerGlareSeed != nil) else {
                    throw Failure.invalid(
                        "源扫描眩光仅用于负片相纸；实际 Numba 正态抽样" +
                        "必须提供受控单线程种子；sigma<1e-6 的原版" +
                        "无随机抽样路径允许省略 seed"
                    )
                }
            }
            try cameraOptics.validate()
            try filmHalation.validate()
            try cameraBandpass.validate()
            guard cameraFilmingReferenceScale.isFinite &&
                  cameraFilmingReferenceScale >= 0 else {
                throw Failure.invalid(
                    "原版摄影黑白参考 RAW 光子倍率无效；禁止自动代入估算值"
                )
            }
            if cameraInputColorSpace != .sRGB &&
                cameraRawMethod != .hanatos2025 {
                throw Failure.invalid(
                    "原版 ProPhoto/ACES 仅在完整 Hanatos 光谱输入路径已实现，"
                    + "不支持当前 Mallett 组合"
                )
            }
            try printDiffusion.validate()
            if printDiffusion.active && printDiffusion.strength>0 &&
                printDiffusion.spatialScale>0 &&
                SpectralPhysics.isPositiveFilm(filmID) {
                throw Failure.invalid(
                    "原版放大机扩散只能用于负片相纸印相，" +
                    "正片绕过原版放大机，禁止静默应用在扫描后"
                )
            }
            // Build82: UV/IR is supported by a complete source-spectra
            // recomputation in Hanatos; backend failures remain explicit.
            if !SpectralPhysics.isPositiveFilm(filmID) && !print.enabled {
                throw Failure.invalid(
                    "负片逐像素物理模式需要启用原版放大机光学印相和相纸 H-D"
                )
            }
        }

        func createEngine() throws -> SpectralPhysics {
            try validate()
            return try SpectralPhysics(
                filmID: filmID, paperID: paperID,
                sourceScanner: true,
                scannerBlackWhite: false,
                cam16Gamut: false,
                printReferenceCorrection: false,
                printMorph: morph,
                printOptics: print,
                cameraExposureEV: cameraEV,
                hanatosPrecision: .originalFloat64,
                sourceMeasuredFloat64: true,
                cameraRawMethod: cameraRawMethod,
                cameraInputColorSpace:cameraInputColorSpace,
                cameraBandpass: cameraBandpass,
                hanatosSourceRecompute: hanatosSourceRecompute,
                sourceInputGamutAlgorithm:sourceInputGamutAlgorithm,
                sourceColorReference: sourceColorReference.enabled
                    ? sourceColorReference : nil,
                sourceFilmDensityMin: sourceGrain.densityMin
            )
        }
    }

    /// Compatibility API for existing Python image diagnostic fixtures.
    /// Large-image production calls developInPlace, which takes unique
    /// ownership of an existing ImageIO Double buffer instead of retaining
    /// the source and also allocating separate logRaw + printed frames.
    /// Device-only controlled comparison. Synthetic ACES Float64 input;
    /// no real RAW is required, nor are editor preferences changed.
    /// Untimed one-worker reference is retained for ALL timed runs, so
    /// sampled memory includes its known extra frame equally. Random
    /// stages use explicit original controlled seed and stay serial.
    static func runDeterministicDeviceComparison(
        emit:(String,[String:String])->Void
    ) throws -> Bool {
        var allPassed=true
        for scenario in ["negative_no_grain","negative_seeded_grain_and_print_diffusion"] {
            let grain=scenario != "negative_no_grain"
            let width=grain ? 512 : 1024
            let height=grain ? 384 : 768
            var print=OriginalPrintOptics.Settings(enabled:true)
            print.normalizePrintExposure=false
            print.printExposureCompensation=false
            let dir=SpatialDIRSettings(enabled:true,diffusionRadiusScale:1.0,
                tailWeight:0.06,sourceConvolutionEnabled:true)
            var params=Parameters(filmID:"kodak_portra_400",paperID:"kodak_portra_endura",
                cameraEV:0,paperEV:0,dir:dir,print:print,morph:.init())
            params.cameraInputColorSpace = .acesLinear
            params.sourceGrain.active=grain
            params.sourceGrain.numbaSeed=grain ? 8888 : nil
            params.printDiffusion.active=grain
            try validateMemoryBudget(width:width,height:height,parameters:params)
            let input=(0..<(width*height*3)).map {i in
                Double(Float(UInt16((i*137+31)%65536))/Float(65535))
            }
            emit("parallel_reference_begin",["scenario":scenario,"width":String(width),"height":String(height),
                "grain":String(grain),"printDiffusion":String(grain),"input":"fixed_linear_ACES16_promoted_to_Double"])
            var reference=OriginalSourcePixelIO.Frame(width:width,height:height,rgb:input)
            try developInPlace(&reference,parameters:params)
            // Isolate expensive stages rather than assuming all-core
            // scheduling of the whole pipeline is faster on A15.
            for (workers,mask) in [(1,7),(2,7),(4,7),(2,1),(2,2),(2,4)] {
                try Task.checkCancellation()
                params.deterministicPixelWorkers=workers
                params.deterministicPixelStageMask=mask
                let thermalBefore=ProcessInfo.processInfo.thermalState.rawValue
                emit("parallel_trial_begin",["scenario":scenario,"workers":String(workers),
                    "stageMask":String(mask)])
                var actual=OriginalSourcePixelIO.Frame(width:width,height:height,rgb:input)
                let sampler=Build133RAWMemoryLadder.RSSSampler()
                var stages=[String:String]()
                let start=ProcessInfo.processInfo.systemUptime
                sampler.start()
                do {
                    try developInPlace(&actual,parameters:params,phaseMemoryObserver:{stage in
                        stages["seconds_"+stage]=String(ProcessInfo.processInfo.systemUptime-start)
                    })
                } catch {
                    _=sampler.finish()
                    throw error
                }
                let elapsed=ProcessInfo.processInfo.systemUptime-start
                let samples=sampler.finish()
                var different=0
                var maxError=0.0
                for i in actual.rgb.indices {
                    if i & 4095 == 0 {try Task.checkCancellation()}
                    if actual.rgb[i].bitPattern != reference.rgb[i].bitPattern {different+=1}
                    maxError=max(maxError,abs(actual.rgb[i]-reference.rgb[i]))
                }
                let passed=different==0
                allPassed=allPassed && passed
                stages["scenario"]=scenario
                stages["workers"]=String(workers)
                stages["stageMask"]=String(mask)
                stages["thermalBefore"]=String(thermalBefore)
                stages["thermalAfter"]=String(ProcessInfo.processInfo.thermalState.rawValue)
                stages["seconds"]=String(elapsed)
                stages["bitMismatches"]=String(different)
                stages["maxAbsoluteError"]=String(maxError)
                stages["passed"]=String(passed)
                stages["sampledPeakPhysicalFootprintBytes"]=samples.footprint.map{String($0)} ?? "not_measured"
                stages["sampledPeakRSSBytes"]=samples.peak.map{String($0)} ?? "not_measured"
                stages["sampledLowestHeadroomBytes"]=samples.lowest.map{String($0)} ?? "not_measured"
                stages["sampleCount"]=String(samples.count)
                stages["retainedReferenceBytes"]=String(reference.rgb.count*MemoryLayout<Double>.stride)
                emit("parallel_trial_result",stages)
            }
        }
        emit("parallel_comparison_result",["passed":String(allPassed),
            "scope":"fixed_synthetic_controlled_source_not_full_RAW_or_Python_certification"])
        return allPassed
    }

    /// Fixed ACES device-only comparison, independent of user's RAW
    /// or current settings. Every trial checks actual output bits against
    /// a fresh fused render. Cache session never escapes this function.
    static func runFilmDensityReuseDeviceComparison(
        emit:(String,[String:String])->Void
    ) throws -> Bool {
        let width=1024,height=768
        let input=(0..<(width*height*3)).map { i in
            Double(Float(UInt16((i*137+31)%65536))/Float(65535))
        }
        let session=FilmDensityReuse()
        #if canImport(UIKit)
        let warning=NotificationCenter.default.addObserver(
            forName:UIApplication.didReceiveMemoryWarningNotification,
            object:nil,queue:nil) { _ in session.clear() }
        defer {NotificationCenter.default.removeObserver(warning)}
        #endif
        defer {session.clear()}
        var print=OriginalPrintOptics.Settings(enabled:true)
        print.normalizePrintExposure=false
        print.printExposureCompensation=false
        let dir=SpatialDIRSettings(enabled:true,diffusionRadiusScale:1.0,
            tailWeight:0.06,sourceConvolutionEnabled:true)
        let paper="kodak_portra_endura"
        guard let alternative=SpectralPhysics.supportedPaperIDs.sorted().first(where:{$0 != paper})
        else {throw Failure.invalid("缺少第二种原版相纸")}
        func parameters(paperID:String="kodak_portra_endura",cameraEV:Double=0,paperEV:Double=0) -> Parameters {
            var p=Parameters(filmID:"kodak_portra_400",paperID:paperID,
                cameraEV:cameraEV,paperEV:paperEV,dir:dir,print:print,morph:.init())
            p.cameraInputColorSpace = .acesLinear
            return p
        }
        var scan=parameters(paperID:alternative,paperEV:0.5)
        scan.scannerOptics.lensBlurSigma=0.5
        var changedInput=input
        changedInput[0]+=0.001
        var changedDIR=parameters(cameraEV:0.25)
        changedDIR.sourceSpatialDiffusionEnabled=false
        var trials:[(String,Parameters,[Double],Bool,Bool)]=[
            ("cold",parameters(),input,false,false),
            ("hot_paper_ev",parameters(paperEV:0.5),input,true,false),
            ("hot_paper_stock",parameters(paperID:alternative,paperEV:0.5),input,true,false),
            ("hot_scanner_lens",scan,input,true,false),
            ("miss_camera_ev",parameters(cameraEV:0.25),input,false,false),
            ("miss_DIR",changedDIR,input,false,false),
            ("miss_input",changedDIR,changedInput,false,true),
            ("miss_after_clear_during_render",changedDIR,changedInput,false,false),
            ("hot_after_rebuild",changedDIR,changedInput,true,false)
        ]
        var passedAll=true
        emit("density_reuse_begin",["width":String(width),"height":String(height),
            "scope":"fixed_synthetic_no_grain_negative_not_full_RAW",
            "cacheBytes":String(width*height*24)])
        for (name,params,pixels,expectHit,clearDuring) in trials {
            try Task.checkCancellation()
            let thermalBefore=ProcessInfo.processInfo.thermalState.rawValue
            emit("density_reuse_trial_begin",["case":name])
            var baseline=OriginalSourcePixelIO.Frame(width:width,height:height,rgb:pixels)
            let referenceStart=ProcessInfo.processInfo.systemUptime
            try developInPlace(&baseline,parameters:params)
            let referenceSeconds=ProcessInfo.processInfo.systemUptime-referenceStart
            var actual=OriginalSourcePixelIO.Frame(width:width,height:height,rgb:pixels)
            var phases=[String]()
            let sampler=Build133RAWMemoryLadder.RSSSampler()
            let start=ProcessInfo.processInfo.systemUptime
            sampler.start()
            do {
                try developInPlace(&actual,parameters:params,phaseMemoryObserver:{stage in
                    phases.append(stage)
                    if clearDuring && stage=="film_density_ready_DIR_released" {session.clear()}
                },filmDensityReuse:session)
            } catch {
                _=sampler.finish();session.clear();throw error
            }
            let elapsed=ProcessInfo.processInfo.systemUptime-start
            let samples=sampler.finish()
            var mismatch=0
            var maxError=0.0
            for i in baseline.rgb.indices {
                if i & 4095 == 0 {try Task.checkCancellation()}
                if baseline.rgb[i].bitPattern != actual.rgb[i].bitPattern {mismatch+=1}
                maxError=max(maxError,abs(baseline.rgb[i]-actual.rgb[i]))
            }
            let hit=phases.contains("film_density_cache_hit")
            let stored=phases.contains("film_density_cache_stored")
            let invalidated=phases.contains("film_density_cache_store_invalidated")
            let upstreamRan=phases.contains("camera_photons_ready")
            let pass=mismatch==0 && hit==expectHit && upstreamRan != expectHit &&
                (expectHit || (clearDuring ? invalidated && !stored : stored))
            passedAll=passedAll && pass
            emit("density_reuse_trial_result",[
                "case":name,"expectedHit":String(expectHit),"hit":String(hit),
                "stored":String(stored),"invalidated":String(invalidated),
                "upstreamRan":String(upstreamRan),"passed":String(pass),
                "bitMismatches":String(mismatch),"maxAbsoluteError":String(maxError),
                "referenceSeconds":String(referenceSeconds),"candidateSeconds":String(elapsed),
                "thermalBefore":String(thermalBefore),
                "thermalAfter":String(ProcessInfo.processInfo.thermalState.rawValue),
                "sampledPeakPhysicalFootprintBytes":samples.footprint.map{String($0)} ?? "not_measured",
                "sampledPeakRSSBytes":samples.peak.map{String($0)} ?? "not_measured",
                "sampledLowestHeadroomBytes":samples.lowest.map{String($0)} ?? "not_measured",
                "sampleCount":String(samples.count)])
        }
        trials.removeAll(keepingCapacity:false)
        // Isolated paper-density candidate: no production cache until
        // actual device evidence. Compare old observed scalar path as well.
        session.clear()
        let paperSession=FilmDensityReuse()
        defer {paperSession.clear()}
        #if canImport(UIKit)
        let paperWarning=NotificationCenter.default.addObserver(
            forName:UIApplication.didReceiveMemoryWarningNotification,
            object:nil,queue:nil) { _ in paperSession.clear() }
        defer {NotificationCenter.default.removeObserver(paperWarning)}
        #endif
        var paperScan=parameters()
        paperScan.sourceOutputCCTFEncoding=false
        var paperMorph=parameters(paperEV:0.5)
        paperMorph = Parameters(filmID:paperMorph.filmID,paperID:paperMorph.paperID,
            cameraEV:paperMorph.cameraEV,paperEV:paperMorph.paperEV,dir:paperMorph.dir,
            print:paperMorph.print,morph:.init(gamma:1.1))
        paperMorph.cameraInputColorSpace = .acesLinear
        let paperTrials:[(String,Parameters,Bool)]=[
            ("paper_cold",parameters(),false),
            ("paper_hot_CCTF",paperScan,true),
            ("paper_miss_EV",parameters(paperEV:0.5),false),
            ("paper_miss_morph",paperMorph,false),
            ("paper_hot_repeat",paperMorph,true)
        ]
        for (name,params,expectedHit) in paperTrials {
            try Task.checkCancellation()
            var baseline=OriginalSourcePixelIO.Frame(width:width,height:height,rgb:input)
            // Force the original observed scalar paper path; discard taps.
            let baseStart=ProcessInfo.processInfo.systemUptime
            try developInPlace(&baseline,parameters:params,stageDoubleObserver:{_,_ in})
            let baseSeconds=ProcessInfo.processInfo.systemUptime-baseStart
            var actual=OriginalSourcePixelIO.Frame(width:width,height:height,rgb:input)
            var phases=[String]()
            let start=ProcessInfo.processInfo.systemUptime
            try developInPlace(&actual,parameters:params,
                phaseMemoryObserver:{phases.append($0)},filmDensityReuse:session,
                paperDensityReuse:paperSession)
            let seconds=ProcessInfo.processInfo.systemUptime-start
            let mismatch=zip(baseline.rgb,actual.rgb).reduce(0){$0+($1.0.bitPattern==$1.1.bitPattern ? 0 : 1)}
            let hit=phases.contains("paper_density_cache_hit")
            let pass=mismatch==0 && hit==expectedHit &&
                (hit || phases.contains("paper_density_cache_stored"))
            passedAll=passedAll && pass
            emit("paper_density_trial_result",["case":name,"passed":String(pass),
                "hit":String(hit),"expectedHit":String(expectedHit),
                "bitMismatches":String(mismatch),"referenceSeconds":String(baseSeconds),
                "candidateSeconds":String(seconds),"referenceScope":"observed_scalar_reference_not_controlled_timing"])
        }
        paperSession.clear()
        session.clear()
        // Explicit unsupported settings must not fall back or pretend hit.
        var unsupported=parameters()
        unsupported.sourceGrain.active=true
        var probe=OriginalSourcePixelIO.Frame(width:width,height:height,rgb:input)
        do {
            try developInPlace(&probe,parameters:unsupported,filmDensityReuse:session)
            passedAll=false
            emit("density_reuse_unsupported",["rejected":"false"])
        } catch Failure.invalid(let reason) where reason.contains("胶片密度复用候选仅支持") {
            emit("density_reuse_unsupported",["rejected":"true","error":reason])
        }
        // Separate controlled grain comparison: restart from a no-grain
        // CMY cache, re-run actual RNG on EVERY render, including changes
        // to random seed and grain particle scale. Density minimum is
        // conservatively part of the key; a change must miss.
        session.clear()
        var seeded=parameters()
        seeded.sourceGrain.active=true
        seeded.sourceGrain.numbaSeed=8888
        // Deliberately exercise actual Numba lognormal at this grid.
        // This is a controlled diagnostic override, not production tuning.
        seeded.sourceGrain.microstructureNM=3000
        var seedChanged=seeded
        seedChanged.sourceGrain.numbaSeed=9999
        var particleChanged=seedChanged
        particleChanged.sourceGrain.particleScale[0]=1.8
        var fastStats=seedChanged
        fastStats.sourceGrain.useFastStats=true
        fastStats.sourceGrain.fastStatsSeed=9999
        var singleLayer=seedChanged
        singleLayer.sourceGrain.sublayersActive=false
        var minChanged=seeded
        minChanged.sourceGrain.densityMin[0]+=0.01
        let grainTrials:[(String,Parameters,Bool)]=[
            ("grain_off_cold",parameters(),false),
            ("grain_on_seeded_hit",seeded,true),
            ("grain_seed_changed_hit",seedChanged,true),
            ("grain_particle_changed_hit",particleChanged,true),
            ("grain_fast_stats_hit",fastStats,true),
            ("grain_single_layer_hit",singleLayer,true),
            ("grain_min_density_miss",minChanged,false),
            ("grain_min_density_repeat_hit",minChanged,true)
        ]
        var originalSeedOutputSHA:[UInt8]?
        for (name,params,expectedHit) in grainTrials {
            try Task.checkCancellation()
            let thermalBefore=ProcessInfo.processInfo.thermalState.rawValue
            emit("density_grain_trial_begin",["case":name])
            var baseline=OriginalSourcePixelIO.Frame(width:width,height:height,rgb:input)
            let referenceStart=ProcessInfo.processInfo.systemUptime
            try developInPlace(&baseline,parameters:params)
            let referenceSeconds=ProcessInfo.processInfo.systemUptime-referenceStart
            var actual=OriginalSourcePixelIO.Frame(width:width,height:height,rgb:input)
            let sampler=Build133RAWMemoryLadder.RSSSampler()
            var phases=[String]()
            let start=ProcessInfo.processInfo.systemUptime
            sampler.start()
            do {
                try developInPlace(&actual,parameters:params,
                    phaseMemoryObserver:{phases.append($0)},filmDensityReuse:session,
                    allowSeededGrainDensityReuse:true)
            } catch {
                _=sampler.finish();session.clear();throw error
            }
            let elapsed=ProcessInfo.processInfo.systemUptime-start
            let samples=sampler.finish()
            var mismatch=0
            var maxError=0.0
            for i in baseline.rgb.indices {
                if i & 4095 == 0 {try Task.checkCancellation()}
                if baseline.rgb[i].bitPattern != actual.rgb[i].bitPattern {mismatch+=1}
                maxError=max(maxError,abs(baseline.rgb[i]-actual.rgb[i]))
            }
            let hit=phases.contains("film_density_cache_hit")
            let stored=phases.contains("film_density_cache_stored")
            let upstreamRan=phases.contains("camera_photons_ready")
            let grainRan=phases.contains("three_sublayer_grain_ready")
            let particleRan=phases.contains("grain_particle_clouds_ready")
            var hasher=SHA256()
            actual.rgb.withUnsafeBytes {hasher.update(bufferPointer:$0)}
            let digest=Array(hasher.finalize())
            if name=="grain_on_seeded_hit" {originalSeedOutputSHA=digest}
            let seedChangedOutput = name != "grain_seed_changed_hit" ||
                (originalSeedOutputSHA != nil && originalSeedOutputSHA != digest)
            let pass=mismatch==0 && hit==expectedHit && upstreamRan != expectedHit &&
                (expectedHit || stored) && grainRan==params.sourceGrain.active &&
                (!(params.sourceGrain.active && params.sourceGrain.sublayersActive) || particleRan) &&
                seedChangedOutput
            passedAll=passedAll && pass
            emit("density_grain_trial_result",[
                "case":name,"expectedHit":String(expectedHit),"hit":String(hit),
                "upstreamRan":String(upstreamRan),"grainRan":String(grainRan),
                "particleRan":String(particleRan),"seedChangedOutput":String(seedChangedOutput),
                "bitMismatches":String(mismatch),"maxAbsoluteError":String(maxError),
                "passed":String(pass),"referenceSeconds":String(referenceSeconds),
                "candidateSeconds":String(elapsed),"thermalBefore":String(thermalBefore),
                "thermalAfter":String(ProcessInfo.processInfo.thermalState.rawValue),
                "sampledPeakPhysicalFootprintBytes":samples.footprint.map{String($0)} ?? "not_measured",
                "sampledPeakRSSBytes":samples.peak.map{String($0)} ?? "not_measured",
                "sampledLowestHeadroomBytes":samples.lowest.map{String($0)} ?? "not_measured",
                "sampleCount":String(samples.count)])
        }
        // Even explicitly opting into diagnostics cannot admit unseeded
        // parallel grain until its original random-state semantics are audited.
        var unseeded=seeded
        unseeded.sourceGrain.numbaSeed=nil
        unseeded.sourceGrain.useUnseededParallel=true
        let rejected = !canReuseFilmDensity(unseeded,allowSeededGrain:true)
        let productionStillRejects = !canReuseFilmDensity(seeded)
        passedAll=passedAll && rejected && productionStillRejects
        emit("density_grain_policy",["unseededRejected":String(rejected),
            "productionSeededRejected":String(productionStillRejects),
            "scope":"fixed_synthetic_seeded_grain_only"])
        emit("density_reuse_comparison_result",["passed":String(passedAll)])
        return passedAll
    }

    static func develop(
        _ input: OriginalSourcePixelIO.Frame,
        parameters: Parameters,
        stageDoubleObserver: ((String, [Double]) -> Void)? = nil
    ) throws -> OriginalSourcePixelIO.Frame {
        var frame=input
        try developInPlace(
            &frame,parameters:parameters,
            stageDoubleObserver:stageDoubleObserver
        )
        return frame
    }

    /// Full-resolution source photon / H-D / DIR / print / scan, reusing
    /// one mutable full-size Double RGB array for input, camera log exposure
    /// AND final encoded RGB. Full-dimension FIR and YVV remain exact:
    /// NO independent tiles, cropped Gaussian support or altered seed.
    static func developInPlace(
        _ frame: inout OriginalSourcePixelIO.Frame,
        parameters: Parameters,
        stageDoubleObserver: ((String, [Double]) -> Void)? = nil,
        phaseMemoryObserver: ((String) -> Void)? = nil,
        filmDensityReuse:FilmDensityReuse? = nil,
        filmDensityReuseLease:UInt64? = nil,
        allowSeededGrainDensityReuse:Bool = false,
        paperDensityReuse:FilmDensityReuse? = nil,
        paperDensityReuseLease:UInt64? = nil,
        requireExistingFilmDensity:Bool = false,
        consumeExistingFilmDensity:Bool = false,
        diffusionFFTWorkers:Int=1,
        reuseIdenticalDiffusionKernelRows:Bool=false,
        postDiffusionScanWorkers:Int=1,
        compactPixelWorkers:Int=1,
        useRealFFT2D:Bool=false
    ) throws {
        try Task.checkCancellation()
        try parameters.validate()
        let w=frame.width,h=frame.height
        // The already-owned input is exactly one Float64 RGB frame.
        // No credit for scratch, allocator margin or future releases.
        guard w>0,h>0,w<=maximumPixels/h,
              frame.rgb.count==w*h*3 else {
            throw Failure.invalid("Build119 已分配 RGB Double 输入尺寸不合法")
        }
        let paperLease=paperDensityReuseLease ?? paperDensityReuse?.lease()
        let reuseKey:FilmDensityReuse.Key?
        if let filmDensityReuse {
            do {reuseKey=try filmDensityReuseKey(frame:frame,parameters:parameters,
                allowSeededGrain:allowSeededGrainDensityReuse)}
            catch {filmDensityReuse.clear();throw error}
        } else {reuseKey=nil}
        // A confirmed export transfers ownership instead of retaining a second CMY.
        if consumeExistingFilmDensity {
            guard !requireExistingFilmDensity,stageDoubleObserver==nil,paperDensityReuse==nil,
                  let filmDensityReuse,let reuseKey,let filmDensityReuseLease,
                  let density=filmDensityReuse.takeMatchingDensity(reuseKey,expectedGeneration:filmDensityReuseLease),
                  density.count==frame.rgb.count,
                  density.withUnsafeBufferPointer({cache in
                      frame.rgb.withUnsafeBufferPointer {input in cache.baseAddress != input.baseAddress}
                  }) else {
                throw Failure.invalid("原尺寸导出精确密度缓存已失效；请重新确认导出")
            }
            frame.rgb=density
            phaseMemoryObserver?("export_density_cache_consumed")
        }
        let committedInputBytes=UInt64(frame.rgb.count) *
            UInt64(MemoryLayout<Double>.stride)
        // On an explicitly required full-grid hot hit, pin the exact
        // matching CMY array before sampling available memory. Its 24 B/px
        // is already included in the additive cache envelope. Never credit
        // a miss, stale lease, estimated release, or reduced-grid preview.
        var pinnedTransaction:(generation:UInt64,density:[Double]?)?
        var committedCacheBytes:UInt64=0
        if requireExistingFilmDensity {
            guard let filmDensityReuse,let reuseKey,let filmDensityReuseLease,
                  paperDensityReuse==nil,stageDoubleObserver==nil else {
                throw Failure.invalid("原尺寸热缓存诊断缺少精确缓存租约")
            }
            let transaction=filmDensityReuse.begin(reuseKey,expectedGeneration:filmDensityReuseLease)
            guard let density=transaction.density,density.count==frame.rgb.count,
                  filmDensityReuse.hasEntry(expectedGeneration:transaction.generation) else {
                throw Failure.invalid("原尺寸热缓存诊断未命中或代际失效")
            }
            // The full RAW route always creates a separate decoded RGB
            // frame. Verify distinct storage rather than counting an alias.
            let separate=density.withUnsafeBufferPointer { cache in
                frame.rgb.withUnsafeBufferPointer { input in cache.baseAddress != input.baseAddress }
            }
            guard separate else {throw Failure.invalid("原尺寸热缓存与输入缓冲别名")}
            pinnedTransaction=transaction
            committedCacheBytes=UInt64(density.count)*UInt64(MemoryLayout<Double>.stride)
            phaseMemoryObserver?("full_density_committed_cache_verified")
        }
        let activePrintDiffusion=parameters.printDiffusion.active &&
            parameters.printDiffusion.strength>0 &&
            parameters.printDiffusion.spatialScale>0
        let controlledScannerGlare=parameters.scannerGlare.active &&
            parameters.scannerGlare.percent>0
        let controlledFilmGrain=parameters.sourceGrain.active
        let envelope=memoryEnvelope(
            width:w,height:h,parameters:parameters,
            stageObserver:stageDoubleObserver != nil)
        let compactCache=parameters.enableFullOpticalDensityCache &&
            filmDensityReuse != nil && !consumeExistingFilmDensity && paperDensityReuse==nil && envelope.compactSequentialFFT
        let compactOptics=(filmDensityReuse==nil || compactCache || consumeExistingFilmDensity) && envelope.compactSequentialFFT
        if diffusionFFTWorkers != 1 || reuseIdenticalDiffusionKernelRows {
            let maxFFTWorkers = useRealFFT2D ? 4 : 2
            guard (1...maxFFTWorkers).contains(diffusionFFTWorkers),
                  compactOptics,filmDensityReuse==nil,paperDensityReuse==nil,
                  stageDoubleObserver==nil else {
                throw Failure.invalid("原尺寸 FFT 候选要求独立紧凑 Float64 光学路径")
            }
        }
        // Only the independent per-pixel paper H-D / scan after FFT.
        // Do not select the older global multi-worker memory envelope:
        // this reuses the existing RGB buffer and no auxiliary image.
        guard postDiffusionScanWorkers==1 || ((2...4).contains(postDiffusionScanWorkers) &&
              compactOptics && activePrintDiffusion && filmDensityReuse==nil &&
              paperDensityReuse==nil && stageDoubleObserver==nil) else {
            throw Failure.invalid("印相后扫描候选需要独立紧凑 Float64 印相扩散路径")
        }
        // Independent RGB spans reuse existing input/inhibitor storage.
        // No new full-frame intermediate, RNG or spatial convolution in workers.
        guard compactPixelWorkers==1 || ((2...4).contains(compactPixelWorkers) &&
              compactOptics && filmDensityReuse==nil &&
              paperDensityReuse==nil && stageDoubleObserver==nil &&
              parameters.deterministicPixelWorkers==1) else {
            throw Failure.invalid("双核 H-D 候选需要独立紧凑 Float64 光学路径")
        }
        // Recheck actual headroom immediately before a stage allocates
        // large buffers. Include potential COW and conservative per-stage
        // reserve; source RGB is already resident. No hidden downgrade.
        func admitPhase(_ name:String,_ extraBPP:UInt64)throws {
            guard compactOptics else{return}
            #if os(iOS)
            let live=UInt64(os_proc_available_memory())
            let need=UInt64(w)*UInt64(h)*extraBPP
            guard live>0,need<=(live/10)*8 else {
                throw Failure.invalid("原版光学阶段 \(name) 内存不足：尚需 \(need/1_000_000) MB，可分配 \(live/1_000_000) MB；不降级")
            }
            #endif
            phaseMemoryObserver?("phase_admitted_\(name)")
        }
        let capturePaperStages=stageDoubleObserver != nil &&
            !SpectralPhysics.isPositiveFilm(parameters.filmID)
        // Build140: exactly the same feature/FFT envelope as RAW
        // predecode and export admission, with ONLY the existing input
        // Float64 frame counted as already committed.
        if paperDensityReuse != nil {
            guard filmDensityReuse != nil,!controlledFilmGrain,!activePrintDiffusion,
                  !parameters.sourceColorReference.enabled,stageDoubleObserver==nil,
                  parameters.deterministicPixelWorkers==1 else {
                throw Failure.invalid("相纸密度缓存候选仅支持无颗粒无印相扩散串行对照")
            }
        }
        if filmDensityReuse != nil && !consumeExistingFilmDensity {
            guard stageDoubleObserver==nil else {
                throw Failure.invalid("胶片密度复用候选不允许伪造已跳过的阶段观察数据")
            }
            // Charge a retained Double CMY frame in addition to the
            // current envelope. No credit for possible COW release.
            try validateMemoryBudget(width:w,height:h,
                additionalBytesPerPixel:envelope.additionalBytesPerPixel+24+(paperDensityReuse == nil ? 0 : 24),
                alreadyCommittedInputBytes:committedInputBytes+committedCacheBytes,
                cameraDiffusion:envelope.cameraDiffusion,paperDiffusion:envelope.paperDiffusion,
                compactSequentialFFT:compactCache,
                retainedFFTBytesPerPixel:compactCache ? 24 : 0,
                useRealFFT2D:useRealFFT2D)
            if compactCache {phaseMemoryObserver?("full_optical_cache_budget_admitted")}
        } else {
            try validateMemoryBudget(
                width:w,height:h,parameters:parameters,
                stageObserver:stageDoubleObserver != nil,
                alreadyCommittedInputBytes:committedInputBytes,
                useRealFFT2D:useRealFFT2D
            )
        }
        // Python's FilmingStage accepts finite source RGB without global
        // [0,1] clipping. It applies colour-space CCTF/CAT16 in the
        // spectral input, then fmax(raw,0)+1e-10 ONLY at film log10.
        // Preserve negative / superwhite / OOG values byte-for-byte here.
        // Invalid NaN/Inf input is still a hard failure, never silent.
        guard frame.rgb.count==w*h*3 else {
            throw Failure.invalid(
                "逐像素显影输入 RGB 通道数错误：实际=" +
                String(frame.rgb.count) + "，期望=" + String(w*h*3)
            )
        }
        guard frame.rgb.allSatisfy({ $0.isFinite }) else {
            throw Failure.invalid(
                "逐像素原版显影输入存在 NaN/Inf；拒绝静默裁切、范围映射或降级"
            )
        }

        try Task.checkCancellation()
        phaseMemoryObserver?("source_input_ready")
        let engine=try parameters.createEngine()
        let parallelPixels=parameters.deterministicPixelWorkers>1
        let parallelCamera=compactPixelWorkers>1 || (parallelPixels && parameters.deterministicPixelStageMask & 1 != 0)
        let parallelDevelop=compactPixelWorkers>1 || (parallelPixels && parameters.deterministicPixelStageMask & 2 != 0)
        let hdWorkers=compactPixelWorkers>1 ? compactPixelWorkers : parameters.deterministicPixelWorkers
        let parallelPrint=parallelPixels && parameters.deterministicPixelStageMask & 4 != 0
        guard !parallelPixels || stageDoubleObserver == nil else {
            throw Failure.invalid("多线程候选不支持整图阶段观察器；请显式使用串行")
        }
        phaseMemoryObserver?("optical_engine_ready")
        let source=try engine.sourceSpatialFilmParameters()
        let dynamicDIR:Build84OriginalFilmDIR.Prepared?
        if let custom=parameters.sourceDIR {
            let measured=try engine.sourceSpatialMeasuredHDCurves()
            dynamicDIR=try Build84OriginalFilmDIR.prepare(
                stock:parameters.filmID,positive:source.positive,
                logExposure:measured.logExposure,
                normalizedDensityCurves:measured.normalizedDensityCurves,
                settings:custom
            )
        } else {
            dynamicDIR=nil
        }
        let dirOn=dynamicDIR?.settings.active ?? parameters.sourceCouplersActive
        phaseMemoryObserver?("optical_parameters_ready")
        let size=w*h*3
        let reuseTransaction=consumeExistingFilmDensity ? nil : (pinnedTransaction ?? reuseKey.flatMap { key in
            filmDensityReuse?.begin(key,expectedGeneration:filmDensityReuseLease)
        })
        pinnedTransaction=nil
        var pendingDensity:[Double]?
        var paperKey:FilmDensityReuse.Key?
        var paperTransaction:(generation:UInt64,density:[Double]?)?
        var pendingPaperDensity:[Double]?
        // Preserve the allocating observer reference and the diffusion path.
        let preparedPaper=stageDoubleObserver==nil && !activePrintDiffusion &&
            !parameters.sourceColorReference.enabled
            ? engine.prepareSourcePaper(paperEV:parameters.paperEV) : nil
        let scanXYZ=controlledScannerGlare || parameters.sourceOutputGamut != nil
        let scanLinear=parameters.scannerOptics.active || !parameters.sourceOutputCCTFEncoding
        if paperDensityReuse != nil && preparedPaper==nil {
            throw Failure.invalid("相纸密度缓存候选缺少精确印相计划")
        }
        var paperLogObserved:[Double]? = capturePaperStages
            ? [Double](repeating:0,count:size) : nil
        var paperDensityObserved:[Double]? = capturePaperStages
            ? [Double](repeating:0,count:size) : nil
        // The exact source PrintingStage is fused with the scanner in the
        // current iOS implementation. Observe its REAL computed Double
        // boundaries from BOTH print paths, never call a second renderer.
        func recordPaper(_ offset:Int) -> (([Double],[Double]) -> Void)? {
            guard capturePaperStages else { return nil }
            return { logExposure,developedDensity in
                for ch in 0..<3 {
                    paperLogObserved?[offset+ch]=logExposure[ch]
                    paperDensityObserved?[offset+ch]=developedDensity[ch]
                }
            }
        }
        // Immutable per-frame exposure constants; exact libm and division.
        let printPhotonConstants=activePrintDiffusion
            ? engine.prepareSourcePrintPhotonConstants(paperEV:parameters.paperEV) : nil
        // Same original PrintingStage / scanner math for either film-density
        // path; only independent pixels can execute in different workers.
        func printPixel(_ density:[Double],paperObserver:(([Double],[Double])->Void)?) throws -> [Double] {
            let rgb:[Double]
            if activePrintDiffusion {
                rgb=try engine.sourceSpatialPrintPhoton(
                    filmDensity:density,paperEV:parameters.paperEV,prepared:printPhotonConstants
                )
            } else if let preparedPaper {
                rgb=try engine.scanSourcePaperDensity(
                    preparedPaper.density(density),linear:scanLinear,xyz:scanXYZ)
            } else if controlledScannerGlare ||
                        parameters.sourceOutputGamut != nil {
                // Store actual developed PAPER XYZ in the reusable Double
                // frame, not sRGB or post-gamut RGB.
                rgb=try engine.sourceSpatialScanXYZ(
                    filmDensity:density,paperEV:parameters.paperEV,
                    paperStageObserver:paperObserver
                )
            } else {
                rgb=try (parameters.scannerOptics.active ||
                           !parameters.sourceOutputCCTFEncoding)
                    ? engine.sourceSpatialScanLinear(
                        filmDensity:density,paperEV:parameters.paperEV,
                        paperStageObserver:paperObserver
                      )
                    : engine.sourceSpatialScan(
                        filmDensity:density,paperEV:parameters.paperEV,
                        paperStageObserver:paperObserver
                      )
            }
            return rgb
        }
        let canUsePrintLanes = activePrintDiffusion || preparedPaper != nil
        @inline(__always)
        func printPixelLanes(_ density: SIMD3<Double>) throws -> SIMD3<Double> {
            if activePrintDiffusion {
                return try engine.sourceSpatialPrintPhotonLanes(
                    filmDensity: density, paperEV: parameters.paperEV, prepared: printPhotonConstants
                )
            } else if let preparedPaper {
                return try engine.scanSourcePaperDensityLanes(
                    preparedPaper.densityLanes(density), linear: scanLinear, xyz: scanXYZ
                )
            }
            let out = try printPixel([density[0], density[1], density[2]], paperObserver: nil)
            return SIMD3<Double>(out[0], out[1], out[2])
        }
        if consumeExistingFilmDensity {
            phaseMemoryObserver?("film_density_cache_hit")
            phaseMemoryObserver?("full_optical_upstream_reused")
        } else if let cached=reuseTransaction?.density {
            guard cached.count==size else {throw Failure.invalid("胶片密度复用尺寸不一致")}
            frame.rgb=cached
            phaseMemoryObserver?("film_density_cache_hit")
            if compactCache {phaseMemoryObserver?("full_optical_upstream_reused")}
        } else {
        if reuseKey != nil {phaseMemoryObserver?("film_density_cache_miss")}
        var initialObserved:[Double]?=stageDoubleObserver == nil
            ? nil : [Double](repeating:0,count:size)
        // Capture only the actual encoded RGB multiplied by source metering
        // BEFORE conversion into film photons. This is the source rgb_pre
        // interface on supported no-crop/no-rescale sRGB inputs, NOT a
        // claim that original ProPhoto/RAW/crop are fully implemented.
        let cameraPreActive=parameters.cameraOptics.active ||
            parameters.filmHalation.active
        // For the direct RAW -> Hanatos -> film pathway, EV and the
        // film-reference factor do not vary across pixels. Preserve the
        // exact Float64 multiplier; prepare it once for the whole frame.
        let preparedExposureMultiplier: Double?
        if cameraPreActive {
            preparedExposureMultiplier=nil
        } else {
            preparedExposureMultiplier=try engine.prepareSourceSpatialExposureMultiplier(
                cameraEV:parameters.cameraEV
            )
        }
        var rgbPreObserved:[Double]? = stageDoubleObserver != nil &&
            cameraPreActive ? [Double](repeating:0,count:size) : nil

        // Original Python chronological camera stage:
        // 1. full-frame decoded RGB -> source exposure-metering preview,
        // 2. global RGB auto-exposure before Hanatos spectral conversion,
        // 3. film exposure compensation in linear RAW photon units,
        // 4. global image-maximum highlight boost (Numba scalar formula),
        // 5. source Double camera 2D PSF+reflect FFT diffusion if enabled,
        // 6. source full-dimension reflect FIR/YVV camera lens Gaussian,
        // 7. source scattering/halation if enabled; then log10 -> H-D/DIR.
        //
        // RAW modes are disabled by default; the established v1.8.29 path
        // below remains byte-for-byte unchanged if all options are off.
        if cameraPreActive {
            let autoEV=try OriginalSourceCameraOptics.measureAutoExposureEV(
                encodedRGB:frame.rgb,width:w,height:h,
                method:parameters.cameraOptics.metering,
                inputColorSpace:parameters.cameraInputColorSpace
            )
            stageDoubleObserver?("cameraAutoExposureEV",[autoEV])
            let autoScale=pow(2.0,autoEV)
            let cameraEVScale=pow(2.0,parameters.cameraEV)
            guard autoScale.isFinite && autoScale>0 && cameraEVScale.isFinite && cameraEVScale>0 else {
                throw Failure.invalid("原版源测光 RGB 倍率溢出")
            }
            if rgbPreObserved == nil {
                if parallelCamera {
                    var noAux = [Double]()
                    try OPTDeterministicPixels.applyLanes(&frame.rgb, auxiliary: &noAux,
                        workers: hdWorkers) { _, sample in
                            let rgb = SIMD3<Double>(
                                sample[0] * autoScale,
                                sample[1] * autoScale,
                                sample[2] * autoScale
                            )
                            return (try engine.sourceCameraRawLanes(
                                rgb, cameraEV: parameters.cameraEV, preparedCameraScale: cameraEVScale
                            ), nil)
                        }
                } else {
                    try frame.rgb.withUnsafeMutableBufferPointer { buf in
                        let ptr = buf.baseAddress!
                        for p in 0..<(w*h) {
                            if p & 4095 == 0 { try Task.checkCancellation() }
                            let k = p * 3
                            let rgb = SIMD3<Double>(
                                ptr[k] * autoScale,
                                ptr[k + 1] * autoScale,
                                ptr[k + 2] * autoScale
                            )
                            let photons = try engine.sourceCameraRawLanes(
                                rgb, cameraEV: parameters.cameraEV, preparedCameraScale: cameraEVScale
                            )
                            ptr[k] = photons[0]; ptr[k + 1] = photons[1]; ptr[k + 2] = photons[2]
                        }
                    }
                }
            } else {
                for p in 0..<(w*h) {
                    if p & 4095 == 0 { try Task.checkCancellation() }
                    let k=p*3
                    let rgb=[
                        frame.rgb[k]*autoScale,
                        frame.rgb[k+1]*autoScale,
                        frame.rgb[k+2]*autoScale
                    ]
                    // Store the same pre-exposure input that the production
                    // photon conversion consumes, without recalculating it.
                    for c in 0..<3 { rgbPreObserved?[k+c]=rgb[c] }
                    let photons=try engine.sourceCameraRaw(
                        encodedRGB:rgb,cameraEV:parameters.cameraEV,preparedCameraScale:cameraEVScale
                    )
                    for c in 0..<3 { frame.rgb[k+c]=photons[c] }
                }
            }
            if let rgbPreObserved {
                stageDoubleObserver?("rgbPre",rgbPreObserved)
            }
            stageDoubleObserver?("cameraRaw",frame.rgb)
            try OriginalSourceCameraOptics.boostHighlightsInPlace(
                &frame.rgb,
                boostEV:parameters.cameraOptics.boostEV,
                boostRange:parameters.cameraOptics.boostRange,
                protectEV:parameters.cameraOptics.protectEV
            )
            stageDoubleObserver?("cameraBoost",frame.rgb)
            // Original FilmingStage.expose chronology is:
            //   boost_highlights -> camera diffusion_filter PSF -> 
            //   lens Gaussian -> film scattering & halation -> log10 H-D.
            // This is the real Double FFT source, never CI bloom/blur.
            let diffusion=parameters.cameraOptics.diffusion
            if diffusion.active && diffusion.strength > 0 &&
                diffusion.spatialScale > 0 {
                let pixelUM=parameters.cameraOptics.filmFormatMM *
                    1000.0 / Double(max(w,h))
                phaseMemoryObserver?("camera_diffusion_begin")
                if compactOptics {
                    if useRealFFT2D {
                        try OriginalSourceDiffusion.applyCompactRealInPlace(
                            &frame.rgb,width:w,height:h,pixelUM:pixelUM,settings:diffusion,
                            fftWorkers:diffusionFFTWorkers,reuseIdenticalKernelRows:reuseIdenticalDiffusionKernelRows)
                    } else {
                        try OriginalSourceDiffusion.applyCompactInPlace(
                            &frame.rgb,width:w,height:h,pixelUM:pixelUM,settings:diffusion,
                            fftWorkers:diffusionFFTWorkers,reuseIdenticalKernelRows:reuseIdenticalDiffusionKernelRows)
                    }
                } else {
                    frame.rgb=try OriginalSourceDiffusion.apply(
                        frame.rgb,width:w,height:h,pixelUM:pixelUM,settings:diffusion)
                }
                phaseMemoryObserver?("camera_diffusion_ready")
                stageDoubleObserver?("cameraDiffusion",frame.rgb)
            }
            if parameters.cameraOptics.needsWholeImageBlur {
                try admitPhase("camera_lens",80)
                frame.rgb=try OriginalSourceCameraOptics.applyLensBlur(
                    frame.rgb,width:w,height:h,
                    settings:parameters.cameraOptics
                )
            }
            stageDoubleObserver?("cameraLensBlur",frame.rgb)
            if parameters.filmHalation.active {
                try admitPhase("film_halation",120)
                try OriginalSourceFilmHalation.applyInPlace(
                    &frame.rgb,width:w,height:h,
                    settings:parameters.filmHalation
                )
                stageDoubleObserver?("filmScatterHalation",frame.rgb)
                phaseMemoryObserver?("film_halation_ready")
            }
        }
        if cameraPreActive {phaseMemoryObserver?("camera_pre_optics_ready")}
        // If no camera pre-stage was selected, source pre-processing is
        // identity on the supported uncropped, 1:1 8-bit sRGB input.
        // Preserve the exact former production image (no copies if not observed).
        if !cameraPreActive {
            stageDoubleObserver?("rgbPre",frame.rgb)
        }
        // OPT-08: defer allocation until camera optics have released
        // their scratch. DIR-off production needs no zero-filled full frame.
        // Diagnostics still receive the original complete zero-valued taps.
        if dirOn {try admitPhase("DIR",80)}
        var inhibitors = (dirOn || stageDoubleObserver != nil)
            ? [Double](repeating:0,count:size) : []
        // Compute initial H-D and donor/receiver inhibitors from either the
        // original unchanged legacy source or optional source-RAW pipeline.
        // Immutable per-pixel camera transform shared by serial and candidate.
        func cameraPixel(_ sample:[Double]) throws -> (raw:[Double],density:[Double],inhibition:[Double]?) {
            let initial=try (parameters.cameraOptics.active || parameters.filmHalation.active)
                ? engine.sourceSpatialInputFromCameraRaw(
                    sample,filmingReferenceScale:parameters.cameraFilmingReferenceScale
                )
                : engine.sourceSpatialInput(
                    encodedRGB:sample,cameraEV:parameters.cameraEV,
                    preparedExposureMultiplier:preparedExposureMultiplier
                )
            let initialDensity=try dynamicDIR?.develop(
                initial.rawLog,corrected:false
            ) ?? initial.initialDensity
            if dirOn {
                let sourceInhibition:[Double]
                if let dynamicDIR {
                    sourceInhibition=try dynamicDIR.inhibitor(initialDensity)
                } else {
                    sourceInhibition=try Build84OriginalFilmDIR.inhibitors(
                        density:initialDensity,
                        maximum:source.densityMaximum,
                        matrix:source.matrix,
                        positive:source.positive
                    )
                }
                return (initial.rawLog,initialDensity,sourceInhibition)
            }
            return (initial.rawLog,initialDensity,nil)
        }
        @inline(__always)
        func cameraPixelLanes(_ sample: SIMD3<Double>) throws -> (raw: SIMD3<Double>, inhibition: SIMD3<Double>?) {
            let initial = try (parameters.cameraOptics.active || parameters.filmHalation.active)
                ? engine.sourceSpatialInputFromCameraRawLanes(
                    sample, filmingReferenceScale: parameters.cameraFilmingReferenceScale
                )
                : engine.sourceSpatialInputLanes(
                    sample, cameraEV: parameters.cameraEV,
                    preparedExposureMultiplier: preparedExposureMultiplier
                )
            let initialDensity = try dynamicDIR?.developLanes(
                initial.rawLog, corrected: false
            ) ?? initial.initialDensity
            if dirOn {
                let sourceInhibition: SIMD3<Double>
                if let dynamicDIR {
                    sourceInhibition = try dynamicDIR.inhibitorLanes(initialDensity)
                } else {
                    sourceInhibition = try Build84OriginalFilmDIR.inhibitorsLanes(
                        density: initialDensity,
                        maximum: source.densityMaximum,
                        matrix: source.matrix,
                        positive: source.positive
                    )
                }
                return (initial.rawLog, sourceInhibition)
            }
            return (initial.rawLog, nil)
        }
        if parallelCamera {
            phaseMemoryObserver?("parallel_camera_begin")
            try OPTDeterministicPixels.applyLanes(&frame.rgb, auxiliary: &inhibitors,
                workers: hdWorkers) { _, sample in
                    let result = try cameraPixelLanes(sample)
                    return (result.raw, result.inhibition)
                }
        } else if initialObserved == nil {
            try frame.rgb.withUnsafeMutableBufferPointer { rb in
                try inhibitors.withUnsafeMutableBufferPointer { ib in
                    let rPtr = rb.baseAddress!
                    let iPtr = ib.baseAddress
                    for p in 0..<(w*h) {
                        if p & 4095 == 0 { try Task.checkCancellation() }
                        let k = p * 3
                        let sample = SIMD3<Double>(rPtr[k], rPtr[k + 1], rPtr[k + 2])
                        let result = try cameraPixelLanes(sample)
                        if let iPtr, let inh = result.inhibition {
                            iPtr[k] = inh[0]; iPtr[k + 1] = inh[1]; iPtr[k + 2] = inh[2]
                        }
                        rPtr[k] = result.raw[0]; rPtr[k + 1] = result.raw[1]; rPtr[k + 2] = result.raw[2]
                    }
                }
            }
        } else {
            var sample=[Double](repeating:0,count:3)
            for p in 0..<(w*h) {
                if p & 4095 == 0 {try Task.checkCancellation()}
                let k=p*3
                for c in 0..<3 {sample[c]=frame.rgb[k+c]}
                let result=try cameraPixel(sample)
                if let sourceInhibition=result.inhibition {
                    for c in 0..<3 {inhibitors[k+c]=sourceInhibition[c]}
                }
                for c in 0..<3 {
                    frame.rgb[k+c]=result.raw[c]
                    initialObserved?[k+c]=result.density[c]
                }
            }
        }
        try Task.checkCancellation()
        phaseMemoryObserver?("camera_photons_ready")
        stageDoubleObserver?("logRaw",frame.rgb)
        if let initialObserved {
            stageDoubleObserver?("initial",initialObserved)
        }
        stageDoubleObserver?("inhibitors",inhibitors)

        // All four exact source Gaussian passes operate on the entire
        // original image with TWO reusable 1-channel work arrays.
        // Only one additional 3-channel result buffer is ever retained.
        let pixelUM=parameters.dir.referencePixelSizeUM ??
            (36_000.0/Double(max(w,h)))
        let radius=parameters.dir.diffusionRadiusScale
        var diffused:[Double]
        if !dirOn {
            // Source active=false: no chemistry, no spatial filter.
            // Reuse the diagnostic zero tap, or the empty production array.
            diffused=inhibitors
        } else if !parameters.sourceSpatialDiffusionEnabled ||
                    dynamicDIR?.settings.diffusionSizeUM == 0 {
            // Source diffusion_size_um=0: skip filter, retain inhibitors.
            diffused=inhibitors
        } else {
            try SourceSpatialDIRConvolution.diffuseInPlaceMemoryBounded(
                &inhibitors,width:w,height:h,
                coreSigma:(dynamicDIR?.settings.diffusionSizeUM ?? 20.0)*radius/pixelUM,
                tailSigma:(dynamicDIR?.settings.diffusionTailUM ?? 200.0)*radius/pixelUM,
                tailWeight:dynamicDIR?.settings.diffusionTailWeight ?? parameters.dir.tailWeight
            )
            diffused=inhibitors
        }
        // Do not keep another full-frame 3-channel inhibitor buffer alive
        // while computing the real spectral paper/scan output.
        inhibitors.removeAll(keepingCapacity:false)
        try Task.checkCancellation()
        phaseMemoryObserver?("spatial_DIR_ready")
        stageDoubleObserver?("diffused",diffused)

        var correctedObserved:[Double]?=stageDoubleObserver == nil
            ? nil : [Double](repeating:0,count:size)
        var densityObserved:[Double]?=stageDoubleObserver == nil
            ? nil : [Double](repeating:0,count:size)
        func correctedPixel(_ corrected:[Double],paperObserver:(([Double],[Double])->Void)?)
            throws -> (density:[Double],rgb:[Double]) {
            let density:[Double]
            if let dynamicDIR {
                density=try dynamicDIR.develop(corrected,corrected:dirOn)
            } else {
                density=try dirOn
                    ? engine.sourceSpatialDevelopCorrectedLog(corrected)
                    : engine.sourceSpatialDevelopInitialLog(corrected)
            }
            // Grain must finish ALL nine layers before any print photons.
            let rgb=try (controlledFilmGrain || reuseKey != nil || parallelPrint)
                ? density : printPixel(density,paperObserver:paperObserver)
            return (density,rgb)
        }
        @inline(__always)
        func correctedPixelLanes(_ corrected: SIMD3<Double>) throws -> SIMD3<Double> {
            let density: SIMD3<Double>
            if let dynamicDIR {
                density = try dynamicDIR.developLanes(corrected, corrected: dirOn)
            } else {
                density = try dirOn
                    ? engine.sourceSpatialDevelopCorrectedLogLanes(corrected)
                    : engine.sourceSpatialDevelopInitialLogLanes(corrected)
            }
            if controlledFilmGrain || reuseKey != nil || parallelPrint {
                return density
            }
            return try printPixelLanes(density)
        }
        if parallelDevelop {
            phaseMemoryObserver?("parallel_develop_begin")
            let field = diffused
            var noAux = [Double]()
            try OPTDeterministicPixels.applyLanes(&frame.rgb, auxiliary: &noAux,
                workers: hdWorkers) { p, sample in
                    let k = p * 3
                    let corrected = dirOn
                        ? SIMD3<Double>(sample[0] - field[k], sample[1] - field[k + 1], sample[2] - field[k + 2])
                        : sample
                    return (try correctedPixelLanes(corrected), nil)
                }
        } else if stageDoubleObserver == nil && (controlledFilmGrain || reuseKey != nil || parallelPrint || canUsePrintLanes) {
            try frame.rgb.withUnsafeMutableBufferPointer { rb in
                try diffused.withUnsafeBufferPointer { db in
                    let rPtr = rb.baseAddress!
                    let dPtr = db.baseAddress
                    for p in 0..<(w*h) {
                        if p & 4095 == 0 { try Task.checkCancellation() }
                        let k = p * 3
                        let sample = SIMD3<Double>(rPtr[k], rPtr[k + 1], rPtr[k + 2])
                        let corrected = (dirOn && dPtr != nil)
                            ? SIMD3<Double>(sample[0] - dPtr![k], sample[1] - dPtr![k + 1], sample[2] - dPtr![k + 2])
                            : sample
                        let out = try correctedPixelLanes(corrected)
                        rPtr[k] = out[0]; rPtr[k + 1] = out[1]; rPtr[k + 2] = out[2]
                    }
                }
            }
        } else {
            var corrected=[Double](repeating:0,count:3)
            for p in 0..<(w*h) {
                if p & 4095 == 0 {try Task.checkCancellation()}
                let k=p*3
                for c in 0..<3 {
                    corrected[c]=frame.rgb[k+c]-(dirOn ? diffused[k+c] : 0.0)
                }
                let result=try correctedPixel(corrected,paperObserver:recordPaper(k))
                for c in 0..<3 {
                    correctedObserved?[k+c]=corrected[c]
                    densityObserved?[k+c]=result.density[c]
                    frame.rgb[k+c]=result.rgb[c]
                }
            }
        }
        // Build116 memory-only: all corrected film pixels have now
        // consumed the full-frame DIR field. Release this 3-channel
        // Float64 buffer BEFORE allocating source 3×3 grain workspace.
        // The observer, when enabled, already received its original tap.
        // No arithmetic, filter boundary or RGB output is modified.
        diffused.removeAll(keepingCapacity:false)
        try Task.checkCancellation()
        phaseMemoryObserver?("film_density_ready_DIR_released")
        if let correctedObserved {
            stageDoubleObserver?("correctedLog",correctedObserved)
        }
        if let densityObserved {
            stageDoubleObserver?("density",densityObserved)
        }
        if reuseKey != nil {pendingDensity=frame.rgb}
        } // cold film development; hot path bypasses only upstream deterministic work
        if controlledFilmGrain {
            try admitPhase("grain",128)
            let pixelUM=parameters.dir.referencePixelSizeUM ??
                (parameters.cameraOptics.filmFormatMM * 1000.0 / Double(max(w,h)))
            if parameters.sourceGrain.sublayersActive {
                frame.rgb=try OriginalSourcePhysicalGrain.apply(
                    frame.rgb,width:w,height:h,
                    pixelUM:pixelUM,
                    measured:engine.sourceSpatialGrainLayers(),
                    settings:parameters.sourceGrain,
                    stageObserver:stageDoubleObserver,
                    phaseMemoryObserver:phaseMemoryObserver
                )
            } else {
                frame.rgb=try OriginalSourcePhysicalGrain.applySingleLayer(
                    frame.rgb,width:w,height:h,pixelUM:pixelUM,
                    maximum:engine.sourceSpatialGrainSingleLayerMaximum(),
                    settings:parameters.sourceGrain,
                    stageObserver:stageDoubleObserver
                )
            }
            try Task.checkCancellation()
        phaseMemoryObserver?("three_sublayer_grain_ready")
            stageDoubleObserver?("grainDensity",frame.rgb)
        }
        if let paperDensityReuse,let preparedPaper {
            // Hash every actual pre-print Float64 byte, plus the effective
            // ordered print weights, fitted curve and exposure coefficients.
            // Downstream scanner changes cannot alter the cached density.
            var hash=SHA256()
            frame.rgb.withUnsafeBytes {hash.update(bufferPointer:$0)}
            let key=FilmDensityReuse.Key(inputSHA256:Array(hash.finalize()),
                width:w,height:h,filmID:parameters.filmID+"|"+parameters.paperID,
                colorSpace:0,filmBits:preparedPaper.signature(),flags:[],referencePixelSize:nil)
            paperKey=key
            let transaction=paperDensityReuse.begin(key,expectedGeneration:paperLease)
            paperTransaction=transaction
            if let cached=transaction.density {
                guard cached.count==size else {throw Failure.invalid("相纸密度缓存尺寸不一致")}
                frame.rgb=cached
                phaseMemoryObserver?("paper_density_cache_hit")
            } else {
                phaseMemoryObserver?("paper_density_cache_miss")
                var cmy=[Double](repeating:0,count:3)
                for p in 0..<(w*h) {
                    if p & 4095 == 0 {try Task.checkCancellation()}
                    let k=p*3
                    for c in 0..<3 {cmy[c]=frame.rgb[k+c]}
                    let developed=try preparedPaper.density(cmy)
                    for c in 0..<3 {frame.rgb[k+c]=developed[c]}
                }
                pendingPaperDensity=frame.rgb
                phaseMemoryObserver?("paper_density_ready")
            }
            var cmy=[Double](repeating:0,count:3)
            for p in 0..<(w*h) {
                if p & 4095 == 0 {try Task.checkCancellation()}
                let k=p*3
                for c in 0..<3 {cmy[c]=frame.rgb[k+c]}
                let scanned=try engine.scanSourcePaperDensity(cmy,linear:scanLinear,xyz:scanXYZ)
                for c in 0..<3 {frame.rgb[k+c]=scanned[c]}
            }
        } else if controlledFilmGrain || reuseKey != nil || parallelPrint {
            // Grain RNG and full-frame filters have finished. Only the
            // deterministic density-to-paper/scanner mapping is parallel.
            if parallelPrint || (compactPixelWorkers > 1 && stageDoubleObserver == nil) {
                phaseMemoryObserver?("parallel_grain_print_begin")
                var noAux = [Double]()
                try OPTDeterministicPixels.applyLanes(&frame.rgb, auxiliary: &noAux,
                    workers: compactPixelWorkers > 1 ? compactPixelWorkers : parameters.deterministicPixelWorkers) { _, density in
                        (try printPixelLanes(density), nil)
                    }
            } else if stageDoubleObserver == nil && canUsePrintLanes {
                try frame.rgb.withUnsafeMutableBufferPointer { rb in
                    let rPtr = rb.baseAddress!
                    for p in 0..<(w*h) {
                        if p & 4095 == 0 { try Task.checkCancellation() }
                        let k = p * 3
                        let printed = try printPixelLanes(SIMD3<Double>(rPtr[k], rPtr[k + 1], rPtr[k + 2]))
                        rPtr[k] = printed[0]; rPtr[k + 1] = printed[1]; rPtr[k + 2] = printed[2]
                    }
                }
            } else {
                var density=[Double](repeating:0,count:3)
                for p in 0..<(w*h) {
                    if p & 4095 == 0 {try Task.checkCancellation()}
                    let k=p*3
                    for c in 0..<3 {density[c]=frame.rgb[k+c]}
                    let printed=try printPixel(density,paperObserver:recordPaper(k))
                    for ch in 0..<3 {frame.rgb[k+ch]=printed[ch]}
                }
            }
        }
        if controlledFilmGrain || activePrintDiffusion || reuseKey != nil {
            phaseMemoryObserver?("print_or_scan_pixels_ready")
        }
        if activePrintDiffusion {
            let pixelUM=parameters.cameraOptics.filmFormatMM * 1000.0 /
                Double(max(w,h))
            // Raw paper photons are already multiplied by the enlarger EV.
            // The original source applies the PSF here, before paper CDF.
            phaseMemoryObserver?("paper_diffusion_begin")
            if compactOptics {
                if useRealFFT2D {
                    try OriginalSourceDiffusion.applyCompactRealInPlace(
                        &frame.rgb,width:w,height:h,pixelUM:pixelUM,settings:parameters.printDiffusion,
                        fftWorkers:diffusionFFTWorkers,reuseIdenticalKernelRows:reuseIdenticalDiffusionKernelRows)
                } else {
                    try OriginalSourceDiffusion.applyCompactInPlace(
                        &frame.rgb,width:w,height:h,pixelUM:pixelUM,settings:parameters.printDiffusion,
                        fftWorkers:diffusionFFTWorkers,reuseIdenticalKernelRows:reuseIdenticalDiffusionKernelRows)
                }
            } else {
                frame.rgb=try OriginalSourceDiffusion.apply(
                    frame.rgb,width:w,height:h,pixelUM:pixelUM,settings:parameters.printDiffusion)
            }
            stageDoubleObserver?("printDiffusion",frame.rgb)
            phaseMemoryObserver?("paper_diffusion_ready")
            func printedPhotonPixel(_ photons:[Double],paperObserver:(([Double],[Double])->Void)?) throws -> [Double] {
                try engine.sourceSpatialScanPrintedPhoton(
                    photons,
                    sourceLinearOutput:parameters.scannerOptics.active ||
                        !parameters.sourceOutputCCTFEncoding,
                    sourceXYZOutput:controlledScannerGlare ||
                        parameters.sourceOutputGamut != nil,
                    paperStageObserver:paperObserver
                )
            }
            let postDiffLinear = parameters.scannerOptics.active || !parameters.sourceOutputCCTFEncoding
            let postDiffXYZ = controlledScannerGlare || parameters.sourceOutputGamut != nil
            if parallelPrint || postDiffusionScanWorkers > 1 {
                phaseMemoryObserver?(postDiffusionScanWorkers > 1
                    ? "parallel_post_diffusion_scan_begin" : "parallel_paper_scan_begin")
                var noAux = [Double]()
                try OPTDeterministicPixels.applyLanes(&frame.rgb, auxiliary: &noAux,
                    workers: postDiffusionScanWorkers > 1 ? postDiffusionScanWorkers : parameters.deterministicPixelWorkers) { _, photons in
                        (try engine.sourceSpatialScanPrintedPhotonLanes(
                            photons, sourceLinearOutput: postDiffLinear, sourceXYZOutput: postDiffXYZ
                        ), nil)
                    }
            } else if stageDoubleObserver == nil {
                try frame.rgb.withUnsafeMutableBufferPointer { rb in
                    let rPtr = rb.baseAddress!
                    for p in 0..<(w*h) {
                        if p & 4095 == 0 { try Task.checkCancellation() }
                        let k = p * 3
                        let output = try engine.sourceSpatialScanPrintedPhotonLanes(
                            SIMD3<Double>(rPtr[k], rPtr[k + 1], rPtr[k + 2]),
                            sourceLinearOutput: postDiffLinear, sourceXYZOutput: postDiffXYZ
                        )
                        rPtr[k] = output[0]; rPtr[k + 1] = output[1]; rPtr[k + 2] = output[2]
                    }
                }
            } else {
                for p in 0..<(w*h) {
                    if p & 4095 == 0 {try Task.checkCancellation()}
                    let k=p*3
                    let output=try printedPhotonPixel(
                        [frame.rgb[k],frame.rgb[k+1],frame.rgb[k+2]],
                        paperObserver:recordPaper(k)
                    )
                    for c in 0..<3 {frame.rgb[k+c]=output[c]}
                }
            }
        }
        if activePrintDiffusion {phaseMemoryObserver?("paper_scan_pixels_ready")}
        if let paperLogObserved {
            stageDoubleObserver?("paperLogExposure",paperLogObserved)
        }
        if let paperDensityObserved {
            stageDoubleObserver?("paperDevelopedDensity",paperDensityObserved)
        }
        if controlledScannerGlare {
            // Python scanning.py exact sequence for negative prints:
            // printed density -> XYZ [B/W adjustment is forbidden here]
            // -> source 2D random glare with normalized scanner lamp XYZ
            // -> per-pixel XYZ→linear sRGB→ACES gamut compression
            // -> optional scanner lens blur/unsharp -> sRGB CCTF.
            // One explicit seeded Numba worker, NOT unseeded prange parity.
            try admitPhase("scanner_glare",80)
            frame.rgb=try OriginalSourceScannerGlare.addToXYZ(
                frame.rgb,
                illuminantXYZ:engine.sourceSpatialScannerIlluminantXYZ(),
                width:w,height:h,
                settings:parameters.scannerGlare,
                controlledSeed:parameters.scannerGlareSeed
            )
            stageDoubleObserver?("scannerGlareXYZ",frame.rgb)
            phaseMemoryObserver?("scanner_glare_ready")
        }
        if let exactGamut=parameters.sourceOutputGamut {
            // Build89 source order: FULL spectral XYZ incl black/white
            // -> optional stochastic glare in XYZ -> RAW linear RGB
            // -> user-selected ORIGINAL output gamut (per-pixel CPU Double)
            // -> scanner FIR/YVV/unsharp -> optional output CCTF.
            // This NEVER calls a 33³ CAM16 RGB LUT or hidden ACES fallback.
            for p in 0..<(w*h) {
                if p & 4095 == 0 { try Task.checkCancellation() }
                let k=p*3
                let raw=try engine.sourceSpatialXYZToRawLinearRGB(
                    [frame.rgb[k],frame.rgb[k+1],frame.rgb[k+2]]
                )
                let compressed=try Build89OriginalOutputGamut.compress(
                    raw,settings:exactGamut
                )
                for ch in 0..<3 {
                    frame.rgb[k+ch]=compressed[ch]
                }
            }
            stageDoubleObserver?("sourceGamutLinear",frame.rgb)
            if controlledScannerGlare {
                stageDoubleObserver?("scannerGlareLinearRGB",frame.rgb)
            }
        } else if controlledScannerGlare {
            for p in 0..<(w*h) {
                if p & 4095 == 0 { try Task.checkCancellation() }
                let k=p*3
                let linear=try engine.sourceSpatialXYZToLinearRGB(
                    [frame.rgb[k],frame.rgb[k+1],frame.rgb[k+2]]
                )
                for ch in 0..<3 {frame.rgb[k+ch]=linear[ch]}
            }
            stageDoubleObserver?("scannerGlareLinearRGB",frame.rgb)
        }
        if parameters.sourceOutputGamut != nil || controlledScannerGlare {
            phaseMemoryObserver?("scanner_gamut_ready")
        }
        if parameters.scannerOptics.active {
            // Source ScanningStage applies lens FIR/YVV and Unsharp only
            // AFTER the true XYZ→gamut RGB conversion.
            try admitPhase("scanner_lens",80)
            try OriginalSourceScannerOptics.applyInPlace(
                &frame.rgb,width:w,height:h,
                settings:parameters.scannerOptics,
                stageDoubleObserver:stageDoubleObserver
            )
        }
        if parameters.scannerOptics.active {phaseMemoryObserver?("scanner_lens_ready")}
        if parameters.sourceOutputCCTFEncoding &&
           (parameters.sourceOutputGamut != nil ||
            parameters.scannerOptics.active || controlledScannerGlare) {
            // Original colour.RGB_to_RGB(sRGB→sRGB) performs a Float64
            // 3x3 pass BEFORE its CCTF, even for same-colourspace RGB.
            // Do this over the entire LINEAR scan output only after all
            // scanner optics, never per channel on a single scalar.
            frame.rgb.withUnsafeMutableBufferPointer { rb in
                let rPtr = rb.baseAddress!
                for p in 0..<(w*h) {
                    let k = p * 3
                    let encoded = OriginalScannerMath.sourceCCTFEncoding(
                        SIMD3<Double>(rPtr[k], rPtr[k + 1], rPtr[k + 2])
                    )
                    rPtr[k] = encoded[0]; rPtr[k + 1] = encoded[1]; rPtr[k + 2] = encoded[2]
                }
            }
        }
        phaseMemoryObserver?("scanner_output_ready")
        stageDoubleObserver?("printed",frame.rgb)
        guard frame.rgb.allSatisfy({ $0.isFinite }) else {
            throw Failure.invalid("逐像素源光学计算产生非有限扫描 RGB")
        }
        if let paperTransaction,let paperDensityReuse,
           paperTransaction.density != nil &&
           !paperDensityReuse.hasEntry(expectedGeneration:paperTransaction.generation) {
            throw Failure.invalid("相纸密度缓存对照代际已失效")
        }
        if let paperKey,let pendingPaperDensity,let paperTransaction {
            try Task.checkCancellation()
            let stored=paperDensityReuse?.store(paperKey,pendingPaperDensity,
                generation:paperTransaction.generation) ?? false
            phaseMemoryObserver?(stored ? "paper_density_cache_stored" : "paper_density_cache_store_invalidated")
        }
        if requireExistingFilmDensity,let reuseTransaction,let filmDensityReuse,
           !filmDensityReuse.hasEntry(expectedGeneration:reuseTransaction.generation) {
            throw Failure.invalid("原尺寸热缓存诊断期间缓存代际失效")
        }
        if let reuseKey,let pendingDensity,let reuseTransaction {
            try Task.checkCancellation()
            let stored=filmDensityReuse?.store(reuseKey,pendingDensity,
                generation:reuseTransaction.generation) ?? false
            phaseMemoryObserver?(stored ? "film_density_cache_stored" : "film_density_cache_store_invalidated")
        }
    }

}

#if canImport(UIKit)
import UIKit
#endif

extension OriginalSourcePixelIO {
    // Keep source-physical utilities separate so existing original DIR-only
    // ImageIO and source kernel tests compile without SpectralPhysics.
    #if canImport(UIKit)
    static func previewPhysical(
        _ data:Data,parameters:OriginalSourcePhysicalImage.Parameters
    ) throws -> UIImage {
        var frame=try decode(
            data,previewMaxSide:640,
            maximumAllowedPixels:OriginalSourcePhysicalImage.maximumPixels
        )
        try OriginalSourcePhysicalImage.developInPlace(
            &frame,parameters:parameters
        )
        return UIImage(cgImage:try displayImage(frame))
    }
    #endif

    private static func renderPhysicalExportFrame(
        _ data:Data,parameters:OriginalSourcePhysicalImage.Parameters,
        resizedTo:(width:Int,height:Int)?
    ) throws -> Frame {
        // Original-sized rendering still uses the 13 MP guard.
        // Explicitly confirmed safe/economy rendering may accept source
        // metadata up to 16 MP, but ALL original physical equations run
        // at the confirmed reduced geometry; no fallback to fast/CI.
        let originalLimit = resizedTo == nil
            ? OriginalSourcePhysicalImage.maximumPixels : 16_000_000
        try preflightExport(
            data,maximumAllowedPixels:originalLimit
        )
        guard let imageSource=CGImageSourceCreateWithData(
            data as CFData,
            [kCGImageSourceShouldCache:false] as CFDictionary
        ), let metadata=CGImageSourceCopyPropertiesAtIndex(
            imageSource,0,nil
        ) as NSDictionary?,
        let w=metadata[kCGImagePropertyPixelWidth] as? NSNumber,
        let h=metadata[kCGImagePropertyPixelHeight] as? NSNumber else {
            throw Failure.invalid("原版全光学导出前无法确认原图尺寸")
        }
        let targetW=resizedTo?.width ?? w.intValue
        let targetH=resizedTo?.height ?? h.intValue
        try OriginalSourcePhysicalImage.validateMemoryBudget(
            width:targetW,height:targetH,parameters:parameters
        )
        var frame=try decode(
            data,maximumAllowedPixels:originalLimit,resizedTo:resizedTo
        )
        guard frame.width==targetW,frame.height==targetH else {
            throw Failure.invalid(
                "逐像素全光学：实际 ImageIO 降采样尺寸与用户确认尺寸不一致"
            )
        }
        try OriginalSourcePhysicalImage.developInPlace(
            &frame,parameters:parameters
        )
        return frame
    }

    // Preserve existing 98% JPEG/Photos/Files semantics EXACTLY,
    // independent of Build90 opt-in file-format and uint-truncation.
    static func exportPhysicalJPEG(
        _ data:Data,parameters:OriginalSourcePhysicalImage.Parameters,
        resizedTo:(width:Int,height:Int)?=nil
    ) throws -> URL {
        return try createJPEG(
            renderPhysicalExportFrame(
                data,parameters:parameters,resizedTo:resizedTo
            )
        )
    }

    /// Build90 opt-in native file export. Source image optics and
    /// memory guard are shared with the existing verified JPEG path.
    /// Different colourspace inputs are REFUSED here because the
    /// current true spectral scanner raw-linear path is sRGB-only;
    /// a synthetic wide-space writer test is not certification of
    /// the physical scanner producing that output colourspace.
    static func exportPhysicalOriginalFile(
        _ data:Data,parameters:OriginalSourcePhysicalImage.Parameters,
        format:Build90SourceOutputQuantization.FileFormat,
        bitDepth:Int,outputSpace:String="sRGB",
        cctfEncoded:Bool=true,
        resizedTo:(width:Int,height:Int)?=nil
    ) throws ->URL {
        guard outputSpace=="sRGB",
              parameters.sourceOutputCCTFEncoding==cctfEncoded,
              parameters.sourceOutputGamut?.outputSpace
                != .displayP3,
              parameters.sourceOutputGamut?.outputSpace
                != .bt2020 else {
            throw Failure.invalid(
                "Build90 源光谱 XYZ→线性 RGB 的真实宽色域转换" +
                "未获图像级认证，禁止将 sRGB 数值贴成 P3/BT.2020"
            )
        }
        let frame=try renderPhysicalExportFrame(
            data,parameters:parameters,resizedTo:resizedTo
        )
        let options=Build90NativeOutputWriter.Options(
            format:format,bitDepth:bitDepth,
            outputSpace:outputSpace,cctfEncoded:cctfEncoded,
            sourceImageData:data
        )
        return try Build90NativeOutputWriter.write(
            width:frame.width,height:frame.height,
            rgb:frame.rgb,options:options
        )
    }
}
