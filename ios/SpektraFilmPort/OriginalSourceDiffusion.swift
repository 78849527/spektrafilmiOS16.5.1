import Foundation
import Dispatch
#if canImport(Accelerate)
import Accelerate
#endif
#if os(iOS)
import os
#endif
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Literal Float64 port of Python model.diffusion.apply_diffusion_filter_um:
/// four original PSF families, warmth redistribution, reflect padding,
/// and FFT convolution (radix-2 Double). Never use CI / Float32 fallback.
enum OriginalSourceDiffusion {
    enum Failure: LocalizedError {
        case invalid(String)
        var errorDescription: String? {
            if case .invalid(let s) = self { return s }; return nil
        }
    }
    enum Family: String, CaseIterable, Hashable {
        case glimmerglass
        case blackProMist = "black_pro_mist"
        case proMist = "pro_mist"
        case cinebloom
    }
    struct Settings {
        var active = false
        var family: Family = .blackProMist
        var strength = 0.5
        var spatialScale = 1.0
        var haloWarmth = 0.0
        var coreIntensity = 1.0
        var coreSize = 1.0
        var haloIntensity = 1.0
        var haloSize = 1.0
        var bloomIntensity = 1.0
        var bloomSize = 1.0
        func validate() throws {
            let all = [strength, spatialScale, haloWarmth, coreIntensity,
                       coreSize, haloIntensity, haloSize, bloomIntensity,
                       bloomSize]
            // Python accepts arbitrary finite scalar strengths and group
            // overrides; do not invent unsupported fixed mutual locks or
            // arbitrary upper bounds. Source math clips/blends itself.
            guard all.allSatisfy({ $0.isFinite }) else {
                throw Failure.invalid("原版扩散滤镜含非有限参数，禁止近似降级")
            }
        }
    }
    private struct Group {
        let center: Double
        let spread: Double
        let count: Int
        let alpha: Double
    }
    private struct Shape {
        let core: Group
        let halo: Group
        let bloom: Group
        let wc: Double
        let wh: Double
        let wb: Double
        let baseWarmth: Double
        let totalGain: Double
    }
    private static func shape(_ family: Family) -> Shape {
        switch family {
        case .glimmerglass:
            return Shape(core: .init(center:10,spread:1.5,count:2,alpha:3),
                         halo:.init(center:50,spread:2,count:3,alpha:3),
                         bloom:.init(center:260,spread:2.5,count:4,alpha:3.2),
                         wc:0.60,wh:0.30,wb:0.10,baseWarmth:0,totalGain:0.65)
        case .blackProMist:
            return Shape(core: .init(center:16,spread:1.5,count:2,alpha:3),
                         halo:.init(center:95,spread:2,count:3,alpha:3),
                         bloom:.init(center:380,spread:2.5,count:4,alpha:3.5),
                         wc:0.40,wh:0.47,wb:0.13,baseWarmth:0.65,totalGain:0.75)
        case .proMist:
            return Shape(core: .init(center:14,spread:1.5,count:2,alpha:3),
                         halo:.init(center:150,spread:2,count:3,alpha:3),
                         bloom:.init(center:650,spread:2.5,count:4,alpha:2.9),
                         wc:0.28,wh:0.42,wb:0.30,baseWarmth:0.40,totalGain:1.05)
        case .cinebloom:
            return Shape(core: .init(center:20,spread:1.5,count:2,alpha:3),
                         halo:.init(center:200,spread:2,count:3,alpha:3),
                         bloom:.init(center:1000,spread:2.5,count:4,alpha:2.5),
                         wc:0.22,wh:0.30,wb:0.48,baseWarmth:0.85,totalGain:1)
        }
    }
    static func scatterFraction(_ s: Settings) -> Double {
        if s.strength <= 0 { return 0 }
        let x = log2(max(s.strength,1e-6))
        let bp = [0.125,0.25,0.5,1.0,2.0].map(log2)
        let fr = [0.10,0.20,0.35,0.55,0.75]
        var raw = fr[0]
        if x >= bp[4] { raw = fr[4] }
        else if x > bp[0] {
            for j in 0..<4 where x >= bp[j] && x <= bp[j+1] {
                raw = fr[j] + (fr[j+1]-fr[j])*(x-bp[j])/(bp[j+1]-bp[j])
                break
            }
        }
        return max(0,min(0.99,raw*shape(s.family).totalGain))
    }
    private static func expanded(_ group: Group, size: Double,
                                 bloom: Bool) -> (scales:[Double],weights:[Double]) {
        let center = group.center * max(size,1e-6)
        let a=log(center/group.spread), b=log(center*group.spread)
        let scales=(0..<group.count).map { j in
            exp(a+(b-a)*Double(j)/Double(group.count-1))
        }
        var weights=scales.map { bloom ? pow($0,2-group.alpha) : 1.0 }
        let sum=weights.reduce(0,+)
        for j in weights.indices { weights[j]/=sum }
        return (scales,weights)
    }
    private static func haloWeights(_ weights:[Double],warmth:Double,
                                    channel:Int) -> [Double] {
        let n=weights.count
        if n < 2 { return weights }
        let g=(0..<n).map { -1.0+2.0*Double($0)/Double(n-1) }
        let weightedMean=zip(g,weights).reduce(0.0) { $0+$1.0*$1.1 }
        let axis=[1.30,0.15,-1.45][channel]
        let clampedWarmth=max(-1.5,min(1.5,warmth))
        var updated=zip(g,weights).map { grad,weight in
            max(0,weight*(1+clampedWarmth*axis*(grad-weightedMean)))
        }
        let total=updated.reduce(0,+)
        if total<=0 { return weights }
        let target=weights.reduce(0,+)
        for i in updated.indices { updated[i] *= target/total }
        return updated
    }
    /// Python _resolve_family_cfg drops ALL user group multipliers,
    /// including size overrides, if the three intensities sum to zero.
    /// That fallback is shared by both kernel radius and per-pixel PSF.
    private static func sourceDefaultGroupGeometry(_ s:Settings) -> Bool {
        let sh=shape(s.family)
        let core:Double=sh.wc*max(s.coreIntensity,0.0)
        let halo:Double=sh.wh*max(s.haloIntensity,0.0)
        let bloom:Double=sh.wb*max(s.bloomIntensity,0.0)
        return (core+halo+bloom)<=0.0
    }

    private static func groupWeights(_ s: Settings,_ sh: Shape) -> [Double] {
        let c=sh.wc*max(s.coreIntensity,0)
        let h=sh.wh*max(s.haloIntensity,0)
        let b=sh.wb*max(s.bloomIntensity,0)
        let sum=c+h+b
        if sum<=0 { return [sh.wc,sh.wh,sh.wb] }
        return [c/sum,h/sum,b/sum]
    }
    static func radius(width:Int,height:Int,pixelUM:Double,
                       settings:Settings) throws -> Int {
        try settings.validate()
        // Original NumPy reflect pads 1x1 / 1xN / 2xN source images as
        // well. The previous ≥3 restriction silently removed branches.
        guard width>=1,height>=1,pixelUM.isFinite,pixelUM>0 else {
            throw Failure.invalid("原版扩散 PSF 需要有效图像与像素尺寸")
        }
        let sh=shape(settings.family)
        let bloomSize=sourceDefaultGroupGeometry(settings)
            ? 1.0 : settings.bloomSize
        let lambdaMax=sh.bloom.center*max(bloomSize,1e-6) *
                      sh.bloom.spread*settings.spatialScale/pixelUM
        guard lambdaMax.isFinite,lambdaMax>=0,
              lambdaMax < Double(Int.max)/16 else {
            throw Failure.invalid("原版扩散 PSF 半径溢出；禁止回退近似滤波")
        }
        let uncapped=Int(ceil(max(8*lambdaMax,5)))
        return min(uncapped,max(min(width,height)/2-1,1))
    }
    /// Returns interleaved RGB channel-specific PSF of width/height 2r+1.
    static func psf(width:Int,height:Int,pixelUM:Double,
                    settings:Settings) throws -> (radius:Int,data:[Double]) {
        let r=try radius(width:width,height:height,pixelUM:pixelUM,settings:settings)
        let sh=shape(settings.family)
        let cw=groupWeights(settings,sh)
        let geometryDefaults=sourceDefaultGroupGeometry(settings)
        let core=expanded(
            sh.core,size:geometryDefaults ? 1 : settings.coreSize,
            bloom:false
        )
        let halo=expanded(
            sh.halo,size:geometryDefaults ? 1 : settings.haloSize,
            bloom:false
        )
        let bloom=expanded(
            sh.bloom,size:geometryDefaults ? 1 : settings.bloomSize,
            bloom:true
        )
        let warmth=sh.baseWarmth+settings.haloWarmth
        let haloChannel=(0..<3).map { haloWeights(halo.weights,warmth:warmth,channel:$0) }
        let n=2*r+1
        var grid=[Double](repeating:0,count:n*n*3)
        var sums=[Double](repeating:0,count:3)
        for y in 0..<n {
            for x in 0..<n {
                let radial=hypot(Double(x-r),Double(y-r))
                let base=(y*n+x)*3
                func radialSum(_ scales:[Double],_ weights:[Double]) -> Double {
                    var value=0.0
                    for j in scales.indices {
                        let lambda=max(
                            scales[j]*max(settings.spatialScale,1e-6)/pixelUM,
                            1e-6
                        )
                        value += weights[j] * exp(-radial/lambda) /
                                 (2*Double.pi*lambda*lambda)
                    }
                    return value
                }
                let c=cw[0]*radialSum(core.scales,core.weights)
                let b=cw[2]*radialSum(bloom.scales,bloom.weights)
                for channel in 0..<3 {
                    let h=cw[1]*radialSum(halo.scales,haloChannel[channel])
                    grid[base+channel]=c+h+b
                    sums[channel]+=grid[base+channel]
                }
            }
        }
        guard sums.allSatisfy({$0.isFinite && $0>0}) else {
            throw Failure.invalid("原版扩散 PSF 能量归一化失败")
        }
        for k in 0..<(n*n) {
            for c in 0..<3 { grid[k*3+c]/=sums[c] }
        }
        return (r,grid)
    }
    // OPT-07: deterministic PSF preparation cache only. No optical image,
    // RNG state or developed density survives a render. All numeric settings
    // use IEEE-754 bit patterns, not approximate equality.
    struct PSFKey: Equatable {
        let family: Family
        let active: Bool
        let width: Int
        let height: Int
        let values: [UInt64]

