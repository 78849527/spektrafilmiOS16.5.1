import AVFoundation
import CoreImage
import CoreMotion
import CoreVideo
import ImageIO
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Build122 uses AVFoundation directly. Kept the existing photo contract
/// name to avoid touching the proven optical importer / RAW byte archiver.
struct NextLevelCapturedPhoto {
    let processed:Data
    let rawDNG:Data?
    let format:String
}

private enum NativePhotoFormat:String,CaseIterable,Identifiable {
    case jpeg="JPEG"
    case heic="HEIC"
    case raw="RAW DNG＋JPEG"
    var id:String {rawValue}
}
private enum NativeCameraLens:String,CaseIterable,Identifiable {
    case ultra="0.5×"
    case wide="1×"
    case tele="长焦"
    case front="前置"
    var id:String {rawValue}
    var position:AVCaptureDevice.Position { self == .front ? .front : .back }
    var deviceType:AVCaptureDevice.DeviceType {
        switch self {
        case .ultra:return .builtInUltraWideCamera
        case .wide,.front:return .builtInWideAngleCamera
        case .tele:return .builtInTelephotoCamera
        }
    }
}
private enum NativeCameraRatio:String,CaseIterable,Identifiable {
    case fourThree="4:3"
    case threeTwo="3:2"
    case sixteenNine="16:9"
    case square="1:1"
    var id:String {rawValue}
    var landscapeRatio:CGFloat {
        switch self {
        case .fourThree:return 4.0/3
        case .threeTwo:return 3.0/2
        case .sixteenNine:return 16.0/9
        case .square:return 1
        }
    }
    var portraitAspect:CGFloat {1/landscapeRatio}
}

/// One capture produces an unmodified Bayer DNG and a separately processed
/// companion photo; only the JPEG/HEIC companion receives framing crop.
/// A failure anywhere is reported, NOT replaced by a fake JPEG RAW.
private enum NativeCameraAspectCrop {
    enum Failure:LocalizedError {
        case invalid(String)
        var errorDescription:String? {if case .invalid(let x)=self{return x};return nil}
    }
    static func processed(_ data:Data,format:NativePhotoFormat,
                          ratio:NativeCameraRatio)throws->Data {
        if ratio == .fourThree {return data}
        guard let input=CIImage(data:data,options:[.applyOrientationProperty:true]) else {
            throw Failure.invalid("无法读取伴随照片；已保留 RAW 拍摄错误，不回退预览快照")
        }
        let bounds=input.extent
        guard bounds.width>0,bounds.height>0 else {
            throw Failure.invalid("相机照片无有效像素尺寸")
        }
        let required=bounds.height>bounds.width
            ? ratio.portraitAspect : ratio.landscapeRatio
        var crop=bounds
        if bounds.width/bounds.height>required {
            crop.size.width=floor(bounds.height*required)
            crop.origin.x=floor(bounds.midX-crop.width/2)
        } else {
            crop.size.height=floor(bounds.width/required)
            crop.origin.y=floor(bounds.midY-crop.height/2)
        }
        guard crop.width>0,crop.height>0 else {
            throw Failure.invalid("当前画幅裁切尺寸不合法")
        }
        let context=CIContext(options:[.cacheIntermediates:false])
        guard let srgb=CGColorSpace(name:CGColorSpace.sRGB),
              let cg=context.createCGImage(input.cropped(to:crop),
                                           from:crop,format:.RGBA8,
                                           colorSpace:srgb) else {
            throw Failure.invalid("无法生成实际画幅的完整像素照片")
        }
        let output=NSMutableData()
        let uti=(format == .heic ? UTType.heic : UTType.jpeg).identifier
        guard let destination=CGImageDestinationCreateWithData(
            output,uti as CFString,1,nil
        ) else {
            throw Failure.invalid("无法创建画幅照片编码器")
        }
        CGImageDestinationAddImage(
            destination,cg,
            [kCGImageDestinationLossyCompressionQuality:0.96] as CFDictionary
        )
        guard CGImageDestinationFinalize(destination) else {
            throw Failure.invalid("画幅照片编码失败")
        }
        return output as Data
    }
}

private final class NativePreviewSurface:UIView {
    override class var layerClass:AnyClass {AVCaptureVideoPreviewLayer.self}
    var previewLayer:AVCaptureVideoPreviewLayer {
        layer as! AVCaptureVideoPreviewLayer
    }
    var onFocus:((CGPoint)->Void)?
    private var marker:UIView?
    @objc func tapped(_ recognizer:UITapGestureRecognizer) {
        guard recognizer.state == .ended,let onFocus else{return}
        let point=recognizer.location(in:self)
        let devicePoint=previewLayer.captureDevicePointConverted(fromLayerPoint:point)
        guard devicePoint.x.isFinite,devicePoint.y.isFinite,
              (0...1).contains(devicePoint.x),(0...1).contains(devicePoint.y) else{return}
        onFocus(devicePoint)
        marker?.removeFromSuperview()
        let box=UIView(frame:CGRect(x:point.x-23,y:point.y-23,width:46,height:46))
        box.layer.borderWidth=1.5
        box.layer.borderColor=UIColor.systemYellow.cgColor
        box.layer.cornerRadius=4
        box.isUserInteractionEnabled=false
        addSubview(box)
        marker=box
        DispatchQueue.main.asyncAfter(deadline:.now()+0.8) { [weak box] in
            box?.removeFromSuperview()
        }
    }
}
private struct NativeCameraPreview:UIViewRepresentable {
    let session:AVCaptureSession
    let mirror:Bool
    let onFocus:((CGPoint)->Void)?
    private func orient(_ view:NativePreviewSurface) {
        if let connection=view.previewLayer.connection {
            if connection.isVideoOrientationSupported && connection.videoOrientation != .portrait {
                connection.videoOrientation = .portrait
            }
            if connection.isVideoMirroringSupported {
                if connection.automaticallyAdjustsVideoMirroring {connection.automaticallyAdjustsVideoMirroring=false}
                if connection.isVideoMirrored != mirror {connection.isVideoMirrored=mirror}
            }
        }
        view.onFocus=onFocus
    }
    func makeUIView(context:Context)->NativePreviewSurface {
        let view=NativePreviewSurface()
        view.backgroundColor = .black
        view.previewLayer.session=session
        view.previewLayer.videoGravity = .resizeAspectFill
        let tap=UITapGestureRecognizer(target:view,action:#selector(NativePreviewSurface.tapped(_:)))
        view.addGestureRecognizer(tap)
        orient(view)
        return view
    }
    func updateUIView(_ view:NativePreviewSurface,context:Context) {
        if view.previewLayer.session !== session {view.previewLayer.session=session}
        orient(view)
    }
}

/// The capture delegate lives until didFinishCaptureFor, not until the
/// first RAW/JPEG didFinishProcessing callback. No NextLevel singleton.

/// Build123: last completed RAW capture phase is persisted before calling
/// AVFoundation; if the process dies without a delegate error, the next
/// camera opening reports the last observed phase. The stage alone does
/// not prove a crash, and no DNG/private image bytes are logged.
private enum NativeRAWCaptureTrace {
    static let key="SF.Build123.NativeRAW.LastStage"
    static func mark(_ stage:String) {
        UserDefaults.standard.set(stage,forKey:key)
    }
    static func clear() {
        UserDefaults.standard.removeObject(forKey:key)
    }
    static func unresolved()->String? {
        UserDefaults.standard.string(forKey:key)
    }
}

private final class NativePhotoCaptureDelegate:NSObject,AVCapturePhotoCaptureDelegate {
    private let format:NativePhotoFormat
    private let ratio:NativeCameraRatio
    private let done:(Result<NextLevelCapturedPhoto,Error>)->Void
    private var companion:Data?
    private var dng:Data?
    private var firstError:Error?
    init(format:NativePhotoFormat,ratio:NativeCameraRatio,
         done:@escaping(Result<NextLevelCapturedPhoto,Error>)->Void) {
        self.format=format;self.ratio=ratio;self.done=done
    }
    private func fail(_ message:String)->Error {
        NativeCameraAspectCrop.Failure.invalid(message)
    }
    func photoOutput(_ output:AVCapturePhotoOutput,
                     didFinishProcessingPhoto photo:AVCapturePhoto,
                     error:Error?) {
        if let error {firstError=error;return}
        guard let bytes=photo.fileDataRepresentation(),!bytes.isEmpty else {
            firstError=fail("相机照片回调没有返回完整文件数据")
            return
        }
        if photo.isRawPhoto {
            dng=bytes
            NativeRAWCaptureTrace.mark("DNG 数据回调完成")
        } else {
            companion=bytes
            if format == .raw {
                NativeRAWCaptureTrace.mark("JPEG 伴随片回调完成")
            }
        }
    }
    func photoOutput(_ output:AVCapturePhotoOutput,
                     didFinishCaptureFor resolvedSettings:AVCaptureResolvedPhotoSettings,
                     error:Error?) {
        if let error {firstError=error}
        if format == .raw {
            NativeRAWCaptureTrace.mark("拍摄完成回调已进入")
        }
        if let firstError {
            NativeRAWCaptureTrace.clear()
            DispatchQueue.main.async {self.done(.failure(firstError))}
            return
        }
        guard let companion else {
            NativeRAWCaptureTrace.clear()
            DispatchQueue.main.async {
                self.done(.failure(self.fail("相机未返回 JPEG/HEIC 主照片")))
            }
            return
        }
        if format == .raw && dng == nil {
            NativeRAWCaptureTrace.clear()
            DispatchQueue.main.async {
                self.done(.failure(self.fail("RAW 拍摄未返回 DNG；未静默回退 JPEG")))
            }
            return
        }
        let raw=dng
        let format=selectorName
        DispatchQueue.global(qos:.userInitiated).async {
            do {
                let processed=try NativeCameraAspectCrop.processed(
                    companion,format:self.format,ratio:self.ratio
                )
                let photo=NextLevelCapturedPhoto(
                    processed:processed,rawDNG:raw,format:format
                )
                if self.format == .raw {NativeRAWCaptureTrace.clear()}
                DispatchQueue.main.async {self.done(.success(photo))}
            } catch {
                NativeRAWCaptureTrace.clear()
                DispatchQueue.main.async {self.done(.failure(error))}
            }
        }
    }
    private var selectorName:String {
        format.rawValue+" · "+ratio.rawValue
    }
}

/// Capture-device readings are separate from the optical editor's EV/WB.
/// Values and supported ranges are sampled from the selected physical lens.
private struct NativeCameraReadings {
    var iso:Float = 100
    var seconds:Double = 1.0/125
    var minISO:Float = 100
    var maxISO:Float = 100
    var minSeconds:Double = 1.0/125
    var maxSeconds:Double = 1.0/125
    var ev:Float = 0
    var meter:Float = 0
    var minEV:Float = 0
    var maxEV:Float = 0
    var focus:Float = 0
    var temperature:Float = 5500
    var tint:Float = 0
    var exposureMode:AVCaptureDevice.ExposureMode = .continuousAutoExposure
    var focusMode:AVCaptureDevice.FocusMode = .continuousAutoFocus
    var wbMode:AVCaptureDevice.WhiteBalanceMode = .continuousAutoWhiteBalance
    var manualExposure=false
    var autoExposure=false
    var exposureLock=false
    var tapExposure=false
    var autoFocus=false
    var tapFocus=false
    var manualFocus=false
    var focusLock=false
    var manualWB=false
    var autoWB=false
    var wbLock=false

