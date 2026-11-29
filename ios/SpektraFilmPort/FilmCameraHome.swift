import Foundation
import SwiftUI
import UIKit
import ImageIO

/// Durable previews with a recipe pointing to the original managed RAW.
enum FilmPrintStore {
    struct Recipe:Codable {
        let rawName:String
        let filmID:String
        let paperID:String
        let presetVersion:Int
        var adjustments:Build126Recipe? = nil
        var cropCoordinates:[Int]? = nil

        func crop() throws -> Build141RAWPreCrop.Selection? {
            guard let c=cropCoordinates else {return nil}
            guard c.count==6 else {throw Build134LocalRAWStorage.Failure.invalid("成片裁切配方无效")}
            let result=Build141RAWPreCrop.Selection(sourceWidth:c[0],sourceHeight:c[1],x:c[2],y:c[3],width:c[4],height:c[5])
            try result.validate()
            return result
        }
    }
    struct Entry:Identifiable {
        let url:URL
        let date:Date
        let recipe:Recipe?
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
    private static func metadata(_ url:URL)->URL {
        url.deletingPathExtension().appendingPathExtension("json")
    }

    static func archive(_ temporary:URL,recipe:Recipe) throws -> Entry {
        guard Build98ExportTemporaryFiles.isOwnedExport(temporary),
              ["jpg","jpeg"].contains(temporary.pathExtension.lowercased()),
              let values=try? temporary.resourceValues(forKeys:[.isRegularFileKey,.isSymbolicLinkKey,.fileSizeKey]),
              values.isRegularFile == true,values.isSymbolicLink != true,
              (values.fileSize ?? 0)>0 else {
            throw Build134LocalRAWStorage.Failure.invalid("未生成有效 JPEG 成片")
        }
        let target=try directory().appendingPathComponent(UUID().uuidString+".jpg")
        // Write recipe first so a crash cannot leave a low-res JPEG mistaken
        // for a legacy full-resolution print.
        try JSONEncoder().encode(recipe).write(to:metadata(target),options:.atomic)
        do {try FileManager.default.moveItem(at:temporary,to:target)}
        catch {
            try? FileManager.default.removeItem(at:metadata(target))
            throw error
        }
        return Entry(url:target,date:Date(),recipe:recipe)
    }

    static func list() throws -> [Entry] {
        let keys:Set<URLResourceKey>=[.isRegularFileKey,.isSymbolicLinkKey,.creationDateKey,.contentModificationDateKey]
        let files=try FileManager.default.contentsOfDirectory(at:directory(),includingPropertiesForKeys:Array(keys),options:[.skipsHiddenFiles])
        return try files.compactMap { url -> Entry? in
            guard url.pathExtension.lowercased()=="jpg",
                  UUID(uuidString:url.deletingPathExtension().lastPathComponent) != nil,
                  let v=try? url.resourceValues(forKeys:keys),
                  v.isRegularFile == true,v.isSymbolicLink != true else {return nil}
            let sidecar=metadata(url)
            let recipe:Recipe?
            if FileManager.default.fileExists(atPath:sidecar.path) {
                // Corrupt preview metadata must never authorize export of
                // the low-resolution JPEG as an original-size photograph.
                recipe=try JSONDecoder().decode(Recipe.self,from:Data(contentsOf:sidecar))
            } else {recipe=nil}
            return Entry(url:url,date:v.creationDate ?? v.contentModificationDate ?? .distantPast,recipe:recipe)
        }.sorted { $0.date > $1.date }
    }

    static func delete(_ entry:Entry) throws {
        guard try list().contains(where:{$0.url.standardizedFileURL == entry.url.standardizedFileURL}) else {
            throw Build134LocalRAWStorage.Failure.invalid("成片不存在或不属于 App")
        }
        try FileManager.default.removeItem(at:entry.url)
        let sidecar=metadata(entry.url)
        if FileManager.default.fileExists(atPath:sidecar.path) {
            try FileManager.default.removeItem(at:sidecar)
        }
    }