        init(width:Int,height:Int,pixelUM:Double,settings:Settings) {
            self.family=settings.family
            self.active=settings.active
            self.width=width
            self.height=height
            self.values=[
                pixelUM,settings.strength,settings.spatialScale,settings.haloWarmth,
                settings.coreIntensity,settings.coreSize,settings.haloIntensity,
                settings.haloSize,settings.bloomIntensity,settings.bloomSize
            ].map { $0.bitPattern }
        }
    }

    private final class PSFCache {
        typealias Kernel = (radius:Int,data:[Double])
        private let lock=NSLock()
        private var entry:(key:PSFKey,kernel:Kernel)?
        private var generation:UInt64=0
        private let maximumBytes=1024*1024

        func lookup(_ key:PSFKey) -> (kernel:Kernel?,generation:UInt64) {
            lock.lock()
            defer {lock.unlock()}
            return (entry?.key==key ? entry?.kernel : nil,generation)
        }

        func store(_ key:PSFKey,kernel:Kernel,generation expected:UInt64) {
            lock.lock()
            defer {lock.unlock()}
            guard expected==generation,!Task.isCancelled,
                  kernel.data.count<=maximumBytes/MemoryLayout<Double>.stride else {return}
            entry=(key,kernel)
        }

        func clear() {
            lock.lock()
            defer {lock.unlock()}
            generation &+= 1
            entry=nil
        }
    }

    private static let psfCache=PSFCache()
    static func clearPreparedPSFCache() { psfCache.clear() }

    static func preparedPSF(width:Int,height:Int,pixelUM:Double,
                            settings:Settings) throws -> (radius:Int,data:[Double]) {
        try Task.checkCancellation()
        try settings.validate()
        let key=PSFKey(width:width,height:height,pixelUM:pixelUM,settings:settings)
        let cached=psfCache.lookup(key)
        if let kernel=cached.kernel {return kernel}
        let kernel=try psf(width:width,height:height,pixelUM:pixelUM,settings:settings)
        try Task.checkCancellation()
        psfCache.store(key,kernel:kernel,generation:cached.generation)
        return kernel
    }

    private static func pow2(_ n:Int) throws -> Int {
        guard n>0,n<=32768 else {
            throw Failure.invalid("原版扩散 FFT 尺寸超出安全上限，禁止降低精度")
        }
        var k=1
        while k<n { k*=2 }
        return k
    }
    private static func fft1Frozen(_ real:inout [Double],_ imag:inout [Double],
                             inverse:Bool) {
        let n=real.count
        var j=0
        for i in 1..<n {
            var bit=n>>1
            while j&bit != 0 { j^=bit; bit>>=1 }
            j^=bit
            if i<j {
                real.swapAt(i,j); imag.swapAt(i,j)
            }
        }
        var len=2
        while len<=n {
            let a=(inverse ? 2.0 : -2.0)*Double.pi/Double(len)
            let wr=cos(a),wi=sin(a)
            for first in stride(from:0,to:n,by:len) {
                var ur=1.0,ui=0.0
                for k in 0..<(len>>1) {
                    let left=first+k,right=left+(len>>1)
                    let tr=real[right]*ur-imag[right]*ui
                    let ti=real[right]*ui+imag[right]*ur
                    real[right]=real[left]-tr
                    imag[right]=imag[left]-ti
                    real[left]+=tr;imag[left]+=ti
                    let nextR=ur*wr-ui*wi
                    ui=ur*wi+ui*wr;ur=nextR
                }
            }
            len*=2
        }
        if inverse {
            let scale=1.0/Double(n)
            for k in real.indices { real[k]*=scale;imag[k]*=scale }
        }
    }
    private static func fft1(_ real:inout [Double],_ imag:inout [Double],
                             inverse:Bool) {
        let n=real.count
        precondition(n==imag.count && n>=1 && n.nonzeroBitCount==1)
        real.withUnsafeMutableBufferPointer { rp in
            imag.withUnsafeMutableBufferPointer { ip in
                let real=rp.baseAddress!,imag=ip.baseAddress!
        var j=0
        for i in 1..<n {
            var bit=n>>1
            while j&bit != 0 { j^=bit; bit>>=1 }
            j^=bit
            if i<j {
                let r=real[i],v=imag[i]
                real[i]=real[j];imag[i]=imag[j]
                real[j]=r;imag[j]=v
            }
        }
        var len=2
        while len<=n {
            let a=(inverse ? 2.0 : -2.0)*Double.pi/Double(len)
            let wr=cos(a),wi=sin(a)
            for first in stride(from:0,to:n,by:len) {
                var ur=1.0,ui=0.0
                for k in 0..<(len>>1) {
                    let left=first+k,right=left+(len>>1)
                    let tr=real[right]*ur-imag[right]*ui
                    let ti=real[right]*ui+imag[right]*ur
                    real[right]=real[left]-tr
                    imag[right]=imag[left]-ti
                    real[left]+=tr;imag[left]+=ti
                    let nextR=ur*wr-ui*wi
                    ui=ur*wi+ui*wr;ur=nextR
                }
            }
            len*=2
        }
        if inverse {
            let scale=1.0/Double(n)
            for k in 0..<n { real[k]*=scale;imag[k]*=scale }
        }
            }
        }
    }
    // Test the exact 1D production butterfly against its frozen pre-151
    // operation sequence, in both directions with signed and mixed inputs.
    static func verifyExactButterfly() {
        for n in [1,2,4,8,32,128,512,2048,8192,32768] {
            for inverse in [false,true] {
                var r=(0..<n).map{Double(($0*37+13)%997)/313.0-1.0}
                var i=(0..<n).map{Double(($0*19+17)%499)/251.0-1.0}
                r[0] = -0.0;i[0] = 0.0
                var rr=r,ii=i
                fft1Frozen(&rr,&ii,inverse:inverse)
                fft1(&r,&i,inverse:inverse)
                precondition(r.map{$0.bitPattern}==rr.map{$0.bitPattern} &&
                    i.map{$0.bitPattern}==ii.map{$0.bitPattern},
                    "Build151 Double FFT butterfly differs")
            }
        }
    }
    private static func fft2(_ real:inout [Double],_ imag:inout [Double],
                             width:Int,height:Int,inverse:Bool) {
        // Build91 CPU Double: keep one pair of row scratch arrays and one
        // pair of column scratch arrays for the WHOLE FFT2 invocation.
        // Historical code allocated fresh heap arrays for every row and
        // every column (and for each of three RGB channels).
        // The one-dimensional butterfly ORDER remains bit-for-bit the
        // same: rows then columns, original fft1 untouched.
        var rowReal=[Double](repeating:0,count:width)
        var rowImag=[Double](repeating:0,count:width)
        for y in 0..<height {
            let origin=y*width
            for x in 0..<width {
                rowReal[x]=real[origin+x]
                rowImag[x]=imag[origin+x]
            }
            fft1(&rowReal,&rowImag,inverse:inverse)
            for x in 0..<width {
                real[origin+x]=rowReal[x]
                imag[origin+x]=rowImag[x]
            }
        }
        var colReal=[Double](repeating:0,count:height)
        var colImag=[Double](repeating:0,count:height)
        for x in 0..<width {
            for y in 0..<height {
                colReal[y]=real[y*width+x]
                colImag[y]=imag[y*width+x]
            }
            fft1(&colReal,&colImag,inverse:inverse)
            for y in 0..<height {
                real[y*width+x]=colReal[y]
                imag[y*width+x]=colImag[y]
            }
        }
    }
    // OPT29: prepare the ORIGINAL recurrence, not sin/cos at each k.
    // Every block starts from the same (1,+0), so a shared table has the
    // identical IEEE-754 words to recomputing it per block. Keep separate
    // forward/inverse plans, unchanged scalar butterfly order and scaling.
    private struct ExactFFTPlan {
        let n:Int
        let inverse:Bool
        let reverse:[Int]
        let tr:[Double]
        let ti:[Double]
        init(_ n:Int,inverse:Bool) {
            precondition(n>0 && n.nonzeroBitCount==1)
            self.n=n;self.inverse=inverse
            var rev=[Int](repeating:0,count:n)
            var j=0
            if n>1 {
                for i in 1..<n {
                    var bit=n>>1
                    while j&bit != 0 {j^=bit;bit>>=1}
                    j^=bit;rev[i]=j
                }
            }
            var r=[Double](repeating:0,count:n-1)
            var im=[Double](repeating:0,count:n-1)
            var len=2
            while len<=n {
                let half=len>>1,offset=half-1
                let a=(inverse ? 2.0 : -2.0)*Double.pi/Double(len)
                let wr=cos(a),wi=sin(a)
                var ur=1.0,ui=0.0
                for k in 0..<half {
                    r[offset+k]=ur;im[offset+k]=ui
                    let nextR=ur*wr-ui*wi
                    ui=ur*wi+ui*wr;ur=nextR
                }
                len*=2
            }
            reverse=rev;tr=r;ti=im
        }
        @inline(__always)
        func transform(_ real:UnsafeMutablePointer<Double>,_ imag:UnsafeMutablePointer<Double>) {
            reverse.withUnsafeBufferPointer { rev in
                for i in 1..<n {
                    let j=rev[i]
                    if i<j {
                        let r=real[i],v=imag[i]
                        real[i]=real[j];imag[i]=imag[j]
                        real[j]=r;imag[j]=v
                    }
                }
            }
            tr.withUnsafeBufferPointer { rp in
                ti.withUnsafeBufferPointer { ip in
                    var len=2
                    while len<=n {
                        let half=len>>1,offset=half-1
                        for first in stride(from:0,to:n,by:len) {
                            for k in 0..<half {
                                let ur=rp[offset+k],ui=ip[offset+k]
                                let left=first+k,right=left+half
                                let r=real[right]*ur-imag[right]*ui
                                let i=real[right]*ui+imag[right]*ur
                                real[right]=real[left]-r
                                imag[right]=imag[left]-i
                                real[left]+=r;imag[left]+=i
                            }
                        }
                        len*=2
                    }
                }
            }
            if inverse {
                let scale=1.0/Double(n)
                for k in 0..<n {real[k]*=scale;imag[k]*=scale}
            }
        }
        func transform(_ real:inout [Double],_ imag:inout [Double]) {
            precondition(real.count==n && imag.count==n)
            real.withUnsafeMutableBufferPointer { rp in
                imag.withUnsafeMutableBufferPointer { ip in
                    transform(rp.baseAddress!,ip.baseAddress!)
                }
            }
        }
    }