    init() {}
    init(device d:AVCaptureDevice) {
        iso=d.iso; seconds=CMTimeGetSeconds(d.exposureDuration)
        minISO=d.activeFormat.minISO; maxISO=d.activeFormat.maxISO
        minSeconds=CMTimeGetSeconds(d.activeFormat.minExposureDuration)
        maxSeconds=CMTimeGetSeconds(d.activeFormat.maxExposureDuration)
        ev=d.exposureTargetBias; meter=d.exposureTargetOffset
        minEV=d.minExposureTargetBias; maxEV=d.maxExposureTargetBias
        focus=d.lensPosition
        let wb=d.temperatureAndTintValues(for:d.deviceWhiteBalanceGains)
        temperature=wb.temperature; tint=wb.tint
        exposureMode=d.exposureMode; focusMode=d.focusMode; wbMode=d.whiteBalanceMode
        manualExposure=d.isExposureModeSupported(.custom)
        autoExposure=d.isExposureModeSupported(.continuousAutoExposure)
        exposureLock=d.isExposureModeSupported(.locked)
        tapExposure=d.isExposurePointOfInterestSupported && d.isExposureModeSupported(.autoExpose)
        autoFocus=d.isFocusModeSupported(.continuousAutoFocus)
        tapFocus=d.isFocusPointOfInterestSupported && d.isFocusModeSupported(.autoFocus)
        manualFocus=d.isFocusModeSupported(.locked) && d.isLockingFocusWithCustomLensPositionSupported
        focusLock=d.isFocusModeSupported(.locked)
        manualWB=d.isWhiteBalanceModeSupported(.locked) && d.isLockingWhiteBalanceWithCustomDeviceGainsSupported
        autoWB=d.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance)
        wbLock=d.isWhiteBalanceModeSupported(.locked)
    }
    var shutterText:String {
        guard seconds.isFinite,seconds>0 else{return "—"}
        return seconds>=0.5 ? String(format:"%.2fs",seconds) :
            String(format:"1/%.0f",1/seconds)
    }
    var exposureText:String {
        switch exposureMode {
        case .custom:return "M"
        case .locked:return "AE-L"
        default:return "A"
        }
    }
    var focusText:String { focusMode == .locked ? "MF/L" : "AF" }
    var wbText:String { wbMode == .locked ? "WB-L" : "AWB" }
}

/// Saved camera preferences are explicitly recalled per physical device.
/// No editor recipe, DNG bytes or optical pipeline is changed.
private struct NativeCameraMemory:Codable {
    var iso:Float
    var seconds:Double
    var ev:Float
    var focus:Float
    var temperature:Float
    var tint:Float
    var exposureMode:Int
    var focusMode:Int
    var wbMode:Int
    init(_ r:NativeCameraReadings) {
        iso=r.iso; seconds=r.seconds; ev=r.ev; focus=r.focus
        temperature=r.temperature; tint=r.tint
        exposureMode=r.exposureMode.rawValue
        focusMode=r.focusMode.rawValue; wbMode=r.wbMode.rawValue
    }
}

private enum NativeCameraControlError:LocalizedError {
    case unavailable(String)
    var errorDescription:String? {
        if case .unavailable(let reason)=self {return reason}
        return nil
    }
}

/// Independent preview-only aids. The small luma grid is sampled from the
/// live video buffer, NEVER a RAW source / render input or saved image.
private struct NativePreviewMetrics {
    var bins=[Int](repeating:0,count:32)
    var zebra:CGImage?
    var peaking:CGImage?
}
private final class NativePreviewAnalyzer:NSObject,AVCaptureVideoDataOutputSampleBufferDelegate {
    var deliver:((NativePreviewMetrics)->Void)?
    private var last=0.0
    func captureOutput(_ output:AVCaptureOutput,didOutput sampleBuffer:CMSampleBuffer,
                       from connection:AVCaptureConnection) {
        let now=ProcessInfo.processInfo.systemUptime
        guard now-last>=0.20,let buffer=CMSampleBufferGetImageBuffer(sampleBuffer),
              CVPixelBufferGetPlaneCount(buffer)>0 else{return}
        last=now
        guard CVPixelBufferLockBaseAddress(buffer,.readOnly)==kCVReturnSuccess else{return}
        defer{CVPixelBufferUnlockBaseAddress(buffer,.readOnly)}
        guard let start=CVPixelBufferGetBaseAddressOfPlane(buffer,0) else{return}
        let w=CVPixelBufferGetWidthOfPlane(buffer,0), h=CVPixelBufferGetHeightOfPlane(buffer,0)
        let stride=CVPixelBufferGetBytesPerRowOfPlane(buffer,0)
        guard w>2,h>2,stride>=w else{return}
        let scale=min(1.0,128.0/Double(max(w,h)))
        let sw=max(3,Int((Double(w)*scale).rounded()))
        let sh=max(3,Int((Double(h)*scale).rounded()))
        let bytes=start.assumingMemoryBound(to:UInt8.self)
        let full=CVPixelBufferGetPixelFormatType(buffer)==kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        var luma=[Int](repeating:0,count:sw*sh)
        var result=NativePreviewMetrics()
        for y in 0..<sh {
            let sy=min(h-1,y*h/sh)
            for x in 0..<sw {
                let raw=Int(bytes[sy*stride+min(w-1,x*w/sw)])
                let v=full ? raw : max(0,min(255,(raw-16)*255/219))
                luma[y*sw+x]=v
                result.bins[min(31,v/8)]+=1
            }
        }
        var zebra=[UInt8](repeating:0,count:sw*sh*4)
        var peak=zebra
        for y in 1..<(sh-1) {
            for x in 1..<(sw-1) {
                let i=y*sw+x,p=i*4
                if luma[i]>=245 && ((x+y)/3)%2==0 {
                    zebra[p]=200; zebra[p+1]=140; zebra[p+3]=200
                }
                let edge=abs(luma[i+1]-luma[i-1])+abs(luma[i+sw]-luma[i-sw])
                if edge>=65 {
                    peak[p]=0; peak[p+1]=200; peak[p+2]=120; peak[p+3]=200
                }
            }
        }
        result.zebra=Self.makeImage(zebra,sw,sh)
        result.peaking=Self.makeImage(peak,sw,sh)
        deliver?(result)
    }
    private static func makeImage(_ pixels:[UInt8],_ w:Int,_ h:Int)->CGImage? {
        guard let provider=CGDataProvider(data:Data(pixels) as CFData) else{return nil}
        return CGImage(width:w,height:h,bitsPerComponent:8,bitsPerPixel:32,bytesPerRow:w*4,
                       space:CGColorSpaceCreateDeviceRGB(),
                       bitmapInfo:CGBitmapInfo(rawValue:CGImageAlphaInfo.premultipliedLast.rawValue),
                       provider:provider,decode:nil,shouldInterpolate:false,intent:.defaultIntent)
    }
}

