import Foundation

/// Build116: source-exact full-frame ONE-channel Gaussian for dye clouds.
/// No crop, tiling, Float32 path or changed reflect boundary conditions.
/// Same original FIR (vertical then horizontal) and Young-van Vliet IIR
/// (horizontal then vertical) as SourceSpatialDIRConvolution.
enum SourceGrainScalarGaussian {
    enum Failure:LocalizedError {
        case invalid(String)
        var errorDescription:String? {
            if case .invalid(let reason)=self {return reason}
            return nil
        }
    }

    private static func reflect(_ index:Int,_ length:Int)->Int {
        if index >= 0 && index < length {return index}
        let period=2*length
        let i=(index % period + period) % period
        return i >= length ? period - 1 - i : i
    }

    private static func weights(_ sigma:Double)->[Double] {
        let radius=Int(3.0*sigma+0.5)
        let count=2*radius+1
        var kernel=[Double](repeating:0,count:count)
        var total=0.0
        for i in 0..<count {
            let x=Double(i-radius)/sigma
            let value=exp(-0.5*x*x)
            kernel[i]=value
            total+=value
        }
        for i in 0..<count {kernel[i]/=total}
        return kernel
    }

    private static func yvvCoefficients(
        sigma:Double
    )->(Double,Double,Double,Double) {
        let q:Double
        if sigma>=2.5 {
            q=0.98711*sigma-0.96330
        } else {
            q=3.97156-4.14554*sqrt(1.0-0.26891*sigma)
        }
        let q2=q*q,q3=q2*q
        let b0=1.57825+2.44413*q+1.4281*q2+0.422205*q3
        let b1=2.44413*q+2.85619*q2+1.26661*q3
        let b2 = -(1.4281*q2+1.26661*q3)
        let b3=0.422205*q3
        let B=1.0-(b1+b2+b3)/b0
        return (B,b1/b0,b2/b0,b3/b0)
    }

    /// Replace one scalar image in place. Peak scratch is ONE Double/px,
    /// rather than a 3-channel input, 3-channel result and two other planes.
    /// Never quantize or change source full-frame boundary conditions.
    static func blurInPlace(
        _ input:inout [Double],width:Int,height:Int,sigma:Double
    ) throws {
        var intermediate=[Double]()
        try blurInPlace(&input,width:width,height:height,sigma:sigma,
                        intermediate:&intermediate)
    }