    /// Exact Float64 real-to-complex / complex-to-real 1D FFT of length N (power of 2 >= 2)
    /// backed by a length-(N/2) complex ExactFFTPlan. Mathematically equivalent to
    /// NumPy/SciPy rfft/irfft at IEEE 754 Float64 precision.
    private final class ExactRealFFTPlan {
        let n: Int
        let half: Int
        let inverse: Bool
        let plan: ExactFFTPlan
        let wr: [Double]
        let wi: [Double]

        init(_ n: Int, inverse: Bool) {
            precondition(n >= 2 && n.nonzeroBitCount == 1)
            self.n = n
            self.half = n >> 1
            self.inverse = inverse
            self.plan = ExactFFTPlan(half, inverse: inverse)
            var c = [Double](repeating: 0.0, count: half)
            var s = [Double](repeating: 0.0, count: half)
            let sign = inverse ? 2.0 : -2.0
            for k in 0..<half {
                let angle = sign * Double.pi * Double(k) / Double(n)
                c[k] = cos(angle)
                s[k] = sin(angle)
            }
            self.wr = c
            self.wi = s
        }

        @inline(__always)
        func forwardRow(
            _ input: UnsafePointer<Double>,
            _ outReal: UnsafeMutablePointer<Double>,
            _ outImag: UnsafeMutablePointer<Double>,
            scratchReal sr: UnsafeMutablePointer<Double>,
            scratchImag si: UnsafeMutablePointer<Double>
        ) {
            for k in 0..<half {
                sr[k] = input[k << 1]
                si[k] = input[(k << 1) | 1]
            }
            plan.transform(sr, si)
            outReal[0] = sr[0] + si[0]
            outImag[0] = 0.0
            outReal[half] = sr[0] - si[0]
            outImag[half] = 0.0
            wr.withUnsafeBufferPointer { wrp in
                wi.withUnsafeBufferPointer { wip in
                    let c = wrp.baseAddress!, s = wip.baseAddress!
                    for k in 1..<half {
                        let nk = half - k
                        let ar = sr[k], ai = si[k]
                        let br = sr[nk], bi = -si[nk]
                        let er = 0.5 * (ar + br)
                        let ei = 0.5 * (ai + bi)
                        let orVal = 0.5 * (ai - bi)
                        let oiVal = -0.5 * (ar - br)
                        let ck = c[k], sk = s[k]
                        outReal[k] = er + (ck * orVal - sk * oiVal)
                        outImag[k] = ei + (ck * oiVal + sk * orVal)
                    }
                }
            }
        }

        @inline(__always)
        func inverseRow(
            _ inReal: UnsafePointer<Double>,
            _ inImag: UnsafePointer<Double>,
            _ output: UnsafeMutablePointer<Double>,
            scratchReal sr: UnsafeMutablePointer<Double>,
            scratchImag si: UnsafeMutablePointer<Double>
        ) {
            sr[0] = 0.5 * (inReal[0] + inReal[half])
            si[0] = 0.5 * (inReal[0] - inReal[half])
            wr.withUnsafeBufferPointer { wrp in
                wi.withUnsafeBufferPointer { wip in
                    let c = wrp.baseAddress!, s = wip.baseAddress!
                    for k in 1..<half {
                        let nk = half - k
                        let ar = inReal[k], ai = inImag[k]
                        let br = inReal[nk], bi = -inImag[nk]
                        let er = 0.5 * (ar + br)
                        let ei = 0.5 * (ai + bi)
                        let dr = 0.5 * (ar - br)
                        let di = 0.5 * (ai - bi)
                        let ck = c[k], sk = s[k]
                        let orVal = dr * ck - di * sk
                        let oiVal = dr * sk + di * ck
                        sr[k] = er - oiVal
                        si[k] = ei + orVal
                    }
                }
            }
            plan.transform(sr, si)
            for k in 0..<half {
                output[k << 1] = sr[k]
                output[(k << 1) | 1] = si[k]
            }
        }
    }

    // Rows are contiguous and can be transformed in place. For the columns,
    // gather 16 neighboring columns a row at a time, transform each column
    // independently, then scatter a row at a time. No extra whole grid.
    // This is memory-access blocking ONLY: no independent optical tiles.
    private static let fftColumnBlock=16
    // Candidate only: disjoint transforms share immutable plans and existing
    // buffers; no extra full grid, no changed butterfly or complex multiply.
    private static func transformSpans(_ r:UnsafeMutablePointer<Double>,_ i:UnsafeMutablePointer<Double>,
        count:Int,step:Int,plan:ExactFFTPlan,workers:Int) {
        if workers>1 && count>1 {
            let activeWorkers=min(workers,count)
            DispatchQueue.concurrentPerform(iterations:activeWorkers) {worker in
                let first=count*worker/activeWorkers,last=count*(worker+1)/activeWorkers
                for k in first..<last {
                    plan.transform(r.advanced(by:k*step),i.advanced(by:k*step))
                }
            }
        } else {
            for k in 0..<count {plan.transform(r.advanced(by:k*step),i.advanced(by:k*step))}
        }
    }

