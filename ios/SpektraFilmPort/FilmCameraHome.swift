import Foundation
import SwiftUI
import UIKit
import ImageIO

/// The film-mode root is separate from the professional editor.
struct FilmCameraHome: View {
    let busy:Bool
    let onCapture:()->Void
    let onDarkroom:()->Void
    let onSettings:()->Void

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            VStack(spacing:24) {
                HStack {
                    Spacer()
                    Button(action:onSettings) {
                        Image(systemName:"gearshape").font(.system(size:22))
                            .frame(width:48,height:48)
                    }
                    .accessibilityLabel("设置")
                    .disabled(busy)
                }
                Spacer()
                Text("SPEKTRAFILM")
                    .font(.system(size:15,weight:.medium,design:.monospaced))
                    .tracking(4)
                    .foregroundColor(.white.opacity(0.65))
                Button(action:onCapture) {
                    VStack(spacing:14) {
                        Image(systemName:"viewfinder")
                            .font(.system(size:62,weight:.ultraLight))
                        Text("拍摄").font(.system(size:18,weight:.medium))
                    }
                    .frame(maxWidth:.infinity,minHeight:184)
                    .background(Color.white.opacity(0.08),in:RoundedRectangle(cornerRadius:12))
                }
                Button(action:onDarkroom) {
                    HStack(spacing:12) {
                        Image(systemName:"film")
                        Text("暗房")
                    }
                    .font(.system(size:17,weight:.medium))
                    .frame(maxWidth:.infinity,minHeight:64)
                    .background(Color.white.opacity(0.08),in:RoundedRectangle(cornerRadius:12))
                }
                Spacer()
            }
            .buttonStyle(.plain)
            .foregroundColor(.white)
            .padding(.horizontal,30)
            .padding(.vertical,12)
            .disabled(busy)
        }
    }
}

/// Durable, full-resolution rendered JPEGs, separate from RAW and temporary
/// exports. Move the exact bytes rather than decoding and re-encoding.
enum FilmPrintStore {
    struct Entry: Identifiable {
        let url:URL
        let date:Date
        var id:String {url.lastPathComponent}
    }

    private static func directory() throws -> URL {
        guard let support=FileManager.default.urls(for:.applicationSupportDirectory,in:.userDomainMask).first else {
            throw Build134LocalRAWStorage.Failure.invalid("无法找到成片存储目录")
        }
        let folder=support.appendingPathComponent("SpektraFilm Developed Prints",isDirectory:true)
        try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
        return folder
    }

    static func archive(_ temporary:URL) throws -> URL {
        guard Build98ExportTemporaryFiles.isOwnedExport(temporary),
              ["jpg","jpeg"].contains(temporary.pathExtension.lowercased()),
              let values=try? temporary.resourceValues(forKeys:[.isRegularFileKey,.isSymbolicLinkKey,.fileSizeKey]),
              values.isRegularFile == true,values.isSymbolicLink != true,
              (values.fileSize ?? 0)>0 else {
            throw Build134LocalRAWStorage.Failure.invalid("未生成有效 JPEG 成片")
        }
        let target=try directory().appendingPathComponent(UUID().uuidString+".jpg")
        try FileManager.default.moveItem(at:temporary,to:target)
        return target
    }

    static func list() throws -> [Entry] {
        let keys:Set<URLResourceKey>=[.isRegularFileKey,.isSymbolicLinkKey,.creationDateKey,.contentModificationDateKey]
        let files=try FileManager.default.contentsOfDirectory(at:directory(),includingPropertiesForKeys:Array(keys),options:[.skipsHiddenFiles])
        return files.compactMap { url in
            guard url.pathExtension.lowercased()=="jpg",
                  UUID(uuidString:url.deletingPathExtension().lastPathComponent) != nil,
                  let v=try? url.resourceValues(forKeys:keys),
                  v.isRegularFile == true,v.isSymbolicLink != true else {return nil}
            return Entry(url:url,date:v.creationDate ?? v.contentModificationDate ?? .distantPast)
        }.sorted { $0.date > $1.date }
    }

    static func preview(_ url:URL,maxPixelSize:Int) -> UIImage? {
        guard let src=CGImageSourceCreateWithURL(url as CFURL,[kCGImageSourceShouldCache:false] as CFDictionary),
              let image=CGImageSourceCreateThumbnailAtIndex(src,0,[
                kCGImageSourceCreateThumbnailFromImageAlways:true,
                kCGImageSourceCreateThumbnailWithTransform:true,
                kCGImageSourceThumbnailMaxPixelSize:maxPixelSize,
                kCGImageSourceShouldCacheImmediately:true
              ] as CFDictionary) else {return nil}
        return UIImage(cgImage:image)
    }
}

/// Display-only bounded thumbnails; Photos export uses the full stored file.
struct FilmPrintImage: View {
    let url:URL
    let maxPixelSize:Int
    @State private var image:UIImage?
    var body:some View {
        Group {
            if let image {
                Image(uiImage:image).resizable().scaledToFit()
            } else {
                Rectangle().fill(Color.secondary.opacity(0.10))
                    .aspectRatio(3.0/4.0,contentMode:.fit)
                    .overlay(Image(systemName:"photo").foregroundColor(.secondary))
            }
        }
        .task(id:url) {
            image=nil
            let loaded=await Task.detached(priority:.utility) {
                FilmPrintStore.preview(url,maxPixelSize:maxPixelSize)
            }.value
            if !Task.isCancelled {image=loaded}
        }
    }
}

struct FilmPrintDetail: View {
    let entry:FilmPrintStore.Entry
    @Environment(\.dismiss) private var dismiss
    @State private var saving=false
    @State private var message:String?

    var body:some View {
        NavigationStack {
            VStack(spacing:16) {
                Spacer(minLength:0)
                FilmPrintImage(url:entry.url,maxPixelSize:1600)
                    .frame(maxWidth:.infinity,maxHeight:.infinity)
                Spacer(minLength:0)
                Button(saving ? "保存中…" : "保存到系统相册") {
                    guard !saving else {return}
                    saving=true
                    Task { @MainActor in
                        defer {saving=false}
                        do {
                            try await PhotoLibrarySaver.saveJPEG(at:entry.url)
                            message="已保存到系统相册"
                        } catch {message=error.localizedDescription}
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(saving)
                .padding(.bottom,16)
            }
            .padding(.horizontal,12)
            .navigationTitle("成片")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement:.navigationBarTrailing) {
                    Button("完成") {dismiss()}.disabled(saving)
                }
            }
            .interactiveDismissDisabled(saving)
            .alert("提示",isPresented:Binding(get:{message != nil},set:{if !$0 {message=nil}})) {
                Button("确定",role:.cancel) {message=nil}
            } message: {Text(message ?? "")}
        }
    }
}
