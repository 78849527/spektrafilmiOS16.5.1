import Foundation

/// Build136: user-selected output-only Float64 downsampling AFTER the
/// original RAW demosaic + full-resolution film/paper/scanner pipeline.
/// Does not modify the original RAW, optical settings, RNG or source dimensions.
/// Area-overlap averaging preserves signed and >1.0 values without Float32/CI.
enum Build136RAWOutputResize {
    enum Failure: LocalizedError {
        case invalid(String)
        var errorDescription: String? {
            if case .invalid(let message) = self { return message }
            return nil
        }
    }
    struct Result {
        let width:Int
        let height:Int
        let rgb:[Double]
    }
    private struct Tap {
        let index:Int
        let weight:Double
    }

    private static func taps(source:Int,target:Int) -> [[Tap]] {
        let scale=Double(source)/Double(target)
        return (0..<target).map { pixel in
            let start=Double(pixel)*scale
            let end=Double(pixel+1)*scale
            let first=Int(start.rounded(.down))
            let last=Int(end.rounded(.up))
            return (first..<last).compactMap { sample -> Tap? in
                guard sample>=0,sample<source else {return nil}
                let overlap=min(end,Double(sample+1)) -
                    max(start,Double(sample))
                return overlap>0 ?
                    Tap(index:sample,weight:overlap/scale) : nil
            }
        }
    }

    /// Explicit pre-optical experiment: same area taps and accumulation order.
    /// Scale-widened Lanczos3, normalized truncated edge; bounded row cache.
    private static func lanczosTaps(source:Int,target:Int) -> [[Tap]] {
        if source==target { return (0..<target).map { [Tap(index:$0,weight:1)] } }
        let scale=Double(source)/Double(target)
        func sinc(_ x:Double)->Double {
            if abs(x)<1e-12 {return 1}
            let a=Double.pi*x
            return sin(a)/a
        }
        return (0..<target).map { pixel in
            let center=(Double(pixel)+0.5)*scale-0.5
            let lo=max(0,Int(ceil(center-3*scale)))
            let hi=min(source-1,Int(floor(center+3*scale)))
            let raw=(lo...hi).compactMap { sample -> Tap? in
                let x=(Double(sample)-center)/scale
                guard abs(x)<3 else{return nil}
                return Tap(index:sample,weight:sinc(x)*sinc(x/3))
            }
            let sum=raw.reduce(0.0){$0+$1.weight}
            return raw.map{Tap(index:$0.index,weight:$0.weight/sum)}
        }
    }

    static func preOpticalPackedACES16(
        width:Int,height:Int,packedRGB16:Data,
        targetWidth:Int,targetHeight:Int,lanczos3:Bool
    ) throws -> Result {
        guard width>0,height>0,width<=10_000,height<=10_000,
              width<=45_000_000/height,
              targetWidth>0,targetHeight>0,targetWidth<=width,targetHeight<=height,
              targetWidth<=8192,targetHeight<=8192,targetWidth<=8_000_000/targetHeight,
              packedRGB16.count==width*height*6,
              abs(Double(targetWidth)/Double(width)-Double(targetHeight)/Double(height))
                <= max(1.0/Double(width),1.0/Double(height)) else {
            throw Failure.invalid("RAW 先缩后冲尺寸或线性 ACES16 缓冲非法")
        }
        var output=[Double](repeating:0,count:targetWidth*targetHeight*3)
        let identity=width==targetWidth && height==targetHeight
        let xt=lanczos3 ? lanczosTaps(source:width,target:targetWidth) : taps(source:width,target:targetWidth)
        let yt=lanczos3 ? lanczosTaps(source:height,target:targetHeight) : taps(source:height,target:targetHeight)
        try packedRGB16.withUnsafeBytes { raw in
            let bytes=raw.bindMemory(to:UInt8.self)
            // Same normalization as existing makeSourceFrame. All filtering
            // is Double; no gamma, quantization, clipping or preview.
            func sample(_ i:Int)->Double {
                let v=UInt16(bytes[i*2]) | (UInt16(bytes[i*2+1]) << 8)
                return Double(Float(v)/Float(65535.0))
            }
            if identity {
                for i in output.indices {
                    if i & 4095 == 0 {try Task.checkCancellation()}
                    output[i]=sample(i)
                }
            } else if !lanczos3 {
                // Bit-exact with the original 2D area accumulation order, parallelized across
                // disjoint output row waves with direct unsafe pointer access.
                let workers = (targetWidth * targetHeight >= 65_536)
                    ? max(1, min(4, ProcessInfo.processInfo.activeProcessorCount)) : 1
                try output.withUnsafeMutableBufferPointer { outBuf in
                    let outPtr = outBuf.baseAddress!
                    let inPtr = bytes.baseAddress!
                    for yStart in stride(from: 0, to: targetHeight, by: 32) {
                        try Task.checkCancellation()
                        let batch = min(32, targetHeight - yStart)
                        let active = min(workers, batch)
                        let work: (Int) -> Void = { worker in
                            let lo = yStart + batch * worker / active
                            let hi = yStart + batch * (worker + 1) / active
                            for y in lo..<hi {
                                let yList = yt[y]
                                for x in 0..<targetWidth {
                                    let dst = (y * targetWidth + x) * 3
                                    var s0 = 0.0, s1 = 0.0, s2 = 0.0
                                    let xList = xt[x]
                                    for row in yList {
                                        let rowBase = row.index * width
                                        let rw = row.weight
                                        for col in xList {
                                            let off = (rowBase + col.index) * 6
                                            let w = rw * col.weight
                                            let v0 = UInt16(inPtr[off]) | (UInt16(inPtr[off + 1]) << 8)
                                            let v1 = UInt16(inPtr[off + 2]) | (UInt16(inPtr[off + 3]) << 8)
                                            let v2 = UInt16(inPtr[off + 4]) | (UInt16(inPtr[off + 5]) << 8)
                                            s0 += Double(Float(v0) / Float(65535.0)) * w
                                            s1 += Double(Float(v1) / Float(65535.0)) * w
                                            s2 += Double(Float(v2) / Float(65535.0)) * w
                                        }
                                    }
                                    outPtr[dst] = s0
                                    outPtr[dst + 1] = s1
                                    outPtr[dst + 2] = s2
                                }
                            }
                        }
                        if active > 1 {
                            DispatchQueue.concurrentPerform(iterations: active, execute: work)
                        } else {
                            work(0)
                        }
                    }
                }
            } else {
                var rows=[Int:[Double]]()
                for y in 0..<targetHeight {
                    try Task.checkCancellation()
                    let needed=Set(yt[y].map{$0.index})
                    rows=rows.filter{needed.contains($0.key)}
                    for tap in yt[y] {
                        if rows[tap.index]==nil {
                            var row=[Double](repeating:0,count:targetWidth*3)
                            for x in 0..<targetWidth {
                                for col in xt[x] {
                                    let src=(tap.index*width+col.index)*3
                                    for ch in 0..<3 {row[x*3+ch] += sample(src+ch)*col.weight}
                                }
                            }
                            rows[tap.index]=row
                        }
                        let row=rows[tap.index]!
                        let offset=y*targetWidth*3
                        for i in row.indices {output[offset+i] += row[i]*tap.weight}
                    }
                }
            }
        }
        return Result(width:targetWidth,height:targetHeight,rgb:output)
    }