    private static func fft2Prepared(_ real:inout [Double],_ imag:inout [Double],
        width:Int,height:Int,row:ExactFFTPlan,column:ExactFFTPlan,
        blockReal:inout [Double],blockImag:inout [Double],workers:Int=1,
        zeroTail:(first:Int,real:[Double],imag:[Double])?=nil) throws {
        let block=min(fftColumnBlock,width)
        precondition(row.n==width && column.n==height &&
                     blockReal.count==block*height && blockImag.count==block*height)
        try real.withUnsafeMutableBufferPointer { rp in
            try imag.withUnsafeMutableBufferPointer { ip in
                let r=rp.baseAddress!,i=ip.baseAddress!
                // Only forward image transforms have proven all-+0 rows
                // beyond the reflected input. Copy the *actual transformed*
                // zero row (including signed zeros), never assume FFT(+0)=+0.
                let activeRows=zeroTail?.first ?? height
                precondition(activeRows>=0 && activeRows<=height)
                for y in stride(from:0,to:activeRows,by:32) {
                    try Task.checkCancellation()
                    transformSpans(r.advanced(by:y*width),i.advanced(by:y*width),
                        count:min(32,activeRows-y),step:width,plan:row,workers:workers)
                }
                if let zeroTail {
                    precondition(zeroTail.real.count==width && zeroTail.imag.count==width)
                    try zeroTail.real.withUnsafeBufferPointer { zr in
                        try zeroTail.imag.withUnsafeBufferPointer { zi in
                            for y in activeRows..<height {
                                if y & 31 == 0 {try Task.checkCancellation()}
                                r.advanced(by:y*width).update(from:zr.baseAddress!,count:width)
                                i.advanced(by:y*width).update(from:zi.baseAddress!,count:width)
                            }
                        }
                    }
                }
                try blockReal.withUnsafeMutableBufferPointer { br in
                    try blockImag.withUnsafeMutableBufferPointer { bi in
                        let cr=br.baseAddress!,ci=bi.baseAddress!
                        for x in stride(from:0,to:width,by:block) {
                            try Task.checkCancellation()
                            let count=min(block,width-x)
                            for y in 0..<height {
                                let origin=y*width+x
                                for c in 0..<count {
                                    cr[c*height+y]=r[origin+c];ci[c*height+y]=i[origin+c]
                                }
                            }
                            transformSpans(cr,ci,count:count,step:height,plan:column,workers:workers)
                            for y in 0..<height {
                                let origin=y*width+x
                                for c in 0..<count {
                                    r[origin+c]=cr[c*height+y];i[origin+c]=ci[c*height+y]
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    static func verifyPreparedButterfly() {
        // Non-block-aligned active row count, rectangular grids and
        // exact signed-zero comparison against the unshortened forward FFT.
        for (w,h,active) in [(8,16,3),(64,128,37),(32,64,64),(16,32,0)] {
            let row=ExactFFTPlan(w,inverse:false),column=ExactFFTPlan(h,inverse:false)
            var r=[Double](repeating:0,count:w*h),i=r
            for k in 0..<(active*w) {
                r[k]=Double(k%17)-8.0
                i[k]=k%2==0 ? -0.0 : 0.0
            }
            var expectedR=r,expectedI=i
            var br=[Double](repeating:0,count:min(fftColumnBlock,w)*h),bi=br
            try! fft2Prepared(&expectedR,&expectedI,width:w,height:h,row:row,column:column,
                              blockReal:&br,blockImag:&bi,workers:1)
            var zr=[Double](repeating:0,count:w),zi=zr
            row.transform(&zr,&zi)
            try! fft2Prepared(&r,&i,width:w,height:h,row:row,column:column,
                              blockReal:&br,blockImag:&bi,workers:2,zeroTail:(active,zr,zi))
            precondition(r.map{$0.bitPattern}==expectedR.map{$0.bitPattern} &&
                         i.map{$0.bitPattern}==expectedI.map{$0.bitPattern},
                         "Build162 exact zero-tail FFT parity differs")
        }
        for n in [1,2,4,8,32,128,512,2048,8192,32768] {
            for inverse in [false,true] {
                var r=(0..<n).map{Double(($0*37+13)%997)/313.0-1.0}
                var i=(0..<n).map{Double(($0*19+17)%499)/251.0-1.0}
                r[0] = -0.0;i[0] = 0.0
                var rr=r,ii=i
                fft1Frozen(&rr,&ii,inverse:inverse)
                ExactFFTPlan(n,inverse:inverse).transform(&r,&i)
                precondition(r.map{$0.bitPattern}==rr.map{$0.bitPattern} &&
                    i.map{$0.bitPattern}==ii.map{$0.bitPattern},
                    "Build155 prepared Double FFT butterfly differs")
            }
        }
    }

    /// OPT-06: explicit diagnostic-only candidate. Production calls
    /// continue using the existing radix-2 Float64 implementation.
    enum FFTBackend {
        case reference
        case accelerateCandidate
    }

    #if canImport(Accelerate)
    private final class AccelerateFFT {
        private let setup:FFTSetupD
        private let width:Int
        private let height:Int
        init(width:Int,height:Int) throws {
            self.width=width
            self.height=height
            let log2n=max(width.trailingZeroBitCount,height.trailingZeroBitCount)
            guard let value=vDSP_create_fftsetupD(vDSP_Length(log2n),FFTRadix(kFFTRadix2)) else {
                throw Failure.invalid("Double Accelerate FFT setup allocation failed")
            }
            setup=value
        }
        deinit { vDSP_destroy_fftsetupD(setup) }

        func transform(_ real:inout [Double],_ imag:inout [Double],inverse:Bool) throws {
            let w=width,h=height
            let direction=FFTDirection(inverse ? FFT_INVERSE : FFT_FORWARD)
            try real.withUnsafeMutableBufferPointer { rp in
                try imag.withUnsafeMutableBufferPointer { ip in
                    guard let r=rp.baseAddress,let i=ip.baseAddress else {
                        throw Failure.invalid("Double FFT empty plane")
                    }
                    for y in 0..<h {
                        if y & 31 == 0 { try Task.checkCancellation() }
                        var split=DSPDoubleSplitComplex(realp:r.advanced(by:y*w),imagp:i.advanced(by:y*w))
                        if w>1 {
                            vDSP_fft_zipD(setup,&split,1,vDSP_Length(w.trailingZeroBitCount),direction)
                        }
                    }
                    for x in 0..<w {
                        if x & 31 == 0 { try Task.checkCancellation() }
                        var split=DSPDoubleSplitComplex(realp:r.advanced(by:x),imagp:i.advanced(by:x))
                        if h>1 {
                            vDSP_fft_zipD(setup,&split,vDSP_Stride(w),vDSP_Length(h.trailingZeroBitCount),direction)
                        }
                    }
                    if inverse {
                        let scale=1.0/Double(w*h)
                        for k in 0..<(w*h) {
                            r[k]*=scale
                            i[k]*=scale
                        }
                    }
                }
            }
        }
    }
    #endif

    /// Explicit, bounded device diagnostic only. No change to the
    /// production FFT backend or renderer. Reference and candidate share
    /// precisely the same input, source PSF, reflection and geometry.
    static func runDeviceComparison(
        observe:(String,[String:String])->Void
    ) throws -> Bool {
        let w=512,h=384,pixelUM=100.0
        let input=(0..<(w*h*3)).map { Double(($0*37+11)%251)/251.0 }
        var passed=true
        for family in Family.allCases {
            var cfg=Settings()
            cfg.active=true
            cfg.family=family
            let start=ProcessInfo.processInfo.systemUptime
            let reference=try apply(input,width:w,height:h,pixelUM:pixelUM,
                                    settings:cfg,fftBackend:.reference,usePreparedPSFCache:false)
            let referenceSeconds=ProcessInfo.processInfo.systemUptime-start
            observe("fft_reference_ready",["family":family.rawValue,
                "seconds":String(referenceSeconds),"width":String(w),"height":String(h)])
            var compact=input
            let compactStart=ProcessInfo.processInfo.systemUptime
            try applyCompactInPlace(&compact,width:w,height:h,pixelUM:pixelUM,
                                    settings:cfg,usePreparedPSFCache:false,usePreparedFFT:false)
            let compactSeconds=ProcessInfo.processInfo.systemUptime-compactStart
            let compactEqual=zip(compact,reference).allSatisfy{$0.0.bitPattern==$0.1.bitPattern}
            passed=passed && compactEqual
            observe("fft_compact_ready",["family":family.rawValue,
                "seconds":String(compactSeconds),"bitwiseEqual":String(compactEqual),
                "scope":"fixed_full_grid_not_12MP"])
            var prepared=input
            let preparedStart=ProcessInfo.processInfo.systemUptime
            try applyCompactInPlace(&prepared,width:w,height:h,pixelUM:pixelUM,
                                    settings:cfg,usePreparedPSFCache:false)
            let preparedSeconds=ProcessInfo.processInfo.systemUptime-preparedStart
            let preparedEqual=zip(prepared,reference).allSatisfy{$0.0.bitPattern==$0.1.bitPattern}
            passed=passed && preparedEqual
            observe("fft_prepared_ready",["family":family.rawValue,
                "seconds":String(preparedSeconds),"compactSeconds":String(compactSeconds),
                "bitwiseEqual":String(preparedEqual),"scope":"fixed_full_grid_not_12MP"])
            var parallel=input
            var reusedChannels=[Int]()
            let parallelStart=ProcessInfo.processInfo.systemUptime
            try applyCompactInPlace(&parallel,width:w,height:h,pixelUM:pixelUM,
                settings:cfg,usePreparedPSFCache:false,fftWorkers:2,
                reuseIdenticalKernelRows:true,rowReuseObserver:{reusedChannels.append($0)})
            let parallelSeconds=ProcessInfo.processInfo.systemUptime-parallelStart
            let parallelEqual=zip(parallel,reference).allSatisfy{$0.0.bitPattern==$0.1.bitPattern}
            passed=passed && parallelEqual
            observe("fft_two_worker_candidate_ready",["family":family.rawValue,
                "seconds":String(parallelSeconds),"preparedSeconds":String(preparedSeconds),
                "bitwiseEqual":String(parallelEqual),"kernelRowsReusedChannels":String(reusedChannels.count),
                "scope":"fixed_full_grid_not_12MP","productionEnabled":"false"])
            let candidateStart=ProcessInfo.processInfo.systemUptime
            let candidate=try apply(input,width:w,height:h,pixelUM:pixelUM,
                                    settings:cfg,fftBackend:.accelerateCandidate,usePreparedPSFCache:false)
            let candidateSeconds=ProcessInfo.processInfo.systemUptime-candidateStart
            guard candidate.count==reference.count else {
                throw Failure.invalid("FFT diagnostic candidate size differs")
            }
            var maxAbsolute=0.0,maxScaled=0.0
            for k in reference.indices {
                let delta=abs(reference[k]-candidate[k])
                guard delta.isFinite else {throw Failure.invalid("FFT diagnostic nonfinite")}
                maxAbsolute=max(maxAbsolute,delta)
                maxScaled=max(maxScaled,delta/max(1,abs(reference[k])))
            }
            let equal=maxScaled<=1e-10
            passed = passed && equal
            observe("fft_candidate_ready",["family":family.rawValue,
                "referenceSeconds":String(referenceSeconds),"candidateSeconds":String(candidateSeconds),
                "maxAbsolute":String(maxAbsolute),"maxScaled":String(maxScaled),
                "tolerance":"1e-10","passed":String(equal)])
        }
        observe("fft_comparison_result",["passed":String(passed),"scope":"synthetic_512x384_four_families_not_full_RAW"])
        return passed
    }

    private static func reflect(_ pos:Int,dimension:Int) -> Int {
        precondition(dimension>0)
        // numpy.pad(mode="reflect") repeats its mirrored period; a
        // 1-pixel axis has no neighbour and therefore repeats the pixel.
        if dimension==1 {return 0}
        let period=2*dimension-2
        let residue=(pos%period+period)%period
        return residue<dimension ? residue : period-residue
    }
    /// Bytes of the compact full-grid convolution, excluding the caller's
    /// RGB frame and PSF. Two image grids, two nonzero kernel row spectra,
    /// one zero-row transform, plus conservative row/column scratch.
    static func compactScratchBytes(fftWidth:Int,fftHeight:Int,kernelSize:Int)->UInt64 {
        // Both directions of the two axis plans (48 bytes/axis
        // element for reverse + real/imag tables), conservative 128
        // B/axis element reserve, plus one reused 16-column complex block.
        UInt64(fftWidth)*UInt64(fftHeight)*16 +
        UInt64(fftWidth)*UInt64(kernelSize)*16 +
        UInt64(fftWidth)*48+UInt64(fftHeight)*32 +
        UInt64(fftWidth+fftHeight)*128 +
        UInt64(min(fftColumnBlock,fftWidth))*UInt64(fftHeight)*16
    }

    /// Same full-grid linear convolution. Kernel forward transform is
    /// row FFT followed by column FFT, exactly as fft2. Store only the
    /// nonzero spatial kernel rows after the row FFT; compute the FFT of
    /// an all-zero row explicitly to preserve any signed-zero words.
    /// Each kernel column is consumed immediately after its column FFT.
    /// The image's forward/inverse FFT, reflect, crop and blend are unchanged.
    /// No tiles, reduced radius, real-FFT approximation or reordered sum.
    static func applyCompactInPlace(
        _ rgb:inout [Double],width:Int,height:Int,pixelUM:Double,
        settings:Settings,usePreparedPSFCache:Bool=true,
        usePreparedFFT:Bool=true,fftWorkers:Int=1,
        reuseIdenticalKernelRows:Bool=false,rowReuseObserver:((Int)->Void)?=nil
    ) throws {
        try settings.validate()
        guard (fftWorkers==1 || fftWorkers==2),usePreparedFFT || fftWorkers==1 else {
            throw Failure.invalid("FFT candidate worker configuration invalid")
        }
        guard width>0,height>0,width<=Int.max/height/3,
              rgb.count==width*height*3,rgb.allSatisfy({$0.isFinite}) else {
            throw Failure.invalid("紧凑原版扩散需要完整有限的 Double RGB 光子帧")
        }
        if !settings.active || settings.strength<=0 || settings.spatialScale<=0 {return}
        let fraction=scatterFraction(settings)
        if fraction<=0 {return}
        let r=try radius(width:width,height:height,pixelUM:pixelUM,settings:settings)
        let ks=2*r+1,paddedW=width+2*r,paddedH=height+2*r
        let fftW=try pow2(paddedW+ks-1),fftH=try pow2(paddedH+ks-1)
        let grid=fftW*fftH
        // Include one entire potential COW RGB allocation, even if the
        // production frame is uniquely owned. No future-release credit.
        let required=compactScratchBytes(fftWidth:fftW,fftHeight:fftH,kernelSize:ks) +
            UInt64(ks)*UInt64(ks)*24+UInt64(rgb.count)*8
        let available:UInt64
        #if os(iOS)
        available=UInt64(os_proc_available_memory())
        #else
        available=ProcessInfo.processInfo.physicalMemory/3
        #endif
        guard available>0,required<=(available/10)*8 else {
            throw Failure.invalid("原版紧凑 Double FFT 尚需 \(required/1_000_000) MB，当前可分配 \(available/1_000_000) MB；不缩图、不缩 PSF")
        }
        let kernel=try (usePreparedPSFCache
            ? preparedPSF(width:width,height:height,pixelUM:pixelUM,settings:settings)
            : psf(width:width,height:height,pixelUM:pixelUM,settings:settings))
        var ar=[Double](repeating:0,count:grid),ai=[Double](repeating:0,count:grid)
        var kr=[Double](repeating:0,count:ks*fftW),ki=[Double](repeating:0,count:ks*fftW)
        var rr=[Double](repeating:0,count:fftW),ri=[Double](repeating:0,count:fftW)
        var zr=[Double](repeating:0,count:fftW),zi=[Double](repeating:0,count:fftW)
        let forwardRow=usePreparedFFT ? ExactFFTPlan(fftW,inverse:false) : nil
        let forwardColumn=usePreparedFFT ? ExactFFTPlan(fftH,inverse:false) : nil
        let inverseRow=usePreparedFFT ? ExactFFTPlan(fftW,inverse:true) : nil
        let inverseColumn=usePreparedFFT ? ExactFFTPlan(fftH,inverse:true) : nil
        let block=usePreparedFFT ? min(fftColumnBlock,fftW) : 1
        var blockReal=[Double](repeating:0,count:block*fftH)
        var blockImag=[Double](repeating:0,count:block*fftH)
        if let forwardRow {forwardRow.transform(&zr,&zi)}
        else {fft1(&zr,&zi,inverse:false)}
        var cr=[Double](repeating:0,count:fftH),ci=[Double](repeating:0,count:fftH)
        func zero(_ x:inout [Double]) {
            let bytes=x.count*MemoryLayout<Double>.stride
            x.withUnsafeMutableBufferPointer {if let ptr=$0.baseAddress {_=memset(ptr,0,bytes)}}
        }
        for c in 0..<3 {
            try Task.checkCancellation()
            if c>0 {zero(&ar);zero(&ai)}
            // Exact reflect mapping: interior is contiguous; only the
            // two margins require reflection. No additional scratch allocation.
            try rgb.withUnsafeBufferPointer { source in
                try ar.withUnsafeMutableBufferPointer { destination in
                    let src=source.baseAddress!,dst=destination.baseAddress!
                    for y in 0..<paddedH {
                        if y & 31 == 0 {try Task.checkCancellation()}
                        let sy=reflect(y-r,dimension:height)
                        let row=src+sy*width*3+c,out=dst+y*fftW
                        for x in 0..<r {out[x]=row[reflect(x-r,dimension:width)*3]}
                        for x in 0..<width {out[x+r]=row[x*3]}
                        for x in (r+width)..<paddedW {out[x]=row[reflect(x-r,dimension:width)*3]}
                    }
                }
            }
            if let forwardRow,let forwardColumn {
                try fft2Prepared(&ar,&ai,width:fftW,height:fftH,row:forwardRow,column:forwardColumn,
                                 blockReal:&blockReal,blockImag:&blockImag,workers:fftWorkers,
                                 zeroTail:(paddedH,zr,zi))
            } else {fft2(&ar,&ai,width:fftW,height:fftH,inverse:false)}
            // The row spectra remain untouched during column transforms.
            // Reuse only when EVERY actual source kernel Double word matches
            // the previous channel, including signed zero; no full-grid retention.
            var identicalRows=reuseIdenticalKernelRows && c>0
            if identicalRows {
                for k in 0..<(ks*ks) {
                    if k & 4095 == 0 {try Task.checkCancellation()}
                    if kernel.data[k*3+c].bitPattern != kernel.data[k*3+c-1].bitPattern {
                        identicalRows=false;break
                    }
                }
            }
            if identicalRows {rowReuseObserver?(c)}
            else {
                for y in 0..<ks {
                    if y & 31 == 0 {try Task.checkCancellation()}
                    zero(&rr);zero(&ri)
                    for x in 0..<ks {rr[x]=kernel.data[(y*ks+x)*3+c]}
                    if let forwardRow {forwardRow.transform(&rr,&ri)}
                    else {fft1(&rr,&ri,inverse:false)}
                    let origin=y*fftW
                    rr.withUnsafeBufferPointer { source in
                        kr.withUnsafeMutableBufferPointer { target in
                            target.baseAddress!.advanced(by:origin).update(from:source.baseAddress!,count:fftW)
                        }
                    }
                    ri.withUnsafeBufferPointer { source in
                        ki.withUnsafeMutableBufferPointer { target in
                            target.baseAddress!.advanced(by:origin).update(from:source.baseAddress!,count:fftW)
                        }
                    }
                }
            }
            if let forwardColumn {
                // Reuse exactly the same column work block as the image
                // FFT. Adjacent columns read contiguous kernel/image rows.
                // Each element retains the old complex multiply order.
                try ar.withUnsafeMutableBufferPointer { ap in
                    try ai.withUnsafeMutableBufferPointer { bp in
                        try blockReal.withUnsafeMutableBufferPointer { br in
                            try blockImag.withUnsafeMutableBufferPointer { bi in
                                let a=ap.baseAddress!,b=bp.baseAddress!
                                let c=br.baseAddress!,d=bi.baseAddress!
                                for x in stride(from:0,to:fftW,by:block) {
                                    try Task.checkCancellation()
                                    let count=min(block,fftW-x)
                                    // Split populated and padded rows; preserve
                                    // the transformed zero row's exact signed bits.
                                    for y in 0..<ks {
                                        let offset=y*fftW+x
                                        for j in 0..<count {
                                            let k=j*fftH+y
                                            c[k]=kr[offset+j];d[k]=ki[offset+j]
                                        }
                                    }
                                    for j in 0..<count {
                                        let real=zr[x+j],imag=zi[x+j],base=j*fftH
                                        for y in ks..<fftH {
                                            c[base+y]=real;d[base+y]=imag
                                        }
                                    }
                                    transformSpans(c,d,count:count,step:fftH,plan:forwardColumn,workers:fftWorkers)
                                    for y in 0..<fftH {
                                        let offset=y*fftW+x
                                        for j in 0..<count {
                                            let k=j*fftH+y,i=offset+j
                                            let real=a[i]*c[k]-b[i]*d[k]
                                            let imag=a[i]*d[k]+b[i]*c[k]
                                            a[i]=real;b[i]=imag
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            } else {
            for x in 0..<fftW {
                if x & 31 == 0 {try Task.checkCancellation()}
                for y in 0..<fftH {
                    if y<ks {cr[y]=kr[y*fftW+x];ci[y]=ki[y*fftW+x]}
                    else {cr[y]=zr[x];ci[y]=zi[x]}
                }
                fft1(&cr,&ci,inverse:false)
                for y in 0..<fftH {
                    let i=y*fftW+x
                    let real=ar[i]*cr[y]-ai[i]*ci[y]
                    let imag=ar[i]*ci[y]+ai[i]*cr[y]
                    ar[i]=real;ai[i]=imag
                }
            }
            }
            try Task.checkCancellation()
            if let inverseRow,let inverseColumn {
                try fft2Prepared(&ar,&ai,width:fftW,height:fftH,row:inverseRow,column:inverseColumn,
                                 blockReal:&blockReal,blockImag:&blockImag,workers:fftWorkers)
            } else {fft2(&ar,&ai,width:fftW,height:fftH,inverse:true)}
            // All source pixels of this channel have been consumed by
            // the FFT. Other channels have not been modified.
            for y in 0..<height {
                if y & 31 == 0 {try Task.checkCancellation()}
                for x in 0..<width {
                    let k=(y*width+x)*3+c
                    let blurred=ar[(y+2*r)*fftW+(x+2*r)]
                    rgb[k]=(1-fraction)*rgb[k]+fraction*blurred
                }
            }
        }
        guard rgb.allSatisfy({$0.isFinite}) else {
            throw Failure.invalid("原版紧凑 FFT 输出包含 Inf/NaN")
        }
    }

    /// Working memory for exact Float64 real-to-complex 2D FFT (half-spectrum columns).
    static func compactRealScratchBytes(fftWidth: Int, fftHeight: Int, kernelSize: Int) -> UInt64 {
        let halfW = fftWidth / 2 + 1
        return UInt64(halfW) * UInt64(fftHeight) * 16 +
            UInt64(halfW) * UInt64(kernelSize) * 16 +
            UInt64(fftWidth) * 64 + UInt64(fftHeight) * 128 +
            UInt64(min(fftColumnBlock, halfW)) * UInt64(fftHeight) * 16
    }

    /// Exact Float64 real-to-complex 2D FFT linear convolution (rfft2 / irfft2).
    /// Exploits Hermitian symmetry of real-valued images and PSFs to halve
    /// spectral grid memory and column-FFT work, and runs inverse row FFTs only
    /// on the `height` output rows. Preserves full PSF, reflect boundary, and
    /// IEEE 754 Float64 accuracy (~1e-14 vs full complex reference).
    static func applyCompactRealInPlace(
        _ rgb: inout [Double], width: Int, height: Int, pixelUM: Double,
        settings: Settings, usePreparedPSFCache: Bool = true,
        fftWorkers: Int = 1, reuseIdenticalKernelRows: Bool = false,
        rowReuseObserver: ((Int) -> Void)? = nil
    ) throws {
        try settings.validate()
        guard (1...4).contains(fftWorkers) else {
            throw Failure.invalid("实数 FFT 线程数配置无效")
        }
        guard width > 0, height > 0, width <= Int.max / height / 3,
              rgb.count == width * height * 3, rgb.allSatisfy({ $0.isFinite }) else {
            throw Failure.invalid("实数原版扩散需要完整有限的 Double RGB 光子帧")
        }
        if !settings.active || settings.strength <= 0 || settings.spatialScale <= 0 { return }
        let fraction = scatterFraction(settings)
        if fraction <= 0 { return }
        let r = try radius(width: width, height: height, pixelUM: pixelUM, settings: settings)
        let ks = 2 * r + 1, paddedW = width + 2 * r, paddedH = height + 2 * r
        let fftW = max(2, try pow2(paddedW + ks - 1))
        let fftH = try pow2(paddedH + ks - 1)
        let halfW = fftW / 2 + 1
        let grid = halfW * fftH
        let required = compactRealScratchBytes(fftWidth: fftW, fftHeight: fftH, kernelSize: ks) +
            UInt64(ks) * UInt64(ks) * 24 + UInt64(rgb.count) * 8
        let available: UInt64
        #if os(iOS)
        available = UInt64(os_proc_available_memory())
        #else
        available = ProcessInfo.processInfo.physicalMemory / 3
        #endif
        guard available > 0, required <= (available / 10) * 8 else {
            throw Failure.invalid("原版实数 Double FFT 尚需 \(required / 1_000_000) MB，当前可分配 \(available / 1_000_000) MB；不缩图、不缩 PSF")
        }
        let kernel = try (usePreparedPSFCache
            ? preparedPSF(width: width, height: height, pixelUM: pixelUM, settings: settings)
            : psf(width: width, height: height, pixelUM: pixelUM, settings: settings))
        var ar = [Double](repeating: 0.0, count: grid)
        var ai = [Double](repeating: 0.0, count: grid)
        var kr = [Double](repeating: 0.0, count: ks * halfW)
        var ki = [Double](repeating: 0.0, count: ks * halfW)
        let forwardRow = ExactRealFFTPlan(fftW, inverse: false)
        let inverseRow = ExactRealFFTPlan(fftW, inverse: true)
        let forwardColumn = ExactFFTPlan(fftH, inverse: false)
        let inverseColumn = ExactFFTPlan(fftH, inverse: true)
        let block = min(fftColumnBlock, halfW)
        var blockReal = [Double](repeating: 0.0, count: block * fftH)
        var blockImag = [Double](repeating: 0.0, count: block * fftH)
        var workerRows = [Double](repeating: 0.0, count: fftWorkers * fftW)
        var workerSR = [Double](repeating: 0.0, count: fftWorkers * (fftW >> 1))
        var workerSI = [Double](repeating: 0.0, count: fftWorkers * (fftW >> 1))
        let halfLen = fftW >> 1

        func zero(_ x: inout [Double]) {
            let bytes = x.count * MemoryLayout<Double>.stride
            x.withUnsafeMutableBufferPointer { if let ptr = $0.baseAddress { _ = memset(ptr, 0, bytes) } }
        }

        for c in 0..<3 {
            try Task.checkCancellation()
            if c > 0 { zero(&ar); zero(&ai) }

            // 1. Reflect-pad each row into thread-local buffer and run real 1D forward FFT directly into half-spectrum grid.
            try rgb.withUnsafeBufferPointer { source in
                try ar.withUnsafeMutableBufferPointer { ap in
                    try ai.withUnsafeMutableBufferPointer { bp in
                        try workerRows.withUnsafeMutableBufferPointer { wrp in
                            try workerSR.withUnsafeMutableBufferPointer { srp in
                                try workerSI.withUnsafeMutableBufferPointer { sip in
                                    let src = source.baseAddress!
                                    let outR = ap.baseAddress!, outI = bp.baseAddress!
                                    let rowScratch = wrp.baseAddress!
                                    let srBase = srp.baseAddress!, siBase = sip.baseAddress!
                                    for yStart in stride(from: 0, to: paddedH, by: 32) {
                                        try Task.checkCancellation()
                                        let batch = min(32, paddedH - yStart)
                                        let activeWorkers = min(fftWorkers, batch)
                                        let runRows: (Int) -> Void = { worker in
                                            let lo = yStart + batch * worker / activeWorkers
                                            let hi = yStart + batch * (worker + 1) / activeWorkers
                                            let rb = rowScratch + worker * fftW
                                            let sr = srBase + worker * halfLen
                                            let si = siBase + worker * halfLen
                                            for y in lo..<hi {
                                                let sy = reflect(y - r, dimension: height)
                                                let row = src + sy * width * 3 + c
                                                for x in 0..<r { rb[x] = row[reflect(x - r, dimension: width) * 3] }
                                                for x in 0..<width { rb[x + r] = row[x * 3] }
                                                for x in (r + width)..<paddedW { rb[x] = row[reflect(x - r, dimension: width) * 3] }
                                                if paddedW < fftW {
                                                    _ = memset(rb + paddedW, 0, (fftW - paddedW) * MemoryLayout<Double>.stride)
                                                }
                                                forwardRow.forwardRow(rb, outR + y * halfW, outI + y * halfW, scratchReal: sr, scratchImag: si)
                                            }
                                        }
                                        if activeWorkers > 1 {
                                            DispatchQueue.concurrentPerform(iterations: activeWorkers, execute: runRows)
                                        } else {
                                            runRows(0)
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }

            // 2. Forward column FFT over only halfW = fftW/2 + 1 columns.
            try ar.withUnsafeMutableBufferPointer { ap in
                try ai.withUnsafeMutableBufferPointer { bp in
                    try blockReal.withUnsafeMutableBufferPointer { br in
                        try blockImag.withUnsafeMutableBufferPointer { bi in
                            let a = ap.baseAddress!, b = bp.baseAddress!
                            let cr = br.baseAddress!, ci = bi.baseAddress!
                            for x in stride(from: 0, to: halfW, by: block) {
                                try Task.checkCancellation()
                                let count = min(block, halfW - x)
                                for y in 0..<fftH {
                                    let origin = y * halfW + x
                                    for j in 0..<count {
                                        cr[j * fftH + y] = a[origin + j]
                                        ci[j * fftH + y] = b[origin + j]
                                    }
                                }
                                transformSpans(cr, ci, count: count, step: fftH, plan: forwardColumn, workers: fftWorkers)
                                for y in 0..<fftH {
                                    let origin = y * halfW + x
                                    for j in 0..<count {
                                        a[origin + j] = cr[j * fftH + y]
                                        b[origin + j] = ci[j * fftH + y]
                                    }
                                }
                            }
                        }
                    }
                }
            }

            // 3. Kernel real row FFT (reused if identical bit-for-bit to previous channel).
            var identicalRows = reuseIdenticalKernelRows && c > 0
            if identicalRows {
                for k in 0..<(ks * ks) {
                    if k & 4095 == 0 { try Task.checkCancellation() }
                    if kernel.data[k * 3 + c].bitPattern != kernel.data[k * 3 + c - 1].bitPattern {
                        identicalRows = false; break
                    }
                }
            }
            if identicalRows {
                rowReuseObserver?(c)
            } else {
                try kr.withUnsafeMutableBufferPointer { krp in
                    try ki.withUnsafeMutableBufferPointer { kip in
                        try workerRows.withUnsafeMutableBufferPointer { wrp in
                            try workerSR.withUnsafeMutableBufferPointer { srp in
                                try workerSI.withUnsafeMutableBufferPointer { sip in
                                    let outKR = krp.baseAddress!, outKI = kip.baseAddress!
                                    let rb = wrp.baseAddress!
                                    let sr = srp.baseAddress!, si = sip.baseAddress!
                                    for y in 0..<ks {
                                        if y & 31 == 0 { try Task.checkCancellation() }
                                        for x in 0..<ks { rb[x] = kernel.data[(y * ks + x) * 3 + c] }
                                        if ks < fftW {
                                            _ = memset(rb + ks, 0, (fftW - ks) * MemoryLayout<Double>.stride)
                                        }
                                        forwardRow.forwardRow(rb, outKR + y * halfW, outKI + y * halfW, scratchReal: sr, scratchImag: si)
                                    }
                                }
                            }
                        }
                    }
                }
            }

            // 4. Kernel column FFT + complex multiply over halfW columns, then inverse column FFT.
            try ar.withUnsafeMutableBufferPointer { ap in
                try ai.withUnsafeMutableBufferPointer { bp in
                    try blockReal.withUnsafeMutableBufferPointer { br in
                        try blockImag.withUnsafeMutableBufferPointer { bi in
                            let a = ap.baseAddress!, b = bp.baseAddress!
                            let cr = br.baseAddress!, ci = bi.baseAddress!
                            for x in stride(from: 0, to: halfW, by: block) {
                                try Task.checkCancellation()
                                let count = min(block, halfW - x)
                                for y in 0..<ks {
                                    let offset = y * halfW + x
                                    for j in 0..<count {
                                        let k = j * fftH + y
                                        cr[k] = kr[offset + j]; ci[k] = ki[offset + j]
                                    }
                                }
                                if ks < fftH {
                                    for j in 0..<count {
                                        let base = j * fftH + ks
                                        let zeroBytes = (fftH - ks) * MemoryLayout<Double>.stride
                                        _ = memset(cr + base, 0, zeroBytes)
                                        _ = memset(ci + base, 0, zeroBytes)
                                    }
                                }
                                transformSpans(cr, ci, count: count, step: fftH, plan: forwardColumn, workers: fftWorkers)
                                for y in 0..<fftH {
                                    let offset = y * halfW + x
                                    for j in 0..<count {
                                        let k = j * fftH + y, idx = offset + j
                                        let real = a[idx] * cr[k] - b[idx] * ci[k]
                                        let imag = a[idx] * ci[k] + b[idx] * cr[k]
                                        cr[k] = real; ci[k] = imag
                                    }
                                }
                                // Fuse inverse column FFT directly on the already-gathered block!
                                transformSpans(cr, ci, count: count, step: fftH, plan: inverseColumn, workers: fftWorkers)
                                for y in 0..<height {
                                    let srcY = y + 2 * r
                                    let offset = srcY * halfW + x
                                    for j in 0..<count {
                                        let k = j * fftH + srcY
                                        a[offset + j] = cr[k]
                                        b[offset + j] = ci[k]
                                    }
                                }
                            }
                        }
                    }
                }
            }

            // 5. Real 1D inverse row FFT ONLY on the `height` output rows, blending directly into rgb.
            try rgb.withUnsafeMutableBufferPointer { dst in
                try ar.withUnsafeBufferPointer { ap in
                    try ai.withUnsafeBufferPointer { bp in
                        try workerRows.withUnsafeMutableBufferPointer { wrp in
                            try workerSR.withUnsafeMutableBufferPointer { srp in
                                try workerSI.withUnsafeMutableBufferPointer { sip in
                                    let outRGB = dst.baseAddress!
                                    let inR = ap.baseAddress!, inI = bp.baseAddress!
                                    let rowScratch = wrp.baseAddress!
                                    let srBase = srp.baseAddress!, siBase = sip.baseAddress!
                                    for yStart in stride(from: 0, to: height, by: 32) {
                                        try Task.checkCancellation()
                                        let batch = min(32, height - yStart)
                                        let activeWorkers = min(fftWorkers, batch)
                                        let runInverse: (Int) -> Void = { worker in
                                            let lo = yStart + batch * worker / activeWorkers
                                            let hi = yStart + batch * (worker + 1) / activeWorkers
                                            let rb = rowScratch + worker * fftW
                                            let sr = srBase + worker * halfLen
                                            let si = siBase + worker * halfLen
                                            for y in lo..<hi {
                                                let srcY = y + 2 * r
                                                inverseRow.inverseRow(inR + srcY * halfW, inI + srcY * halfW, rb, scratchReal: sr, scratchImag: si)
                                                let baseOut = y * width * 3 + c
                                                for x in 0..<width {
                                                    let idx = baseOut + x * 3
                                                    outRGB[idx] = (1.0 - fraction) * outRGB[idx] + fraction * rb[x + 2 * r]
                                                }
                                            }
                                        }
                                        if activeWorkers > 1 {
                                            DispatchQueue.concurrentPerform(iterations: activeWorkers, execute: runInverse)
                                        } else {
                                            runInverse(0)
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }

        guard rgb.allSatisfy({ $0.isFinite }) else {
            throw Failure.invalid("原版实数 FFT 输出包含 Inf/NaN")
        }
    }

    /// Host/device self-test verifying exact Float64 parity (< 1e-12) between
    /// real-to-complex 2D FFT and the existing complex reference across all 4 PSF families.
    static func verifyRealFFT2D() throws {
        let w = 64, h = 48, pixelUM = 250.0
        var input = [Double](repeating: 0.0, count: w * h * 3)
        for p in 0..<(w * h) {
            input[p * 3] = Double((p * 7) % 101) / 100.0
            input[p * 3 + 1] = Double((p * 13) % 97) / 96.0
            input[p * 3 + 2] = Double((p * 19) % 89) / 88.0
        }
        for family in Family.allCases {
            let cfg = Settings(active: true, family: family, strength: 0.35, spatialScale: 0.5)
            var ref = input
            try applyCompactInPlace(&ref, width: w, height: h, pixelUM: pixelUM, settings: cfg, usePreparedPSFCache: false)
            var got = input
            try applyCompactRealInPlace(&got, width: w, height: h, pixelUM: pixelUM, settings: cfg, usePreparedPSFCache: false, fftWorkers: 2, reuseIdenticalKernelRows: true)
            var maxErr = 0.0
            for i in ref.indices { maxErr = max(maxErr, abs(ref[i] - got[i])) }
            guard maxErr < 1e-12 else {
                throw Failure.invalid("Real FFT2D \(family.rawValue) parity mismatch: \(maxErr)")
            }
        }
    }

    static func apply(_ rgb:[Double],width:Int,height:Int,
                      pixelUM:Double,settings:Settings,
                      fftBackend:FFTBackend = .reference,
                      usePreparedPSFCache:Bool = true) throws -> [Double] {
        try settings.validate()
        guard width>0,height>0,width<=Int.max/height/3,
              rgb.count==width*height*3,
              rgb.allSatisfy({$0.isFinite}) else {
            throw Failure.invalid("原版扩散滤镜需要完整、有限的 Double RGB 光子帧")
        }
        if !settings.active || settings.strength<=0 || settings.spatialScale<=0 {
            return rgb
        }
        let fraction=scatterFraction(settings)
        if fraction<=0 { return rgb }
        // Preflight FFT workspace BEFORE allocating any large PSF.
        let r=try radius(width:width,height:height,
                         pixelUM:pixelUM,settings:settings)
        let ks=2*r+1
        let paddedW=width+2*r,paddedH=height+2*r
        let fftW=try pow2(paddedW+ks-1)
        let fftH=try pow2(paddedH+ks-1)
        let grid=fftW*fftH
        // Build136: the 512MB FFT limit was a local experimental cap,
        // not an original Python numerical boundary. Check the actual
        // yet-to-be-allocated 4× complex-plane storage, output and
        // row/column scratch against current OS headroom instead.
        // The full-sized frame is already allocated at this stage.
        let remainingScratch=UInt64(grid)*32 +
            UInt64(rgb.count)*8 + UInt64(fftW+fftH)*16 +
            UInt64(ks)*UInt64(ks)*3*8
        let available:UInt64
        #if os(iOS)
        available=UInt64(os_proc_available_memory())
        #else
        available=ProcessInfo.processInfo.physicalMemory/3
        #endif
        guard available>0,remainingScratch <= (available/10)*8 else {
            throw Failure.invalid(
                "原版 Float64 FFT 仍需约 \(remainingScratch/1_000_000) MB，" +
                "当前可分配约 \(available/1_000_000) MB；需要 20% 余量，" +
                "不缩短 PSF、不转 Float32、不自动缩图"
            )
        }
        // The candidate shares the identical PSF/reflect/grid/convolution
        // and blending code; it is never selected implicitly or on failure.
        #if canImport(Accelerate)
        let candidate = fftBackend == .accelerateCandidate
            ? try AccelerateFFT(width:fftW,height:fftH) : nil
        #else
        guard fftBackend == .reference else {
            throw Failure.invalid("Accelerate Double FFT unavailable")
        }
        #endif
        func transform(_ real:inout [Double],_ imag:inout [Double],inverse:Bool) throws {
            try Task.checkCancellation()
            #if canImport(Accelerate)
            if let candidate {
                try candidate.transform(&real,&imag,inverse:inverse)
                return
            }
            #endif
            fft2(&real,&imag,width:fftW,height:fftH,inverse:inverse)
        }
        let kernel=try (usePreparedPSFCache
            ? preparedPSF(width:width,height:height,pixelUM:pixelUM,settings:settings)
            : psf(width:width,height:height,pixelUM:pixelUM,settings:settings))
        var output=[Double](repeating:0,count:rgb.count)
        // Reuse the SAME four double-precision FFT planes for all three
        // channels. Every value is zeroed before refilling the next RGB
        // plane, so the old per-channel four-plane allocation / reduction
        // order are preserved without a large heap allocation per pass.
        var ar=[Double](repeating:0,count:grid)
        var ai=[Double](repeating:0,count:grid)
        var br=[Double](repeating:0,count:grid)
        var bi=[Double](repeating:0,count:grid)
        for c in 0..<3 {
            if c>0 {
                // Initialize existing Double elements to the exact
                // IEEE-754 +0.0 bit pattern. The old Swift per-element
                // loops incurred 4 × grid bounds/CoW checks per channel;
                // memset keeps the original zero-padded FFT grid and
                // prevents any allocation/Float32 approximation.
                let bytes=grid*MemoryLayout<Double>.stride
                ar.withUnsafeMutableBufferPointer {
                    if let ptr=$0.baseAddress { _=memset(ptr,0,bytes) }
                }
                ai.withUnsafeMutableBufferPointer {
                    if let ptr=$0.baseAddress { _=memset(ptr,0,bytes) }
                }
                br.withUnsafeMutableBufferPointer {
                    if let ptr=$0.baseAddress { _=memset(ptr,0,bytes) }
                }
                bi.withUnsafeMutableBufferPointer {
                    if let ptr=$0.baseAddress { _=memset(ptr,0,bytes) }
                }
            }
            for y in 0..<paddedH {
                let sy=reflect(y-r,dimension:height)
                for x in 0..<paddedW {
                    let sx=reflect(x-r,dimension:width)
                    ar[y*fftW+x]=rgb[(sy*width+sx)*3+c]
                }
            }
            for y in 0..<ks {
                for x in 0..<ks {
                    br[y*fftW+x]=kernel.data[(y*ks+x)*3+c]
                }
            }
            try transform(&ar,&ai,inverse:false)
            try transform(&br,&bi,inverse:false)
            for i in 0..<grid {
                let rr=ar[i]*br[i]-ai[i]*bi[i]
                let ii=ar[i]*bi[i]+ai[i]*br[i]
                ar[i]=rr; ai[i]=ii
            }
            try transform(&ar,&ai,inverse:true)
            for y in 0..<height {
                for x in 0..<width {
                    let k=(y*width+x)*3+c
                    let blurred=ar[(y+2*r)*fftW+(x+2*r)]
                    output[k]=(1-fraction)*rgb[k]+fraction*blurred
                }
            }
        }
        guard output.allSatisfy({$0.isFinite}) else {
            throw Failure.invalid("原版扩散滤镜 FFT 输出包含 Inf/NaN")
        }
        return output
    }
}