private final class NativeCameraLevel:ObservableObject {
    @Published private(set) var angle:Double?
    private let motion=CMMotionManager()
    func start() {
        guard motion.isAccelerometerAvailable,!motion.isAccelerometerActive else{return}
        motion.accelerometerUpdateInterval=0.1
        motion.startAccelerometerUpdates(to:OperationQueue.main) {[weak self] sample,_ in
            guard let self,let a=sample?.acceleration else{return}
            guard hypot(a.x,a.y)>0.25 else{self.angle=nil;return}
            self.angle=atan2(a.x,-a.y)*180/Double.pi
        }
    }
    func stop() {motion.stopAccelerometerUpdates();angle=nil}
    deinit {motion.stopAccelerometerUpdates()}
}

private final class NativeCameraController:NSObject,ObservableObject {
    @Published private(set) var ready=false
    @Published private(set) var capturing=false
    @Published private(set) var rawAvailable=false
    @Published private(set) var heicAvailable=false
    @Published private(set) var flashAvailable=false
    @Published private(set) var selectedLens:NativeCameraLens = .wide
    @Published private(set) var availableLenses:Set<NativeCameraLens> = [.wide]
    // Build127: default requests genuine Bayer DNG. Unsupported lenses
    // remain explicitly blocked; never silently switch to JPEG.
    @Published private(set) var format:NativePhotoFormat = .raw
    @Published private(set) var ratio:NativeCameraRatio = .fourThree
    @Published private(set) var flashEnabled=false
    @Published var errorMessage:String?
    @Published private(set) var notice:String?
    @Published private(set) var readings=NativeCameraReadings()
    @Published private(set) var adjusting=false
    @Published private(set) var analysisEnabled=false
    @Published private(set) var metrics:NativePreviewMetrics?
    @Published private(set) var bracketActive=false
    var onCapture:((NextLevelCapturedPhoto)->Bool)?
    let session=AVCaptureSession()
    private let sessionQueue=DispatchQueue(label:"sf.native.camera.capture-session")
    private let output=AVCapturePhotoOutput()
    private var videoInput:AVCaptureDeviceInput?
    private var captureDelegate:NativePhotoCaptureDelegate?
    private var active=false
    private var readingTimer:DispatchSourceTimer?
    private let analysisOutput=AVCaptureVideoDataOutput()
    private let analyzer=NativePreviewAnalyzer()
    private let analysisQueue=DispatchQueue(label:"sf.native.camera.preview-analysis",qos:.utility)
    private var bracketBase:NativeCameraReadings?
    private var bracketRemaining:[Double]=[]
    private var controlRequest:UUID?


