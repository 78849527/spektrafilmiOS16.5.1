import Foundation

/// Isolated immutable darkroom preset. No editor UserDefaults are changed.
enum FilmDarkroomEngine {
    static let previewLongEdge=960

    static func develop(_ url:URL,filmID:String,targetPaper:String?,quick:Bool=false, adjusted:OriginalSourcePhysicalImage.Parameters?=nil, crop:Build141RAWPreCrop.Selection?=nil) throws -> URL {
        guard Build134LocalRAWStorage.isManaged(url),
              let kind=try Build79RAWSignature.probeFile(url),
              kind == .dng || kind == .raf else {
            throw Build134LocalRAWStorage.Failure.invalid("底片无效；原片不变，禁止 JPEG 回退")
        }
        let paperID=targetPaper.flatMap {
            SpectralPhysics.supportedPaperIDs.contains($0) ? $0 : nil
        } ?? "kodak_portra_endura"
        var settings=OriginalSourcePhysicalImage.Parameters(
            filmID:filmID,paperID:paperID,cameraEV:0,paperEV:0,
            dir:.init(enabled:true,sourceConvolutionEnabled:true),
            print:.init(enabled:!SpectralPhysics.isPositiveFilm(filmID)),
            morph:.init()
        )
        settings.sourceGrain.active=true
        settings.sourceGrain.numbaSeed=8888
        settings.filmHalation.active=true
        if let adjusted {
            guard adjusted.filmID==filmID,adjusted.paperID==paperID else {
                throw Build134LocalRAWStorage.Failure.invalid("成片配方与胶卷相纸不一致")
            }
            settings=adjusted
        }
        try settings.validate()
        try crop?.validate()
        return try P1OriginalRawACESIngress.withExclusiveRAWWork(operation:quick ? "film_darkroom_preview" : "film_darkroom_export") {
            try autoreleasepool {
                P1OriginalRawACESIngress.clearAllInputCaches(reason:"film_darkroom")
                PhotoProcessor.clearTransientCaches()
                defer {P1OriginalRawACESIngress.clearAllInputCaches(reason:"film_darkroom_finished")}
                // The existing RAW candidate enforces full native geometry
                // and dynamic physical memory admission before optical work.
                let frame:OriginalSourcePixelIO.Frame
                if quick {
                    // Linear ACES16 reduction BEFORE original Float64 optical work.
                    frame=try P1OriginalRawACESIngress.developPreviewWithGeometry(
                        url,opticalSettings:settings,maxLongEdge:previewLongEdge,crop:crop
                    ).frame
                } else {
                    frame=try P1OriginalRawACESIngress.developSourceCandidate(
                        url,opticalSettings:settings,crop:crop
                    )
                }
                // The existing Float64 frame is already resident. Admit
                // the additional native JPEG packing/encoding allocation.
                let plan=try SafeExportResolution.plan(
                    width:frame.width,height:frame.height,
                    physicalMemory:ProcessInfo.processInfo.physicalMemory,
                    processAvailableMemory:SafeExportResolution.currentProcessHeadroom(),
                    mode:.original,estimatedBytesPerPixel:16
                )
                try SafeExportResolution.validateBeforeRender(plan)
                return try Build90NativeOutputWriter.write(
                    width:frame.width,height:frame.height,rgb:frame.rgb,
                    options:.init(format:.jpeg,bitDepth:8,outputSpace:"sRGB",
                                  cctfEncoded:settings.sourceOutputCCTFEncoding)
                )
            }
        }
    }
}