    static func fullExport(_ entry:Entry,adjusted:OriginalSourcePhysicalImage.Parameters?=nil) throws -> URL {
        guard let recipe=entry.recipe,recipe.presetVersion==1 else {
            throw Build134LocalRAWStorage.Failure.invalid("当前成片没有可用的完整冲印配方")
        }
        guard let original=try Build134LocalRAWStorage.list().first(where:{$0.url.lastPathComponent == recipe.rawName}) else {
            throw Build134LocalRAWStorage.Failure.invalid("原始底片已删除，无法完整冲印；预览仍然保留")
        }
        guard (recipe.adjustments == nil) == (adjusted == nil) else {
            throw Build134LocalRAWStorage.Failure.invalid("缺少完整编辑配方，拒绝导出未调整的版本")
        }
        return try FilmDarkroomEngine.develop(original.url,filmID:recipe.filmID,targetPaper:recipe.paperID,quick:false,adjusted:adjusted,crop:try recipe.crop())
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

struct FilmPrintImage: View {
    let url:URL
    let maxPixelSize:Int
    var animateReveal=false
    var onRevealFinished:(() -> Void)?=nil
    @State private var revealProgress=0.0
    @State private var image:UIImage?
    var body:some View {
        Group {
            if let image {
                Image(uiImage:image).resizable().scaledToFit()
                    .blur(radius:animateReveal ? 22*(1-revealProgress) : 0)
                    .opacity(animateReveal ? 0.08+0.92*revealProgress : 1)
                    .contrast(animateReveal ? 0.65+0.35*revealProgress : 1)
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
            guard !Task.isCancelled else {return}
            revealProgress=0
            image=loaded
            if animateReveal {
                do {
                    try await Task.sleep(nanoseconds:150_000_000)
                    withAnimation(.easeInOut(duration:2.5)) {revealProgress=1}
                    try await Task.sleep(nanoseconds:2_500_000_000)
                    onRevealFinished?()
                } catch {}
            }
        }
    }
}

/// Deliberate visual development AFTER the actual quick optical job returns.
/// The effect is display-only, never baked into the saved preview or RAW.
struct FilmDevelopReveal:View {
    let entry:FilmPrintStore.Entry
    @State private var revealed=false
    var body:some View {
        ZStack {
            LinearGradient(colors:[Color(red:0.22,green:0.035,blue:0.035),Color.black],startPoint:.top,endPoint:.bottom).ignoresSafeArea()
            VStack(spacing:18) {
                Image(systemName:"film").font(.system(size:23)).foregroundColor(Color(red:0.86,green:0.73,blue:0.48))
                Text("DEVELOPING").font(.system(size:11,weight:.semibold,design:.monospaced)).tracking(3).foregroundColor(.white.opacity(0.65))
                if let image=FilmPrintStore.preview(entry.url,maxPixelSize:1600) {
                    Image(uiImage:image).resizable().scaledToFit()
                        .blur(radius:revealed ? 0 : 22)
                        .opacity(revealed ? 1 : 0.08)
                        .contrast(revealed ? 1 : 0.65)
                        .padding(8)
                        .background(Color.white.opacity(0.12))
                        .padding(24)
                }
                Text("显影中 · 影像逐渐浮现").font(.caption).foregroundColor(.white.opacity(0.65))
            }
        }
        .onAppear {
            withAnimation(.easeInOut(duration:2.5)) {revealed=true}
        }
        .accessibilityLabel("显影中")
    }
}

struct FilmPrintDetail: View {
    let entry:FilmPrintStore.Entry
    @ObservedObject var model:PhotoEditorModel
    var batchEntries:[FilmPrintStore.Entry] = []
    var archiveBrowsing=false
    var startsImmersive=false
    var developing=false
    var revealingID:String?=nil
    var onRevealFinished:((String)->Void)?=nil
    var onReturn:(() -> Void)?=nil
    @State private var revealedID:String?
    var onArchiveChanged: (() -> Void)? = nil
    @State private var immersive=false
    @State private var didInitializeViewer=false
    @State private var editingEntry:FilmPrintStore.Entry?
    @State private var editedEntries:[String:FilmPrintStore.Entry]=[:]
    @State private var previousFilm:String?
    @State private var previousPaper:String?
    @State private var resultIndex=0
    private var activeEntry:FilmPrintStore.Entry {
        let original=batchEntries.indices.contains(resultIndex) ? batchEntries[resultIndex] : entry
        return editedEntries[original.id] ?? original
    }
    @Environment(\.dismiss) private var dismiss
    @State private var saving=false
    @State private var message:String?
    private let gold=Color(red:0.86,green:0.73,blue:0.48)

    private func startReveal(_ id:String) {
        if let index=batchEntries.firstIndex(where:{$0.id==id}) {resultIndex=index}

    }

    var body:some View {
        NavigationStack {
            VStack(spacing:16) {
                if !immersive { HStack {
                    Text(developing ? "DEVELOPING" : (archiveBrowsing || batchEntries.isEmpty ? "PRINT ARCHIVE" : "DEVELOPED")).font(.system(size:11,weight:.semibold,design:.monospaced)).tracking(3).foregroundColor(gold)
                    Spacer()
                    Text(activeEntry.recipe == nil ? "原尺寸成片" : "快速冲印预览").font(.caption2).foregroundColor(.secondary)
                }.padding(.top,12) }
                Spacer(minLength:0)
                TabView(selection:$resultIndex) {
                    ForEach((batchEntries.isEmpty ? [entry] : batchEntries).indices,id:\.self) { index in
                        let item=(batchEntries.isEmpty ? [entry] : batchEntries)[index]
                        FilmPrintImage(url:(editedEntries[item.id] ?? item).url,maxPixelSize:1600,animateReveal:revealingID==item.id,onRevealFinished:{onRevealFinished?(item.id)})
                            .frame(maxWidth:.infinity,maxHeight:.infinity)
                            .contentShape(Rectangle())
                            .onTapGesture {if !saving && !model.busy {immersive.toggle()}}
                            .tag(index)
                    }
                }
                .tabViewStyle(.page(indexDisplayMode:.never))
                .frame(maxWidth:.infinity,maxHeight:.infinity)
                .allowsHitTesting(!saving && !model.busy)
                .padding(immersive ? 0 : 6)
                .background(Color.black)
                Spacer(minLength:0)
                if !immersive {
                VStack(spacing:12) {
                if batchEntries.count > 1 || onReturn != nil {
                    HStack {
                        Button {resultIndex -= 1} label: {Image(systemName:"chevron.left").frame(width:44,height:44)}
                            .disabled(saving || model.busy || resultIndex==0)
                        Spacer()
                        Text("\(resultIndex+1) / \(batchEntries.count)").font(.caption.monospacedDigit())
                        Spacer()
                        Button {resultIndex += 1} label: {Image(systemName:"chevron.right").frame(width:44,height:44)}
                            .disabled(saving || model.busy || resultIndex+1>=batchEntries.count)
                    }.foregroundColor(gold)
                }
                if activeEntry.recipe != nil {
                    Text("保存时从原始 RAW 重新执行全像素精细冲印").font(.caption).foregroundColor(.secondary).multilineTextAlignment(.center)
                }
                Text(developing ? "显影中 · 影像逐渐浮现" : (saving ? "正在原尺寸完整冲印…" : "显影完成"))
                    .font(.caption).foregroundColor(.secondary)
                Button(saving ? "完整冲印中…" : "保存到系统相册") {
                    guard !saving,!model.busy else {return}
                    let exportEntry=activeEntry
                    saving=true
                    model.busy=true
                    Task { @MainActor in
                        defer {saving=false;model.busy=false}
                        do {
                            if exportEntry.recipe != nil {
                                let adjusted=try exportEntry.recipe?.adjustments.map {try PhotoEditorModel.filmPrintParameters($0)}
                                let file=try await Task.detached(priority:.userInitiated) {
                                    try FilmPrintStore.fullExport(exportEntry,adjusted:adjusted)
                                }.value
                                defer {_ = Build98ExportTemporaryFiles.removeAfterUse(file)}
                                try await PhotoLibrarySaver.saveJPEG(at:file)
                            } else {
                                // Older Build162.1 prints already used original-size optics.
                                try await PhotoLibrarySaver.saveJPEG(at:exportEntry.url)
                            }
                            message="完整成片已保存到系统相册"
                        } catch {message=error.localizedDescription}
                    }
                }
                .buttonStyle(.borderedProminent)
                .tint(gold)
                .foregroundColor(.black)
                .disabled(saving || model.busy)
                HStack {
                    Button {
                        previousFilm=UserDefaults.standard.string(forKey:"compactFilmStock")
                        previousPaper=UserDefaults.standard.string(forKey:"compactPaperStock")
                        editingEntry=activeEntry
                    } label: {Label("编辑",systemImage:"slider.horizontal.3")}
                    .disabled(saving || model.busy || activeEntry.recipe == nil)
                    Spacer()
                    Button {immersive=true} label: {Label("沉浸浏览",systemImage:"arrow.up.left.and.arrow.down.right")}
                    .disabled(saving || model.busy)
                }.buttonStyle(.bordered)
                if !archiveBrowsing && !batchEntries.isEmpty {
                    Button("更换胶卷 / 底片，再次冲印") {if let onReturn {onReturn()} else {dismiss()}}
                        .buttonStyle(.bordered)
                        .disabled(saving || model.busy)
                }
                }.opacity(developing ? 0 : 1).allowsHitTesting(!developing)
                .animation(.easeInOut(duration:0.35),value:developing)
                }
            }.padding(.bottom,immersive ? 0 : 16)
            .padding(.horizontal,immersive ? 0 : 16)
            .frame(maxWidth:.infinity,maxHeight:.infinity)
            .background(LinearGradient(colors:[onReturn != nil ? Color(red:0.22,green:0.035,blue:0.035) : Color.black,Color.black],startPoint:.top,endPoint:.bottom).ignoresSafeArea())
            .tint(gold)
            .preferredColorScheme(.dark)
            .navigationTitle(archiveBrowsing || batchEntries.isEmpty ? "成片" : "显影完成")
            .toolbar(immersive ? .hidden : .visible,for:.navigationBar)
            .statusBarHidden(immersive)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement:.navigationBarTrailing) {
                    Button(archiveBrowsing || batchEntries.isEmpty ? "完成" : "返回冲印房") {if let onReturn {onReturn()} else {dismiss()}}.disabled(saving || model.busy)
                }
            }
            .onAppear {
                if !didInitializeViewer {
                    resultIndex=batchEntries.firstIndex(where:{$0.id==entry.id}) ?? 0
                    immersive=startsImmersive
                    didInitializeViewer=true
                    if let revealingID {startReveal(revealingID)}
                }
            }
            .onChange(of:revealingID) { id in
                if let id {startReveal(id)}
            }
            .interactiveDismissDisabled(saving || developing)
            .fullScreenCover(item:$editingEntry,onDismiss:{
                if let previousFilm {UserDefaults.standard.set(previousFilm,forKey:"compactFilmStock")}
                else {UserDefaults.standard.removeObject(forKey:"compactFilmStock")}
                if let previousPaper {UserDefaults.standard.set(previousPaper,forKey:"compactPaperStock")}
                else {UserDefaults.standard.removeObject(forKey:"compactPaperStock")}
                onArchiveChanged?()
            }) { original in
                ContentView(filmEditEntry:original,onFilmEditSaved:{ updated in
                    let base=batchEntries.indices.contains(resultIndex) ? batchEntries[resultIndex] : entry
                    editedEntries[base.id]=updated
                    onArchiveChanged?()
                })
            }
            .alert("提示",isPresented:Binding(get:{message != nil},set:{if !$0 {message=nil}})) {
                Button("确定",role:.cancel) {message=nil}
            } message: {Text(message ?? "")}
        }
    }
}