    override init() {
        super.init()
        analyzer.deliver={[weak self] value in
            DispatchQueue.main.async {[weak self] in
                guard let self,self.active,self.analysisEnabled,!self.capturing else{return}
                self.metrics=value
            }
        }
    }
    func start() {
        guard !active else {return}
        active=true
        if let prior=NativeRAWCaptureTrace.unresolved() {
            errorMessage="上次 RAW 拍摄未正常结束，最后阶段：「\(prior)」。这并不直接证明崩溃原因。如再次退出，请在 iOS「设置 → 隐私与安全性 → 分析与改进 → 分析数据」提供 SpektraFilm 的 .ips 崩溃报告。"
            NativeRAWCaptureTrace.clear()
        }
        switch AVCaptureDevice.authorizationStatus(for:.video) {
        case .authorized:configure()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for:.video) {[weak self] allowed in
                DispatchQueue.main.async {
                    guard let self,self.active else{return}
                    if allowed {self.configure()}
                    else {self.errorMessage="未获得摄像头权限，请在系统设置中授权"}
                }
            }
        case .restricted,.denied:
            errorMessage="相机访问受限。请检查 iOS 的相机授权。"
        @unknown default:errorMessage="无法读取相机权限状态"
        }
    }
    func stop() {
        active=false
        ready=false
        adjusting=false
        controlRequest=nil
        bracketBase=nil
        bracketRemaining=[]
        bracketActive=false
        onCapture=nil
        // Do not erase a pending RAW breadcrumb on force-quit / crash.
        if !capturing {NativeRAWCaptureTrace.clear()}
        sessionQueue.async {[weak self] in
            guard let self else{return}
            self.readingTimer?.cancel()
            self.readingTimer=nil
            self.removePreviewOutput()
            if self.session.isRunning {self.session.stopRunning()}
            self.captureDelegate=nil
        }
    }
    private func report(_ message:String) {
        DispatchQueue.main.async {[weak self] in self?.errorMessage=message}
    }
    private func cameraDevice(_ lens:NativeCameraLens)->AVCaptureDevice? {
        AVCaptureDevice.default(lens.deviceType,for:.video,position:lens.position)
    }
    private func configure() {
        sessionQueue.async {[weak self] in
            guard let self else{return}
            guard let device=self.cameraDevice(.wide) ??
                self.cameraDevice(.front) else {
                self.report("当前设备没有可用摄像头")
                return
            }
            do {
                let input=try AVCaptureDeviceInput(device:device)
                self.session.beginConfiguration()
                self.session.sessionPreset = .photo
                guard self.session.canAddInput(input),
                      self.session.canAddOutput(self.output) else {
                    self.session.commitConfiguration()
                    self.report("相机捕获会话不支持当前镜头和照片输出组合")
                    return
                }
                self.session.addInput(input)
                self.session.addOutput(self.output)
                self.output.isHighResolutionCaptureEnabled=true
                // Must be decided BEFORE startRunning; toggling during
                // capture can cause an expensive session rebuild.
                self.output.maxPhotoQualityPrioritization = .balanced
                self.session.commitConfiguration()
                self.videoInput=input
                self.session.startRunning()
                self.refreshCapabilities(device:device)
                self.beginReadings()
            } catch {self.report("相机启动失败："+error.localizedDescription)}
        }
    }
    private func refreshCapabilities(device:AVCaptureDevice) {
        let lenses=Set(NativeCameraLens.allCases.filter{
            self.cameraDevice($0) != nil
        })
        let hasBayer=output.availableRawPhotoPixelFormatTypes.contains {
            AVCapturePhotoOutput.isBayerRAWPixelFormat($0)
        }
        let heic=output.availablePhotoCodecTypes.contains(.hevc)
        let flash=device.hasFlash
        let snapshot=NativeCameraReadings(device:device)
        DispatchQueue.main.async {[weak self] in
            guard let self,self.active else{return}
            self.selectedLens=NativeCameraLens.allCases.first(where:{
                $0.deviceType == device.deviceType && $0.position == device.position
            }) ?? .wide
            self.availableLenses=lenses
            self.rawAvailable=hasBayer
            self.heicAvailable=heic
            self.flashAvailable=flash
            self.readings=snapshot
            self.ready=self.session.isRunning
        }
    }
    func selectLens(_ lens:NativeCameraLens) {
        guard !capturing,!adjusting,!bracketActive,availableLenses.contains(lens) else{return}
        analysisEnabled=false
        metrics=nil
        ready=false
        sessionQueue.async {[weak self] in
            guard let self else{return}
            guard let device=self.cameraDevice(lens) else {
                self.report("摄像头不可用")
                self.removePreviewOutput()
                if let previous=self.videoInput?.device {self.refreshCapabilities(device:previous)}
                return
            }
            do {
                let next=try AVCaptureDeviceInput(device:device)
                self.removePreviewOutput()
                self.session.beginConfiguration()
                if let old=self.videoInput {self.session.removeInput(old)}
                if self.session.canAddInput(next) {
                    self.session.addInput(next)
                    self.videoInput=next
                } else {
                    if let old=self.videoInput {self.session.addInput(old)}
                    self.session.commitConfiguration()
                    self.report("此镜头不能加入当前照片会话，原镜头已保留")
                    self.refreshCapabilities(device:self.videoInput?.device ?? device)
                    return
                }
                self.session.commitConfiguration()
                self.refreshCapabilities(device:device)
            } catch {
                self.report("镜头切换失败："+error.localizedDescription)
                if let previous=self.videoInput?.device {self.refreshCapabilities(device:previous)}
            }
        }
    }
    func selectRatio(_ value:NativeCameraRatio) {
        guard !capturing,!adjusting,!bracketActive else {return}
        ratio=value
    }
    func selectFormat(_ value:NativePhotoFormat) {
        guard !capturing,!adjusting,!bracketActive else{return}
        guard value != .raw || rawAvailable else {
            errorMessage="当前镜头不支持 Bayer RAW DNG，不会回退为 JPEG"
            return
        }
        guard value != .heic || heicAvailable else {
            errorMessage="当前镜头不支持 HEIC 格式"
            return
        }
        format=value
    }
    func toggleFlash() {
        guard !capturing,!adjusting,!bracketActive,flashAvailable else{return}
        flashEnabled.toggle()
    }
    private func beginReadings() {
        // Timer and device reads are confined to the serial capture queue.
        readingTimer?.cancel()
        let timer=DispatchSource.makeTimerSource(queue:sessionQueue)
        timer.schedule(deadline:.now(),repeating:.milliseconds(250),leeway:.milliseconds(50))
        timer.setEventHandler {[weak self] in
            guard let self,let d=self.videoInput?.device,self.session.isRunning else{return}
            let snapshot=NativeCameraReadings(device:d)
            DispatchQueue.main.async {[weak self] in
                guard let self,self.active,self.ready else{return}
                self.readings=snapshot
            }
        }
        readingTimer=timer
        timer.resume()
    }

    /// Completion handlers for custom ISO/shutter/focus/WB mean the device
    /// has applied the request. Keep shutter and lens switching blocked until
    /// these callbacks arrive; never merely simulate settings on the image.
    private func changeDevice(_ label:String,
                              _ action:@escaping(AVCaptureDevice,DispatchGroup)throws->Void,
                              completion:((Bool)->Void)?=nil) {
        guard active,ready,!capturing,!adjusting else {completion?(false);return}
        adjusting=true
        let request=UUID()
        controlRequest=request
        // A missing device callback must never permit a misconfigured shot.
        // Reopening the camera reinitializes the known-safe capture session.
        DispatchQueue.main.asyncAfter(deadline:.now()+8) {[weak self] in
            guard let self,self.active,self.controlRequest==request else{return}
            self.controlRequest=nil
            self.adjusting=false
            self.ready=false
            self.bracketBase=nil
            self.bracketRemaining=[]
            self.bracketActive=false
            self.errorMessage="设备未确认拍摄参数。为确保 RAW 真实曝光，请关闭并重新打开相机。"
        }
        sessionQueue.async {[weak self] in
            guard let self else{return}
            guard let d=self.videoInput?.device,self.session.isRunning else {
                DispatchQueue.main.async {
                    guard self.active,self.controlRequest==request else{return}
                    self.controlRequest=nil
                    self.adjusting=false
                    self.errorMessage="相机未就绪：\(label)"
                    completion?(false)
                }
                return
            }
            let group=DispatchGroup()
            var issue:String?
            do {
                try d.lockForConfiguration()
                defer{d.unlockForConfiguration()}
                try action(d,group)
            } catch {issue=error.localizedDescription}
            let failure=issue
            group.notify(queue:self.sessionQueue) {[weak self] in
                guard let self else{return}
                let snapshot=NativeCameraReadings(device:d)
                DispatchQueue.main.async {
                    guard self.active,self.controlRequest==request else{return}
                    self.controlRequest=nil
                    self.readings=snapshot
                    self.adjusting=false
                    if let failure {self.errorMessage=label+"："+failure}
                    completion?(failure == nil)
                }
            }
        }
    }
    private static func customExposure(_ d:AVCaptureDevice,_ group:DispatchGroup,
                                       iso:Float,seconds:Double)throws {
        let r=NativeCameraReadings(device:d)
        guard r.manualExposure,iso.isFinite,seconds.isFinite,seconds>0,
              (r.minISO...r.maxISO).contains(iso),
              seconds>=r.minSeconds,seconds<=r.maxSeconds else {
            throw NativeCameraControlError.unavailable("当前镜头不支持该 ISO / 快门组合")
        }
        // Preserve the exact device boundary times when selecting a limit.
        let duration:CMTime
        if seconds == r.minSeconds {duration=d.activeFormat.minExposureDuration}
        else if seconds == r.maxSeconds {duration=d.activeFormat.maxExposureDuration}
        else {duration=CMTime(seconds:seconds,preferredTimescale:1_000_000_000)}
        guard CMTimeCompare(duration,d.activeFormat.minExposureDuration)>=0,
              CMTimeCompare(duration,d.activeFormat.maxExposureDuration)<=0 else {
            throw NativeCameraControlError.unavailable("快门超出镜头支持范围")
        }
        group.enter()
        d.setExposureModeCustom(duration:duration,iso:iso) {_ in group.leave()}
    }
    private static func exposureBias(_ d:AVCaptureDevice,_ group:DispatchGroup,_ ev:Float)throws {
        guard ev.isFinite,ev>=d.minExposureTargetBias,ev<=d.maxExposureTargetBias,
              d.exposureMode != .custom else {
            throw NativeCameraControlError.unavailable("曝光补偿仅适用于自动测光与 AE 锁定")
        }
        group.enter()
        d.setExposureTargetBias(ev) {_ in group.leave()}
    }
    private static func customFocus(_ d:AVCaptureDevice,_ group:DispatchGroup,_ focus:Float)throws {
        guard d.isFocusModeSupported(.locked),d.isLockingFocusWithCustomLensPositionSupported,
              focus.isFinite,(0...1).contains(focus) else {
            throw NativeCameraControlError.unavailable("此镜头不支持手动焦点")
        }
        group.enter()
        d.setFocusModeLocked(lensPosition:focus) {_ in group.leave()}
    }
    private static func customWB(_ d:AVCaptureDevice,_ group:DispatchGroup,
                                 temperature:Float,tint:Float)throws {
        guard temperature.isFinite,tint.isFinite,
              (2500...10000).contains(temperature),(-100...100).contains(tint),
              d.isWhiteBalanceModeSupported(.locked),d.isLockingWhiteBalanceWithCustomDeviceGainsSupported else {
            throw NativeCameraControlError.unavailable("此镜头不支持该白平衡设置")
        }
        var gains=d.deviceWhiteBalanceGains(for:.init(temperature:temperature,tint:tint))
        let maximum=d.maxWhiteBalanceGain
        guard maximum.isFinite,maximum>=1,gains.redGain.isFinite,
              gains.greenGain.isFinite,gains.blueGain.isFinite else {
            throw NativeCameraControlError.unavailable("白平衡增益无效")
        }
        gains.redGain=max(1,min(maximum,gains.redGain))
        gains.greenGain=max(1,min(maximum,gains.greenGain))
        gains.blueGain=max(1,min(maximum,gains.blueGain))
        group.enter()
        d.setWhiteBalanceModeLocked(with:gains) {_ in group.leave()}
    }
    func setExposureAuto() {
        changeDevice("自动曝光") {d,_ in
            guard d.isExposureModeSupported(.continuousAutoExposure) else {
                throw NativeCameraControlError.unavailable("镜头不支持连续自动曝光")
            }
            d.exposureMode = .continuousAutoExposure
        }
    }
    func lockExposure() {
        changeDevice("锁定曝光") {d,_ in
            guard d.isExposureModeSupported(.locked) else {
                throw NativeCameraControlError.unavailable("镜头不支持 AE 锁定")
            }
            d.exposureMode = .locked
        }
    }
    func setManualExposure(iso:Float?=nil,seconds:Double?=nil) {
        changeDevice("手动曝光") {d,group in
            try Self.customExposure(d,group,iso:iso ?? d.iso,seconds:seconds ?? CMTimeGetSeconds(d.exposureDuration))
        }
    }
    func setEV(_ ev:Float) {
        changeDevice("曝光补偿") {d,group in try Self.exposureBias(d,group,ev)}
    }
    func setFocusAuto() {
        changeDevice("自动对焦") {d,_ in
            guard d.isFocusModeSupported(.continuousAutoFocus) else {
                throw NativeCameraControlError.unavailable("镜头不支持连续自动对焦")
            }
            d.focusMode = .continuousAutoFocus
        }
    }
    func lockFocus() {
        changeDevice("锁定焦点") {d,_ in
            guard d.isFocusModeSupported(.locked) else {
                throw NativeCameraControlError.unavailable("镜头不支持 AF 锁定")
            }
            d.focusMode = .locked
        }
    }
    func setManualFocus(_ focus:Float) {
        changeDevice("手动对焦") {d,group in try Self.customFocus(d,group,focus)}
    }
    func setWBAuto() {
        changeDevice("自动白平衡") {d,_ in
            guard d.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) else {
                throw NativeCameraControlError.unavailable("镜头不支持自动白平衡")
            }
            d.whiteBalanceMode = .continuousAutoWhiteBalance
        }
    }
    func lockWB() {
        changeDevice("锁定白平衡") {d,_ in
            guard d.isWhiteBalanceModeSupported(.locked) else {
                throw NativeCameraControlError.unavailable("镜头不支持白平衡锁定")
            }
            d.whiteBalanceMode = .locked
        }
    }
    func setManualWB(temperature:Float?=nil,tint:Float?=nil) {
        changeDevice("手动白平衡") {d,group in
            let wb=d.temperatureAndTintValues(for:d.deviceWhiteBalanceGains)
            try Self.customWB(d,group,temperature:temperature ?? max(2500,min(10000,wb.temperature)),
                              tint:tint ?? max(-100,min(100,wb.tint)))
        }
    }
    func tap(at point:CGPoint) {
        guard !bracketActive else{return}
        changeDevice("点击对焦 / 测光") {d,_ in
            // Manual or independently locked values are never overwritten.
            if d.focusMode != .locked,d.isFocusPointOfInterestSupported,d.isFocusModeSupported(.autoFocus) {
                d.focusPointOfInterest=point
                d.focusMode = .autoFocus
            }
            if d.exposureMode != .custom,d.exposureMode != .locked,
               d.isExposurePointOfInterestSupported,d.isExposureModeSupported(.continuousAutoExposure) {
                d.exposurePointOfInterest=point
                d.exposureMode = .continuousAutoExposure
            }
        }
    }
    func resetControls() {
        changeDevice("恢复自动") {d,group in
            if d.isExposureModeSupported(.continuousAutoExposure) {
                d.exposureMode = .continuousAutoExposure
                if d.minExposureTargetBias<=0,d.maxExposureTargetBias>=0 {try Self.exposureBias(d,group,0)}
            }
            if d.isFocusModeSupported(.continuousAutoFocus) {d.focusMode = .continuousAutoFocus}
            if d.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) {d.whiteBalanceMode = .continuousAutoWhiteBalance}
            if d.isFocusPointOfInterestSupported {d.focusPointOfInterest=CGPoint(x:0.5,y:0.5)}
            if d.isExposurePointOfInterestSupported {d.exposurePointOfInterest=CGPoint(x:0.5,y:0.5)}
        }
    }
    private var memoryKey:String {"SF.NativeCamera.settings."+selectedLens.rawValue}
    func rememberControls() {
        guard ready,!adjusting,!capturing,!bracketActive else{return}
        guard readings.exposureMode != .locked,
              (readings.focusMode != .locked || readings.manualFocus),
              (readings.wbMode != .locked || readings.manualWB) else {
            notice="当前锁定状态不能精确恢复；请先切换可设置的自动或手动模式"
            return
        }
        if let data=try? JSONEncoder().encode(NativeCameraMemory(readings)) {
            UserDefaults.standard.set(data,forKey:memoryKey)
            notice="已记住当前镜头的实际参数"
        } else {
            errorMessage="设备读数无效，未保存参数"
        }
    }
    func recallControls() {
        guard let data=UserDefaults.standard.data(forKey:memoryKey),
              let saved=try? JSONDecoder().decode(NativeCameraMemory.self,from:data) else {
            notice="此镜头还没有保存的参数";return
        }
        // Validate a recalled profile against the current device before
        // changing it. Switching hardware/format cannot force illegal values.
        let r=readings
        guard saved.exposureMode != AVCaptureDevice.ExposureMode.locked.rawValue,
              (saved.exposureMode != AVCaptureDevice.ExposureMode.custom.rawValue ||
               (r.manualExposure && saved.iso>=r.minISO && saved.iso<=r.maxISO &&
                saved.seconds>=r.minSeconds && saved.seconds<=r.maxSeconds)),
              (saved.exposureMode != AVCaptureDevice.ExposureMode.locked.rawValue || r.exposureLock),
              (saved.exposureMode == AVCaptureDevice.ExposureMode.custom.rawValue ||
               (r.autoExposure && saved.ev>=r.minEV && saved.ev<=r.maxEV)),
              (saved.focusMode != AVCaptureDevice.FocusMode.locked.rawValue || r.manualFocus),
              (saved.wbMode != AVCaptureDevice.WhiteBalanceMode.locked.rawValue || r.manualWB) else {
            errorMessage="保存的参数不适用于当前镜头或格式；未应用"
            return
        }
        changeDevice("恢复拍摄参数") {d,group in
            if saved.exposureMode == AVCaptureDevice.ExposureMode.custom.rawValue {
                try Self.customExposure(d,group,iso:saved.iso,seconds:saved.seconds)
            } else if d.isExposureModeSupported(.continuousAutoExposure) {
                d.exposureMode = .continuousAutoExposure
                try Self.exposureBias(d,group,saved.ev)
            }
            if saved.focusMode == AVCaptureDevice.FocusMode.locked.rawValue {
                try Self.customFocus(d,group,saved.focus)
            } else if d.isFocusModeSupported(.continuousAutoFocus) {d.focusMode = .continuousAutoFocus}
            if saved.wbMode == AVCaptureDevice.WhiteBalanceMode.locked.rawValue {
                try Self.customWB(d,group,temperature:max(2500,min(10000,saved.temperature)),tint:max(-100,min(100,saved.tint)))
            } else if d.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) {d.whiteBalanceMode = .continuousAutoWhiteBalance}
        } completion:{[weak self] success in
            if success {self?.notice="已恢复记忆参数；显示设备实际读数"}
        }
    }

    /// Optional preview-only video output. Never changes the requested
    /// photo settings or RAW pixel format and is off on camera startup.
    func setPreviewAnalysis(_ enabled:Bool) {
        guard ready,!capturing,!adjusting,!bracketActive,enabled != analysisEnabled else{return}
        adjusting=true
        sessionQueue.async {[weak self] in
            guard let self else{return}
            guard let device=self.videoInput?.device else {
                DispatchQueue.main.async {
                    self.adjusting=false
                    self.analysisEnabled=false
                    self.errorMessage="取景会话未就绪"
                }
                return
            }
            let beforeFormat=device.activeFormat
            let before=self.output.availableRawPhotoPixelFormatTypes.filter {AVCapturePhotoOutput.isBayerRAWPixelFormat($0)}
            var accepted=false
            if enabled {
                let formats=self.analysisOutput.availableVideoPixelFormatTypes
                let choices=[kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange]
                if let pixel=choices.first(where:{formats.contains($0)}) {
                    self.analysisOutput.videoSettings=[kCVPixelBufferPixelFormatTypeKey as String:pixel]
                    self.analysisOutput.alwaysDiscardsLateVideoFrames=true
                    self.analysisOutput.setSampleBufferDelegate(self.analyzer,queue:self.analysisQueue)
                    self.session.beginConfiguration()
                    if self.session.canAddOutput(self.analysisOutput) {
                        self.session.addOutput(self.analysisOutput)
                        accepted=true
                    }
                    self.session.commitConfiguration()
                    if accepted,let connection=self.analysisOutput.connection(with:.video),
                       connection.isVideoOrientationSupported {
                        connection.videoOrientation = .portrait
                        if connection.isVideoMirroringSupported {
                            connection.automaticallyAdjustsVideoMirroring=false
                            connection.isVideoMirrored=device.position == .front
                        }
                    } else {accepted=false}
                    let after=self.output.availableRawPhotoPixelFormatTypes.filter {AVCapturePhotoOutput.isBayerRAWPixelFormat($0)}
                    if !Set(before).isSubset(of:Set(after)) || device.activeFormat !== beforeFormat {accepted=false}
                }
            }
            if !accepted {
                self.removePreviewOutput()
            }
            // If the session cannot restore the original active format,
            // keep the shutter blocked instead of relying on a changed RAW
            // sensor configuration. The user can close/reopen the camera.
            let restored=device.activeFormat === beforeFormat &&
                Set(before).isSubset(of:Set(self.output.availableRawPhotoPixelFormatTypes))
            self.refreshCapabilities(device:device)
            DispatchQueue.main.async {
                guard self.active else{return}
                self.adjusting=false
                self.analysisEnabled=accepted && restored
                self.metrics=nil
                if !restored {
                    self.ready=false
                    self.errorMessage="取景辅助改变了原照片配置；为保证 Bayer RAW，请关闭并重新打开相机。"
                } else if enabled && !accepted {
                    self.notice="取景分析与当前相机会话不兼容，已关闭辅助功能；不会降级 RAW"
                }
            }
        }
    }
    private func removePreviewOutput() {
        analysisOutput.setSampleBufferDelegate(nil,queue:nil)
        if session.outputs.contains(where:{$0 === analysisOutput}) {
            session.beginConfiguration()
            session.removeOutput(analysisOutput)
            session.commitConfiguration()
        }
    }

    /// A three-shot bracket is deliberately sequential: each full native
    /// Bayer DNG must be archived before requesting the next exposure.
    /// No synthetic EV, merged HDR, RAW substitution, or multi-buffer burst.
    func startBracket() {
        guard active,ready,format == .raw,rawAvailable,!capturing,!adjusting,!bracketActive else{return}
        let base=readings
        let exposures=[base.seconds*0.5,base.seconds,base.seconds*2]
        guard base.exposureMode != .locked,base.manualExposure,
              (base.exposureMode == .custom || base.autoExposure),
              base.seconds.isFinite,base.seconds>0,
              base.iso.isFinite,base.iso>=base.minISO,base.iso<=base.maxISO,
              exposures.allSatisfy({$0>=base.minSeconds && $0<=base.maxSeconds}) else {
            errorMessage="±1 EV 包围曝光需解开 AE 锁定且快门在镜头支持范围内；未拍摄任何照片。"
            return
        }
        bracketBase=base
        bracketRemaining=exposures
        bracketActive=true
        advanceBracket()
    }
    private func advanceBracket() {
        guard bracketActive,let base=bracketBase else{return}
        guard !bracketRemaining.isEmpty else {finishBracket(success:true);return}
        let duration=bracketRemaining.removeFirst()
        notice="包围曝光 \(3-bracketRemaining.count)/3 · 固定 ISO \(Int(base.iso.rounded()))"
        changeDevice("包围曝光") {d,group in
            try Self.customExposure(d,group,iso:base.iso,seconds:duration)
        } completion:{[weak self] ok in
            guard let self else{return}
            if ok {self.capture()} else {self.finishBracket(success:false)}
        }
    }
    private func finishBracket(success:Bool) {
        guard let base=bracketBase else {bracketActive=false;return}
        bracketBase=nil
        bracketRemaining=[]
        changeDevice("恢复包围曝光前的参数") {d,group in
            if base.exposureMode == .custom {
                try Self.customExposure(d,group,iso:base.iso,seconds:base.seconds)
            } else if d.isExposureModeSupported(.continuousAutoExposure) {
                d.exposureMode = .continuousAutoExposure
                try Self.exposureBias(d,group,base.ev)
            } else {
                throw NativeCameraControlError.unavailable("不能恢复原自动曝光模式，请手动复位")
            }
        } completion:{[weak self] restored in
            guard let self else{return}
            self.bracketActive=false
            if restored {
                self.notice=success ? "包围曝光完成：3 张独立 RAW 已归档" : "包围曝光已停止；已保存的 DNG 保留"
            }
        }
    }

    func capture() {
        guard active,ready,!capturing,!adjusting else {
            errorMessage="相机尚未准备好"
            return
        }
        capturing=true
        let wantedFormat=format,wantedRatio=ratio,flash=flashEnabled
        if wantedFormat == .raw {
            NativeRAWCaptureTrace.mark("RAW 快门按下，准备提交原生拍摄请求")
        }
        sessionQueue.async {[weak self] in
            guard let self else{return}
            let jpegAllowed=self.output.availablePhotoCodecTypes.contains(.jpeg)
            let heicAllowed=self.output.availablePhotoCodecTypes.contains(.hevc)
            let raw=self.output.availableRawPhotoPixelFormatTypes.first {
                AVCapturePhotoOutput.isBayerRAWPixelFormat($0)
            }
            guard self.session.isRunning,
                  self.output.connection(with:.video)?.isEnabled == true,
                  self.videoInput != nil else {
                self.finishFailure("RAW/JPEG 前置检查失败：摄像头会话或照片输出连接未就绪")
                return
            }
            guard jpegAllowed && (wantedFormat != .heic || heicAllowed) else {
                self.finishFailure("当前照片输出不支持请求的 JPEG/HEIC 编码")
                return
            }
            if wantedFormat == .raw && raw == nil {
                self.finishFailure("当前镜头不支持 Bayer RAW；未静默拍成 JPEG")
                return
            }
            let codec:AVVideoCodecType=wantedFormat == .heic ? .hevc : .jpeg
            let dictionary:[String:Any]=[AVVideoCodecKey:codec]
            let settings:AVCapturePhotoSettings
            if wantedFormat == .raw,let raw {
                settings=AVCapturePhotoSettings(
                    rawPixelFormatType:raw,processedFormat:dictionary
                )
                // Bayer RAW requires disabled stabilization. The full
                // sensor DNG dimensions are unaffected by this processed
                // JPEG-only high-resolution request, so avoid the high-res
                // processed pipeline for RAW+JPEG on legacy iOS 16.5.1.
                settings.isAutoStillImageStabilizationEnabled=false
                settings.flashMode = .off
                settings.isHighResolutionPhotoEnabled=false
            } else {
                settings=AVCapturePhotoSettings(format:dictionary)
                if flash && self.videoInput?.device.hasFlash == true {
                    settings.flashMode = .on
                }
            }
            if wantedFormat != .raw {
                settings.isHighResolutionPhotoEnabled=true
            }
            // The output advertises balanced as maximum. RAW uses the
            // least complicated speed capture mode while preserving
            // unchanged Bayer sensor samples and a companion JPEG.
            settings.photoQualityPrioritization =
                wantedFormat == .raw ? .speed : .balanced
            let processor=NativePhotoCaptureDelegate(
                format:wantedFormat,ratio:wantedRatio
            ) {[weak self] outcome in
                guard let self else{return}
                self.capturing=false
                self.sessionQueue.async {[weak self] in
                    self?.captureDelegate=nil
                }
                switch outcome {
                case .success(let photo):
                    let saved=self.onCapture?(photo) ?? false
                    if self.bracketActive {
                        if saved {self.advanceBracket()} else {self.finishBracket(success:false)}
                    }
                case .failure(let error):
                    self.errorMessage="原生拍摄失败："+error.localizedDescription
                    if self.bracketActive {self.finishBracket(success:false)}
                }
            }
            self.captureDelegate=processor
            if wantedFormat == .raw {
                NativeRAWCaptureTrace.mark(
                    "RAW AVFoundation capturePhoto 请求即将提交（格式 \(raw ?? 0)）"
                )
            }
            // capturePhoto(with:delegate:) validates RAW settings by
            // Objective-C exceptions, not Swift throws. The ObjC barrier
            // prevents synchronous invalid-argument process termination.
            // Async capture and Jetsam failures still need physical logs.
            if let problem=SFNativeCaptureSafety.startPhotoOutput(
                self.output,settings:settings,delegate:processor
            ) {
                self.captureDelegate=nil
                self.finishFailure(problem)
            }
        }
    }
    private func finishFailure(_ message:String) {
        NativeRAWCaptureTrace.clear()
        DispatchQueue.main.async {[weak self] in
            guard let self else{return}
            self.capturing=false
            self.errorMessage=message
            if self.bracketActive {self.finishBracket(success:false)}
        }
    }
}

