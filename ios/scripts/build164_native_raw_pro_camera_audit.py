#!/usr/bin/env python3
"""Native camera acquisition/preview contracts, not device or optical parity evidence."""
from hashlib import sha256
from pathlib import Path

root = Path(__file__).resolve().parents[2]
camera = (root / "ios/SpektraFilmPort/NextLevelCamera.swift").read_text()
project = (root / "ios/project.yml").read_text()

def section(start, end):
    a = camera.index(start)
    return camera[a:camera.index(end, a)].strip()

# The prior successful Build163 native delegate, crash breadcrumb, and
# RAW+JPEG setting construction are unchanged byte-for-byte.
frozen = [
    ("private enum NativeRAWCaptureTrace {", "private final class NativePhotoCaptureDelegate:",
     "62b2a72c085388b9a957c5a9e456d2c4f4cd34a476dac1563e379181a7ee91bb"),
    ("private final class NativePhotoCaptureDelegate:", "/// Capture-device readings",
     "44f15dbc01d29ddf8b0136aeece488db2a766935835cee6182e40dd068261ba4"),
    ("            let codec:AVVideoCodecType=", "            let processor=NativePhotoCaptureDelegate(",
     "0040b2645dcbf8757006eb48b7fc6ba89eedc0edf0b69b3733a5b7e10278de11"),
]
for start, end, expected in frozen:
    assert sha256(section(start,end).encode()).hexdigest() == expected, start
print("PASS unchanged Build163 native DNG delegate, settings and crash breadcrumb")

controls=section("private func changeDevice(", "    /// Optional preview-only video output.")
for token in (
    "d.lockForConfiguration()", "d.unlockForConfiguration()", "group.notify(queue:self.sessionQueue)",
    "d.setExposureModeCustom(duration:duration,iso:iso)", "r.minISO...r.maxISO",
    "CMTimeCompare(duration,d.activeFormat.minExposureDuration)",
    "d.setExposureTargetBias(ev)", "d.setFocusModeLocked(lensPosition:focus)",
    "d.deviceWhiteBalanceGains(for:", "d.setWhiteBalanceModeLocked(with:gains)",
    "d.focusPointOfInterest=point", "d.exposurePointOfInterest=point",
    "d.exposureMode != .custom", "d.focusMode != .locked",
    "self.controlRequest==request", "self.ready=false", "self.bracketActive=false",
    "JSONEncoder().encode(NativeCameraMemory(readings))", "JSONDecoder().decode(NativeCameraMemory.self",
    "SF.NativeCamera.settings.", "saved.exposureMode != AVCaptureDevice.ExposureMode.locked.rawValue",
):
    assert token in controls, token
assert "captureDevicePointConverted(fromLayerPoint:point)" in camera
assert "guard active,ready,!capturing,!adjusting else" in camera
assert "guard !capturing,!adjusting,!bracketActive,availableLenses.contains(lens)" in camera
print("PASS hardware control calls, capability bounds, completion interlock, per-lens memory")

preview=section("private final class NativePreviewAnalyzer:", "private final class NativeCameraLevel:")
for token in ("CVPixelBufferGetBaseAddressOfPlane(buffer,0)", "now-last>=0.20",
              "128.0/Double(max(w,h))", "CVPixelBufferUnlockBaseAddress",
              "result.bins", "result.zebra", "result.peaking"):
    assert token in preview, token
for prohibited in ("DNG", "rawDNG", "PhotoProcessor", "CIRAWFilter", "fileDataRepresentation"):
    assert prohibited not in preview, prohibited
attachment=section("func setPreviewAnalysis(", "    /// A three-shot bracket")
for token in ("canAddOutput(self.analysisOutput)", "alwaysDiscardsLateVideoFrames=true",
              "Set(before).isSubset(of:Set(after))", "device.activeFormat !== beforeFormat",
              "self.removePreviewOutput()", "self.ready=false"):
    assert token in attachment, token
assert "@Published private(set) var analysisEnabled=false" in camera
assert "MotionUsageDescription:" in project
print("PASS strictly optional bounded preview luma analysis; RAW capability/active format guards")

bracket=section("func startBracket()", "    func capture()")
for token in ("base.seconds*0.5,base.seconds,base.seconds*2",
              "exposures.allSatisfy", "format == .raw,rawAvailable",
              "base.exposureMode != .locked", "bracketRemaining.removeFirst()",
              "try Self.customExposure", "if ok {self.capture()}",
              "base.seconds", "base.iso"):
    assert token in bracket, token
assert "let saved=self.onCapture?(photo) ?? false" in camera
assert "if saved {self.advanceBracket()} else {self.finishBracket(success:false)}" in camera
assert "SFNativeCaptureSafety.startPhotoOutput(" in camera
assert "savedRAWCount+=1" in camera
print("PASS sequential three-shot RAW bracket; next exposure only after successful archive")

for token in ("NativeCameraControlPanel(camera:camera", "camera.setManualExposure",
              "camera.setManualFocus", "camera.setManualWB", "camera.setEV",
              "camera.lockExposure()", "camera.lockFocus()", "camera.lockWB()",
              "camera.resetControls()", "camera.rememberControls()", "camera.recallControls()",
              "camera.startBracket()", "NativePreviewGrid()", "NativePreviewHistogram(bins:bins)",
              "level.start()", "camera.metrics?.zebra", "camera.metrics?.peaking"):
    assert token in camera, token
print("PASS camera feature UI routes are connected")
print("NOT CERTIFIED: iOS16.5.1 real lens settings, RAW EXIF, preview alignment, bracket capture, energy and device stability")