    /// One render may reuse this private scratch plane for all nine layers.
    /// Each FIR/YVV first pass overwrites every element before any read.
    /// No cached kernel output, cross-render state or spatial approximation.
    static func blurInPlace(
        _ input:inout [Double],width:Int,height:Int,sigma:Double,
        intermediate:inout [Double]
    ) throws {
        guard width>0,height>0,width<=8192,height<=8192,
              width<=32_000_000/height,
              input.count==width*height,
              sigma.isFinite,sigma>=0,
              input.allSatisfy({$0.isFinite}) else {
            throw Failure.invalid("原版单通道染料云 FIR/YVV 尺寸、sigma 或 Float64 数据无效")
        }
        if sigma<=0 {return}
        let pixels=width*height
        if intermediate.count != pixels {
            intermediate=[Double](repeating:0,count:pixels)
        }
        let workers=(width>=64 && height>=64)
            ? min(4,max(1,ProcessInfo.processInfo.activeProcessorCount)) : 1
        if sigma<3.0 {
            // Exact Python source order: reflect FIR vertical, horizontal.
            let kernel=weights(sigma)
            let radius=(kernel.count-1)/2
            // Same per-pixel accumulation order. Hoist vertical row
            // reflection outside the x loop; contiguous row spans allow
            // the compiler to eliminate repeated array bounds checks.
            try Task.checkCancellation()
            input.withUnsafeBufferPointer { source in
                intermediate.withUnsafeMutableBufferPointer { target in
                    let src=source.baseAddress!,dst=target.baseAddress!
                    func runVertical(_ yStart:Int,_ yEnd:Int) {
                        for y in yStart..<yEnd {
                            if y & 31 == 0 && Task.isCancelled {return}
                            let row=dst+y*width
                            for x in 0..<width {row[x]=0.0}
                            for k in -radius...radius {
                                let sample=src+reflect(y+k,height)*width
                                let weight=kernel[k+radius]
                                for x in 0..<width {row[x]+=sample[x]*weight}
                            }
                        }
                    }
                    if workers>1 {
                        DispatchQueue.concurrentPerform(iterations:workers) { wIdx in
                            let y0=(height*wIdx)/workers
                            let y1=(height*(wIdx+1))/workers
                            runVertical(y0,y1)
                        }
                    } else {
                        runVertical(0,height)
                    }
                }
            }
            try Task.checkCancellation()
            // All original input samples are now consumed. Interior
            // samples require no reflection; small images use edge path.
            intermediate.withUnsafeBufferPointer { source in
                input.withUnsafeMutableBufferPointer { target in
                    let src=source.baseAddress!,dst=target.baseAddress!
                    let start=min(radius,width),end=max(start,width-radius)
                    func runHorizontal(_ yStart:Int,_ yEnd:Int) {
                        for y in yStart..<yEnd {
                            if y & 31 == 0 && Task.isCancelled {return}
                            let row=src+y*width,out=dst+y*width
                            for x in 0..<width {
                                var sum=0.0
                                if x>=start && x<end {
                                    for k in -radius...radius {sum+=row[x+k]*kernel[k+radius]}
                                } else {
                                    for k in -radius...radius {sum+=row[reflect(x+k,width)]*kernel[k+radius]}
                                }
                                out[x]=sum
                            }
                        }
                    }
                    if workers>1 {
                        DispatchQueue.concurrentPerform(iterations:workers) { wIdx in
                            let y0=(height*wIdx)/workers
                            let y1=(height*(wIdx+1))/workers
                            runHorizontal(y0,y1)
                        }
                    } else {
                        runHorizontal(0,height)
                    }
                }
            }
            try Task.checkCancellation()
        } else {
            // Exact original YVV recurrence, full-frame edge initial state.
            let (B,B1,B2,B3)=yvvCoefficients(sigma:sigma)
            try Task.checkCancellation()
            try input.withUnsafeMutableBufferPointer { source in
                try intermediate.withUnsafeMutableBufferPointer { target in
                    let src=source.baseAddress!,tmp=target.baseAddress!
                    func runYVVHorizontal(_ yStart:Int,_ yEnd:Int) {
                        for y in yStart..<yEnd {
                            if y & 31 == 0 && Task.isCancelled {return}
                            var s1=src[y*width]
                            var s2=s1,s3=s1
                            for x in 0..<width {
                                let p=y*width+x
                                let v=B*src[p]+B1*s1+B2*s2+B3*s3
                                tmp[p]=v
                                s3=s2;s2=s1;s1=v
                            }
                            let last=y*width+width-1
                            s1=tmp[last];s2=s1;s3=s1
                            for x in stride(from:width-1,through:0,by:-1) {
                                let p=y*width+x
                                let v=B*tmp[p]+B1*s1+B2*s2+B3*s3
                                tmp[p]=v
                                s3=s2;s2=s1;s1=v
                            }
                        }
                    }
                    if workers>1 {
                        DispatchQueue.concurrentPerform(iterations:workers) { wIdx in
                            let y0=(height*wIdx)/workers
                            let y1=(height*(wIdx+1))/workers
                            runYVVHorizontal(y0,y1)
                        }
                    } else {
                        runYVVHorizontal(0,height)
                    }
                    try Task.checkCancellation()
                    func runYVVVertical(_ xStart:Int,_ xEnd:Int) {
                        for x in xStart..<xEnd {
                            if x & 31 == 0 && Task.isCancelled {return}
                            var s1=tmp[x]
                            var s2=s1,s3=s1
                            for y in 0..<height {
                                let p=y*width+x
                                let v=B*tmp[p]+B1*s1+B2*s2+B3*s3
                                src[p]=v
                                s3=s2;s2=s1;s1=v
                            }
                            let last=(height-1)*width+x
                            s1=src[last];s2=s1;s3=s1
                            for y in stride(from:height-1,through:0,by:-1) {
                                let p=y*width+x
                                let v=B*src[p]+B1*s1+B2*s2+B3*s3
                                src[p]=v
                                s3=s2;s2=s1;s1=v
                            }
                        }
                    }
                    if workers>1 {
                        DispatchQueue.concurrentPerform(iterations:workers) { wIdx in
                            let x0=(width*wIdx)/workers
                            let x1=(width*(wIdx+1))/workers
                            runYVVVertical(x0,x1)
                        }
                    } else {
                        runYVVVertical(0,width)
                    }
                }
            }
            try Task.checkCancellation()
        }
        guard input.allSatisfy({$0.isFinite}) else {
            throw Failure.invalid("原版单通道染料云 FIR/YVV 输出出现 NaN/Inf")
        }
    }
}