private enum NativeSettingsPanel:String,CaseIterable {
    case exposure="曝光"
    case focus="对焦"
    case whiteBalance="白平衡"
}

/// User scrubs a local draft; hardware configuration only occurs when they
/// release it. Live metering doesn't jump the thumb while it is touched.
private struct NativeCameraSlider:View {
    let title:String
    let value:Double
    let lower:Double
    let upper:Double
    let display:(Double)->String
    let commit:(Double)->Void
    @State private var draft=0.0
    @State private var editing=false
    private var valid:Bool {lower.isFinite && upper.isFinite && lower<upper}
    private var safeRange:ClosedRange<Double> {valid ? lower...upper : 0...1}
    private func bounded(_ x:Double)->Double {
        let range=safeRange
        return x.isFinite ? min(range.upperBound,max(range.lowerBound,x)) : range.lowerBound
    }
    var body:some View {
        VStack(spacing:1) {
            HStack {
                Text(title).font(.caption)
                Spacer()
                Text(display(editing ? draft : value)).font(.caption.monospacedDigit())
            }
            Slider(value:$draft,in:safeRange,onEditingChanged:{ drag in
                editing=drag
                if !drag && valid {commit(bounded(draft))}
            })
            .tint(.yellow)
            .disabled(!valid)
        }
        .onAppear {draft=bounded(value)}
        .onChange(of:value) {v in if !editing {draft=bounded(v)}}
        .onChange(of:lower) {_ in draft=bounded(value)}
        .onChange(of:upper) {_ in draft=bounded(value)}
    }
}