    static func resample(
        width:Int,height:Int,rgb:[Double],
        targetWidth:Int,targetHeight:Int
    ) throws -> Result {
        guard width>0,height>0,width<=8192,height<=8192,
              width<=13_000_000/height,
              targetWidth>0,targetHeight>0,
              targetWidth<=width,targetHeight<=height,
              targetWidth<=8192,targetHeight<=8192,
              targetWidth<=13_000_000/targetHeight,
              rgb.count==width*height*3 else {
            throw Failure.invalid(
                "Build136 RAW 缩图尺寸或 Float64 缓冲非法，不裁切不放大"
            )
        }
        if targetWidth==width && targetHeight==height {
            return Result(width:width,height:height,rgb:rgb)
        }
        let ratioX=Double(targetWidth)/Double(width)
        let ratioY=Double(targetHeight)/Double(height)
        guard abs(ratioX-ratioY) <=
                max(1.0/Double(width),1.0/Double(height)) else {
            throw Failure.invalid("RAW 成品缩图必须保持原长宽比")
        }
        let xTaps=taps(source:width,target:targetWidth)
        let yTaps=taps(source:height,target:targetHeight)
        var output=[Double](repeating:0,count:targetWidth*targetHeight*3)
        // Preserve the original per-channel, yt/xt accumulation order.
        let workers = (targetWidth * targetHeight >= 65_536)
            ? max(1, min(4, ProcessInfo.processInfo.activeProcessorCount)) : 1
        rgb.withUnsafeBufferPointer { srcBuf in
            output.withUnsafeMutableBufferPointer { dstBuf in
                let srcPtr = srcBuf.baseAddress!
                let dstPtr = dstBuf.baseAddress!
                let work: (Int) -> Void = { worker in
                    let lo = targetHeight * worker / workers
                    let hi = targetHeight * (worker + 1) / workers
                    for y in lo..<hi {
                        let yList = yTaps[y]
                        for x in 0..<targetWidth {
                            let dst = (y * targetWidth + x) * 3
                            var s0 = 0.0, s1 = 0.0, s2 = 0.0
                            let xList = xTaps[x]
                            for yt in yList {
                                let srcRow = yt.index * width * 3
                                let yw = yt.weight
                                for xt in xList {
                                    let src = srcRow + xt.index * 3
                                    let w = yw * xt.weight
                                    s0 += srcPtr[src] * w
                                    s1 += srcPtr[src + 1] * w
                                    s2 += srcPtr[src + 2] * w
                                }
                            }
                            dstPtr[dst] = s0
                            dstPtr[dst + 1] = s1
                            dstPtr[dst + 2] = s2
                        }
                    }
                }
                if workers > 1 && targetHeight > 1 {
                    DispatchQueue.concurrentPerform(iterations: workers, execute: work)
                } else {
                    work(0)
                }
            }
        }
        return Result(width:targetWidth,height:targetHeight,rgb:output)
    }
}