private struct NativeCameraControlPanel:View {
    @ObservedObject var camera:NativeCameraController
    let panel:NativeSettingsPanel
    let close:()->Void
    private var r:NativeCameraReadings {camera.readings}
    private func mode(_ label:String,selected:Bool,enabled:Bool,action:@escaping()->Void)->some View {
        Button(action:action) {
            Text(label).font(.caption.weight(.semibold))
                .frame(maxWidth:.infinity,minHeight:30)
                .background(selected ? Color.yellow.opacity(0.26) : Color.white.opacity(0.1),
                            in:RoundedRectangle(cornerRadius:5))
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.4)
    }
    private func speedText(_ s:Double)->String {
        guard s.isFinite,s>0 else{return "—"}
        return s>=0.5 ? String(format:"%.2fs",s) : String(format:"1/%.0f",1/s)
    }
    var body:some View {
        VStack(spacing:5) {
            HStack {
                Text(panel.rawValue).font(.caption.weight(.semibold))
                Spacer()
                Button(action:close) {Image(systemName:"chevron.down").padding(6)}
                    .buttonStyle(.plain)
            }
            Group {
                switch panel {
                case .exposure: exposurePanel
                case .focus: focusPanel
                case .whiteBalance: wbPanel
                }
            }.disabled(camera.adjusting || camera.capturing || camera.bracketActive)
        }
        .padding(10)
        .background(.ultraThinMaterial,in:RoundedRectangle(cornerRadius:12))
        .environment(\.colorScheme,.dark)
    }
    private var exposurePanel:some View {
        VStack(spacing:3) {
            HStack(spacing:5) {
                mode("A 自动",selected:r.exposureMode != .locked && r.exposureMode != .custom,enabled:r.autoExposure) {camera.setExposureAuto()}
                mode("AE-L",selected:r.exposureMode == .locked,enabled:r.exposureLock) {camera.lockExposure()}
                mode("M 手动",selected:r.exposureMode == .custom,enabled:r.manualExposure) {camera.setManualExposure()}
            }
            if r.manualExposure && r.exposureMode == .custom {
                NativeCameraSlider(title:"ISO",value:log2(Double(max(1,r.iso))),
                                   lower:log2(Double(max(1,r.minISO))),upper:log2(Double(max(1,r.maxISO))),
                                   display:{String(format:"%.0f",pow(2,$0))},
                                   commit:{camera.setManualExposure(iso:min(r.maxISO,max(r.minISO,Float(pow(2,$0)))))})
                NativeCameraSlider(title:"快门",value:log2(max(0.000000001,r.seconds)),
                                   lower:log2(max(0.000000001,r.minSeconds)),upper:log2(max(0.000000001,r.maxSeconds)),
                                   display:{speedText(pow(2,$0))},
                                   commit:{camera.setManualExposure(seconds:min(r.maxSeconds,max(r.minSeconds,pow(2,$0))))})
            } else {
                NativeCameraSlider(title:"曝光补偿 EV",value:Double(r.ev),lower:Double(r.minEV),upper:Double(r.maxEV),
                                   display:{String(format:"%+.2f",$0)},commit:{camera.setEV(Float($0))})
                    .disabled(r.exposureMode == .custom)
            }
            HStack {
                Text("测光偏差")
                Spacer()
                Text(String(format:"%+.2f EV",r.meter)).monospacedDigit()
            }.font(.caption2).foregroundColor(.secondary)
        }
    }
    private var focusPanel:some View {
        VStack(spacing:3) {
            HStack(spacing:5) {
                mode("AF",selected:r.focusMode != .locked,enabled:r.autoFocus) {camera.setFocusAuto()}
                mode("AF-L / MF",selected:r.focusMode == .locked,enabled:r.focusLock) {camera.lockFocus()}
            }
            if r.manualFocus {
                NativeCameraSlider(title:"近 ↔ 远（镜头位置）",value:Double(r.focus),lower:0,upper:1,
                                   display:{String(format:"%.2f",$0)},commit:{camera.setManualFocus(Float($0))})
            } else {
                Text("当前镜头不支持手动焦点").font(.caption2).foregroundColor(.secondary)
            }
        }
    }
    private var wbPanel:some View {
        VStack(spacing:3) {
            HStack(spacing:5) {
                mode("AWB",selected:r.wbMode != .locked,enabled:r.autoWB) {camera.setWBAuto()}
                mode("WB-L",selected:r.wbMode == .locked,enabled:r.wbLock) {camera.lockWB()}
            }
            if r.manualWB {
                NativeCameraSlider(title:"色温 K",value:Double(r.temperature),lower:2500,upper:10000,
                                   display:{String(format:"%.0f",$0)},commit:{camera.setManualWB(temperature:Float($0))})
                NativeCameraSlider(title:"Tint 绿 ↔ 品红",value:Double(r.tint),lower:-100,upper:100,
                                   display:{String(format:"%+.0f",$0)},commit:{camera.setManualWB(tint:Float($0))})
            } else {
                Text("当前镜头不支持手动白平衡").font(.caption2).foregroundColor(.secondary)
            }
            Text("设备实际白平衡 · 不是冲印色温").font(.caption2).foregroundColor(.secondary)
        }
    }
}

private struct NativePreviewGrid:View {
    var body:some View {
        GeometryReader {geo in
            Path {p in
                for i in 1...2 {
                    let x=geo.size.width*CGFloat(i)/3
                    let y=geo.size.height*CGFloat(i)/3
                    p.move(to:CGPoint(x:x,y:0));p.addLine(to:CGPoint(x:x,y:geo.size.height))
                    p.move(to:CGPoint(x:0,y:y));p.addLine(to:CGPoint(x:geo.size.width,y:y))
                }
            }.stroke(Color.white.opacity(0.45),lineWidth:0.7)
        }
    }
}
private struct NativePreviewHistogram:View {
    let bins:[Int]
    var body:some View {
        VStack(alignment:.leading,spacing:2) {
            Text("取景亮度").font(.system(size:9,weight:.medium))
            GeometryReader {proxy in
                let peak=max(1,bins.max() ?? 1)
                let width=proxy.size.width/CGFloat(max(1,bins.count))
                HStack(alignment:.bottom,spacing:0) {
                    ForEach(bins.indices,id:\.self) {i in
                        Rectangle().fill(Color.white.opacity(0.85))
                            .frame(width:max(0.5,width-0.5),height:proxy.size.height*CGFloat(bins[i])/CGFloat(peak))
                    }
                }.frame(maxHeight:.infinity,alignment:.bottom)
            }.frame(height:38)
        }.padding(6).background(Color.black.opacity(0.68),in:RoundedRectangle(cornerRadius:6))
    }
}

struct NativeCameraScreen:View {
    let onCancel:()->Void
    /// Return an error only when the RAW archive itself failed.
    /// Non-RAW photos continue to enter the editor immediately.
    let onCapture:(NextLevelCapturedPhoto)->String?
    @StateObject private var camera=NativeCameraController()
    @State private var savedRAWCount=0
    @State private var panel:NativeSettingsPanel?
    @StateObject private var level=NativeCameraLevel()
    @AppStorage("SF.NativeCamera.grid") private var showGrid=true
    @AppStorage("SF.NativeCamera.level") private var showLevel=false
    @State private var showHistogram=false
    @State private var showZebra=false
    @State private var showPeaking=false
    private var controlsBlocked:Bool {
        !camera.ready || camera.capturing || camera.adjusting || camera.bracketActive
    }
    private func selectPanel(_ value:NativeSettingsPanel) {
        panel=panel == value ? nil : value
    }
    private func refreshAnalysis() {
        camera.setPreviewAnalysis(showHistogram || showZebra || showPeaking)
    }
    private func clearAnalysisToggles() {
        showHistogram=false;showZebra=false;showPeaking=false
    }
    private func readout(_ label:String,_ value:String,_ target:NativeSettingsPanel)->some View {
        Button {selectPanel(target)} label:{
            VStack(spacing:3) {
                Text(label).font(.system(size:10,weight:.medium)).foregroundColor(.secondary)
                Text(value).font(.system(size:13,weight:.semibold,design:.monospaced))
                    .lineLimit(1).minimumScaleFactor(0.65)
            }
            .frame(maxWidth:.infinity,minHeight:40)
            .background(panel == target ? Color.yellow.opacity(0.2) : Color.white.opacity(0.09),
                        in:RoundedRectangle(cornerRadius:7))
        }.buttonStyle(.plain)
    }
    private var statusStrip:some View {
        HStack(spacing:5) {
            readout("ISO · "+camera.readings.exposureText,
                    String(format:"%.0f",camera.readings.iso),.exposure)
            readout("快门",camera.readings.shutterText,.exposure)
            readout("EV",String(format:"%+.1f",camera.readings.ev),.exposure)
            readout(camera.readings.focusText,
                    String(format:"%.2f",camera.readings.focus),.focus)
            readout(camera.readings.wbText,
                    String(format:"%.0fK",camera.readings.temperature),.whiteBalance)
        }
        .padding(.horizontal,12)
        .disabled(controlsBlocked)
    }

    private var toolsMenu:some View {
        Menu {
            Button(showGrid ? "关闭九宫格":"开启九宫格") {showGrid.toggle()}
            Button(showLevel ? "关闭水平仪":"开启水平仪") {showLevel.toggle()}
            Section("取景辅助（非 RAW 诊断）") {
                Button(showHistogram ? "关闭直方图":"开启直方图") {showHistogram.toggle();refreshAnalysis()}
                Button(showZebra ? "关闭高光斑马纹":"开启高光斑马纹") {showZebra.toggle();refreshAnalysis()}
                Button(showPeaking ? "关闭峰值对焦":"开启峰值对焦") {showPeaking.toggle();refreshAnalysis()}
            }
            Section("拍摄参数") {
                Button("恢复自动 / EV 归零") {camera.resetControls()}
                Button("记住此镜头当前参数") {camera.rememberControls()}
                Button("恢复此镜头记忆参数") {camera.recallControls()}
                Button("RAW 包围曝光 −1 / 0 / +1 EV") {panel=nil;camera.startBracket()}
                    .disabled(camera.format != .raw || !camera.rawAvailable || !camera.readings.manualExposure ||
                              camera.readings.exposureMode == .locked)
            }
        } label:{
            Image(systemName:"slider.horizontal.3").frame(width:44,height:44)
        }
        .disabled(controlsBlocked)
        .accessibilityLabel("专业拍摄辅助与参数记忆")
    }
    private var viewfinder:some View {
        ZStack(alignment:.bottom) {
            NativeCameraPreview(session:camera.session,mirror:camera.selectedLens == .front,
                                onFocus:controlsBlocked ? nil : {camera.tap(at:$0)})
            GeometryReader {geo in
                ZStack {
                    if showZebra,let image=camera.metrics?.zebra {
                        Image(decorative:image,scale:1).resizable().interpolation(.none)
                            .scaledToFill().frame(width:geo.size.width,height:geo.size.height).clipped()
                    }
                    if showPeaking,let image=camera.metrics?.peaking {
                        Image(decorative:image,scale:1).resizable().interpolation(.none)
                            .scaledToFill().frame(width:geo.size.width,height:geo.size.height).clipped()
                    }
                    if showGrid {NativePreviewGrid()}
                    if showLevel,let angle=level.angle {
                        Capsule().fill(abs(angle)<1.5 ? Color.green : Color.yellow)
                            .frame(width:85,height:2).rotationEffect(.degrees(-angle))
                        Text(String(format:"%+.1f°",angle))
                            .font(.caption2.monospacedDigit()).foregroundColor(.white)
                            .padding(4).background(Color.black.opacity(0.6))
                            .offset(y:15)
                    }
                    if showHistogram,let bins=camera.metrics?.bins {
                        VStack {HStack {Spacer();NativePreviewHistogram(bins:bins).frame(width:108)};Spacer()}
                            .padding(8)
                    }
                }
            }.allowsHitTesting(false)
            if let panel {
                NativeCameraControlPanel(camera:camera,panel:panel,close:{self.panel=nil})
                    .padding(8)
            }
        }
        .aspectRatio(camera.ratio.portraitAspect,contentMode:.fit)
        .frame(maxWidth:.infinity)
        .clipped()
        .background(Color.black)
    }
    var body:some View {
        ZStack {
            Color.black.ignoresSafeArea()
            VStack(spacing:8) {
                HStack {
                    Button(action:onCancel) {
                        Image(systemName:"xmark")
                            .frame(width:44,height:44)
                    }
                    .disabled(camera.capturing || camera.bracketActive)
                    Spacer()
                    Text("SpektraFilm · RAW 相机")
                        .font(.system(size:14,weight:.semibold))
                    Spacer()
                    Button {camera.toggleFlash()} label: {
                        Image(systemName:camera.flashEnabled
                            ? "bolt.fill" : "bolt.slash")
                            .frame(width:44,height:44)
                    }
                    .disabled(!camera.flashAvailable || controlsBlocked ||
                              camera.format == .raw)
                    toolsMenu
                }
                .padding(.horizontal,12)
                statusStrip
                Spacer(minLength:0)
                viewfinder
                Spacer(minLength:0)
                HStack(spacing:8) {
                    ForEach(NativeCameraRatio.allCases) { shape in
                        Button(shape.rawValue) {camera.selectRatio(shape)}
                            .font(.system(size:12,weight:.semibold))
                            .frame(maxWidth:.infinity,minHeight:36)
                            .background(camera.ratio == shape
                                ? Color.accentColor.opacity(0.5)
                                : Color.white.opacity(0.13),
                                        in:RoundedRectangle(cornerRadius:8))
                    }
                }
                .padding(.horizontal,16)
                .disabled(controlsBlocked)
                HStack(spacing:8) {
                    ForEach(NativeCameraLens.allCases) { lens in
                        if camera.availableLenses.contains(lens) {
                            Button(lens.rawValue) {camera.selectLens(lens)}
                                .font(.system(size:12,weight:.semibold))
                                .frame(maxWidth:.infinity,minHeight:36)
                                .background(camera.selectedLens == lens
                                    ? Color.accentColor.opacity(0.5)
                                    : Color.white.opacity(0.13),
                                            in:RoundedRectangle(cornerRadius:8))
                                .disabled(controlsBlocked)
                        }
                    }
                }
                .padding(.horizontal,16)
                // Build127: format controls sit directly BELOW the
                // 0.5×/1×/tele/front lens row. Capture defaults to RAW.
                HStack(spacing:8) {
                    Text("格式")
                        .font(.system(size:11,weight:.semibold))
                        .foregroundColor(.secondary)
                        .frame(width:28,alignment:.leading)
                    Button("JPEG") {camera.selectFormat(.jpeg)}
                        .font(.system(size:12,weight:.semibold))
                        .frame(maxWidth:.infinity,minHeight:35)
                        .background(camera.format == .jpeg
                            ? Color.accentColor.opacity(0.5)
                            : Color.white.opacity(0.13),
                            in:RoundedRectangle(cornerRadius:8))
                        .disabled(controlsBlocked)
                    Button("RAW DNG") {camera.selectFormat(.raw)}
                        .font(.system(size:12,weight:.semibold))
                        .frame(maxWidth:.infinity,minHeight:35)
                        .background(camera.format == .raw
                            ? Color.accentColor.opacity(0.5)
                            : Color.white.opacity(0.13),
                            in:RoundedRectangle(cornerRadius:8))
                        .disabled(controlsBlocked || !camera.rawAvailable)
                        .opacity(camera.rawAvailable ? 1 : 0.5)
                    Menu {
                        Button("HEIC") {camera.selectFormat(.heic)}
                            .disabled(controlsBlocked || !camera.heicAvailable)
                    } label: {
                        Text(camera.format == .heic ? "HEIC ✓" : "HEIC")
                            .font(.system(size:11,weight:.semibold))
                            .frame(minWidth:43,minHeight:35)
                            .background(camera.format == .heic
                                ? Color.accentColor.opacity(0.5)
                                : Color.white.opacity(0.13),
                                in:RoundedRectangle(cornerRadius:8))
                    }
                    .disabled(controlsBlocked || !camera.heicAvailable)
                }
                .padding(.horizontal,16)
                HStack {
                    Spacer()
                    Button {camera.capture()} label: {
                        Circle().strokeBorder(.white,lineWidth:5)
                            .background(Circle().fill(camera.capturing
                                ? .gray : .white).padding(7))
                            .frame(width:74,height:74)
                    }
                    .disabled(controlsBlocked ||
                              (camera.format == .raw && !camera.rawAvailable))
                    .accessibilityLabel(camera.format == .raw
                                        ? "拍摄真实 Bayer RAW DNG" : "拍摄照片")
                    Spacer()
                }
                if camera.format == .raw {
                    Text(savedRAWCount == 0
                        ? "连续拍摄：每张完整 DNG 和缩略图会存入本机 RAW 素材库；拍摄结束点击左上角关闭。"
                        : "本次已保存 \(savedRAWCount) 张 RAW · 可继续拍摄，退出后从素材库选片冲印")
                        .font(.caption2)
                        .foregroundColor(.white)
                        .multilineTextAlignment(.center)
                        .lineLimit(3)
                }
                Text(camera.bracketActive ? (camera.notice ?? "正在执行包围曝光…") :
                     camera.adjusting ? "正在应用硬件参数…" :
                     camera.capturing ? "正在写入照片…" :
                     (camera.ready && camera.format == .raw && !camera.rawAvailable)
                     ? "该镜头不支持 Bayer RAW；请换支持 RAW 的镜头，或主动选择 JPEG"
                     : camera.ready
                       ? (camera.format == .raw
                          ? "RAW 默认保存完整 DNG；画幅裁切仅作用于伴随 JPEG"
                          : "JPEG/HEIC 使用所选画幅输出")
                       : "正在启动相机…")
                    .font(.caption2)
                    .foregroundColor(.secondary)
                    .lineLimit(2)
                if !camera.bracketActive,let notice=camera.notice {
                    Text(notice).font(.caption2).foregroundColor(.yellow).lineLimit(2)
                }
            }
            .foregroundColor(.white)
            .padding(.vertical,12)
        }
        .onAppear {
            camera.onCapture={ photo in
                if let error=onCapture(photo) {
                    camera.errorMessage="照片归档失败："+error
                    return false
                } else if photo.rawDNG != nil {
                    savedRAWCount+=1
                }
                return true
            }
            camera.start()
            if showLevel {level.start()}
        }
        .onDisappear {level.stop();camera.stop()}
        .onChange(of:showLevel) {enabled in if enabled {level.start()} else {level.stop()}}
        .onChange(of:camera.selectedLens) {_ in clearAnalysisToggles();panel=nil}
        .onChange(of:camera.adjusting) {busy in
            if !busy && !camera.analysisEnabled {clearAnalysisToggles()}
        }
        .alert("原生相机提示",isPresented:Binding(
            get:{camera.errorMessage != nil},
            set:{if !$0 {camera.errorMessage=nil}}
        )) {
            Button("确定",role:.cancel){camera.errorMessage=nil}
        } message: {
            Text(camera.errorMessage ?? "")
        }
    }
}
