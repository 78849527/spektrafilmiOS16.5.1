import Foundation
import SwiftUI
import UIKit
import ImageIO
import UniformTypeIdentifiers

/// Build134: only files created by SpektraFilm are eligible for in-app removal.
/// Imported originals held by a Files provider or Photos are never enumerated.
enum Build134LocalRAWStorage {
    enum Failure: LocalizedError {
        case invalid(String)
        var errorDescription: String? {
            if case .invalid(let message) = self { return message }
            return nil
        }
    }
    struct Entry: Identifiable {
        let url: URL
        let bytes: Int64
        let updated: Date?
        let cameraCapture: Bool
        var id: String { url.standardizedFileURL.path }
    }
    private static func documents() throws -> URL {
        guard let url=FileManager.default.urls(
            for:.documentDirectory,in:.userDomainMask).first else {
            throw Failure.invalid("无法找到本机 App 文档目录")
        }
        return url.standardizedFileURL
    }
    private static func accepted(_ url:URL,documents root:URL)->Bool? {
        let file=url.standardizedFileURL
        let parent=file.deletingLastPathComponent()
        let camera=root.appendingPathComponent("SpektraFilm RAW").standardizedFileURL
        let imported=root.appendingPathComponent("SpektraFilm RAW Imports").standardizedFileURL
        let name=file.deletingPathExtension().lastPathComponent
        let ext=file.pathExtension.lowercased()
        if parent == camera,ext == "dng",name.hasPrefix("SF-RAW-"),
           UUID(uuidString:String(name.dropFirst(7))) != nil {
            return true
        }
        // Build79 imports are uniquely named UUID.<actual RAW kind>.
        // No freeform filenames, nested paths or external locations.
        if parent == imported,UUID(uuidString:name) != nil,
           ["dng","raf","arw","nef","cr2","cr3","orf","rw2"].contains(ext) {
            return false
        }
        return nil
    }
    static func list() throws -> [Entry] {
        let fm=FileManager.default
        let root=try documents()
        var entries=[Entry]()
        for dir in ["SpektraFilm RAW","SpektraFilm RAW Imports"] {
            let folder=root.appendingPathComponent(dir,isDirectory:true)
            guard fm.fileExists(atPath:folder.path) else {continue}
            let urls=try fm.contentsOfDirectory(
                at:folder,includingPropertiesForKeys:[
                    .isRegularFileKey,.isSymbolicLinkKey,
                    .fileSizeKey,.contentModificationDateKey
                ],options:[.skipsHiddenFiles]
            )
            for url in urls {
                guard let kind=accepted(url,documents:root) else {continue}
                let values=try url.resourceValues(forKeys:[
                    .isRegularFileKey,.isSymbolicLinkKey,
                    .fileSizeKey,.contentModificationDateKey
                ])
                guard values.isRegularFile == true,
                      values.isSymbolicLink != true else {continue}
                entries.append(Entry(
                    url:url,bytes:Int64(values.fileSize ?? 0),
                    updated:values.contentModificationDate,
                    cameraCapture:kind
                ))
            }
        }
        return entries.sorted {
            ($0.updated ?? .distantPast) > ($1.updated ?? .distantPast)
        }
    }

    /// The DNG is authoritative. The small JPEG is a catalog-only thumbnail,
    /// NEVER an input to either Apple RAW or Float64 source rendering.
    private static func previewDirectory() throws -> URL {
        guard let support=FileManager.default.urls(
            for:.applicationSupportDirectory,in:.userDomainMask
        ).first else {
            throw Failure.invalid("无法找到 App 缩略图目录")
        }
        let folder=support.appendingPathComponent(
            "SpektraFilm RAW Thumbnails",isDirectory:true
        )
        try FileManager.default.createDirectory(
            at:folder,withIntermediateDirectories:true
        )
        return folder
    }

    private static func thumbnailURL(for raw:URL) throws -> URL {
        try previewDirectory().appendingPathComponent(
            raw.lastPathComponent+".upright-v2.jpg"
        )
    }

    private static func makeSmallJPEG(_ companion:Data) -> Data? {
        guard let source=CGImageSourceCreateWithData(
            companion as CFData,[kCGImageSourceShouldCache:false] as CFDictionary
        ),let thumb=CGImageSourceCreateThumbnailAtIndex(
            source,0,[
                kCGImageSourceCreateThumbnailFromImageAlways:true,
                kCGImageSourceCreateThumbnailWithTransform:true,
                kCGImageSourceThumbnailMaxPixelSize:320,
                kCGImageSourceShouldCacheImmediately:true
            ] as CFDictionary
        ) else { return nil }
        let data=NSMutableData()
        guard let writer=CGImageDestinationCreateWithData(
            data,UTType.jpeg.identifier as CFString,1,nil
        ) else {return nil}
        CGImageDestinationAddImage(
            writer,thumb,[
                kCGImageDestinationLossyCompressionQuality:0.78
            ] as CFDictionary
        )
        return CGImageDestinationFinalize(writer) ? data as Data : nil
    }

    /// Capture once, return its retained DNG URL. A thumbnail failure must
    /// not discard the RAW or silently replace it with the companion JPEG.
    static func archiveCameraRAW(
        raw:Data,companion:Data
    ) throws -> URL {
        guard !raw.isEmpty else {
            throw Failure.invalid("拍摄未返回 DNG 原始数据")
        }
        let folder=try documents().appendingPathComponent(
            "SpektraFilm RAW",isDirectory:true
        )
        try FileManager.default.createDirectory(
            at:folder,withIntermediateDirectories:true
        )
        let target=folder.appendingPathComponent(
            "SF-RAW-"+UUID().uuidString+".dng"
        )
        try raw.write(to:target,options:.atomic)
        // DNG keeps its bytes and metadata. Thumbnail is derived only from
        // the already-returned companion JPEG and is capped at 320px.
        if let bytes=makeSmallJPEG(companion),
           let thumb=try? thumbnailURL(for:target) {
            try? bytes.write(to:thumb,options:.atomic)
        }
        return target
    }

    static func isManaged(_ url:URL) -> Bool {
        guard let root=try? documents(),
              accepted(url,documents:root) != nil,
              let attributes=try? url.resourceValues(
                forKeys:[.isRegularFileKey,.isSymbolicLinkKey]
              ) else {return false}
        return attributes.isRegularFile == true &&
               attributes.isSymbolicLink != true
    }

    /// Legacy thumbnails were encoded without the original EXIF orientation.
    /// Repair ONLY their 320px JPEG pixels; never decode or edit source RAW.
    private static func orientLegacyThumbnail(_ data:Data,rawURL:URL)->Data {
        guard let source=CGImageSourceCreateWithURL(
            rawURL as CFURL,[kCGImageSourceShouldCache:false] as CFDictionary
        ),let props=CGImageSourceCopyPropertiesAtIndex(source,0,nil)
            as NSDictionary?,
          let exif=props[kCGImagePropertyOrientation] as? NSNumber,
          let image=UIImage(data:data),let cg=image.cgImage else {
            return data
        }
        let orientation:UIImage.Orientation
        switch exif.intValue {
        case 2: orientation = .upMirrored
        case 3: orientation = .down
        case 4: orientation = .downMirrored
        case 5: orientation = .leftMirrored
        case 6: orientation = .right
        case 7: orientation = .rightMirrored
        case 8: orientation = .left
        default: return data
        }
        let turns = [5,6,7,8].contains(exif.intValue)
        let size=turns
            ? CGSize(width:CGFloat(cg.height),height:CGFloat(cg.width))
            : CGSize(width:CGFloat(cg.width),height:CGFloat(cg.height))
        let upright=UIImage(cgImage:cg,scale:1,orientation:orientation)
        return UIGraphicsImageRenderer(size:size).image { _ in
            upright.draw(in:CGRect(origin:.zero,size:size))
        }.jpegData(compressionQuality:0.82) ?? data
    }

    /// Catalog-only embedded preview fallback for older DNG/RAF captures.
    /// Never create a thumbnail by demosaicing a full-size sensor RAW.
    static func thumbnailData(for url:URL) -> Data? {
        guard isManaged(url) else {return nil}
        if let preview=try? thumbnailURL(for:url),
           let data=try? Data(contentsOf:preview),
           !data.isEmpty {
            return data
        }
        let legacy=try? previewDirectory().appendingPathComponent(
            url.lastPathComponent+".jpg"
        )
        if let legacy, let bytes=try? Data(contentsOf:legacy),
           !bytes.isEmpty {
            let corrected=orientLegacyThumbnail(bytes,rawURL:url)
            if let target=try? thumbnailURL(for:url) {
                try? corrected.write(to:target,options:.atomic)
            }
            return corrected
        }
        guard let source=CGImageSourceCreateWithURL(
            url as CFURL,[kCGImageSourceShouldCache:false] as CFDictionary
        ),let image=CGImageSourceCreateThumbnailAtIndex(
            source,0,[
                kCGImageSourceCreateThumbnailFromImageIfAbsent:false,
                kCGImageSourceCreateThumbnailWithTransform:true,
                kCGImageSourceThumbnailMaxPixelSize:320,
                kCGImageSourceShouldCacheImmediately:false
            ] as CFDictionary
        ) else {return nil}
        let output=NSMutableData()
        guard let dest=CGImageDestinationCreateWithData(
            output,UTType.jpeg.identifier as CFString,1,nil
        ) else {return nil}
        CGImageDestinationAddImage(dest,image,nil)
        guard CGImageDestinationFinalize(dest) else {return nil}
        let bytes=output as Data
        if let target=try? thumbnailURL(for:url) {
            try? bytes.write(to:target,options:.atomic)
        }
        return bytes
    }
    static func delete(_ url: URL) throws {
        let root=try documents()
        guard accepted(url,documents:root) != nil else {
            throw Failure.invalid("拒绝删除 App 管理范围之外的原始文件")
        }
        let target=url.standardizedFileURL
        // Revalidate immediately before unlink: no folders, symbolic links
        // or renamed arbitrary files, and no deletion by guessed paths.
        guard try list().contains(where:{$0.url.standardizedFileURL == target}) else {
            throw Failure.invalid("文件已移动或不属于 App 保存的 RAW 列表")
        }
        try FileManager.default.removeItem(at:target)
        if let preview=try? thumbnailURL(for:target) {
            try? FileManager.default.removeItem(at:preview)
        }
        if let old=try? previewDirectory().appendingPathComponent(
            target.lastPathComponent+".jpg"
        ) {
            try? FileManager.default.removeItem(at:old)
        }
    }
}

/// Async, capped preview for catalog use. An unavailable embedded thumbnail
/// is represented by an icon, not a full-size RAW decode or JPEG optical input.
private struct Build134RAWThumbnail: View {
    let item: Build134LocalRAWStorage.Entry
    var negative:Bool=false
    @State private var image:UIImage?

    private var actualAspectRatio:CGFloat {
        guard let image else {return 4.0/3.0}
        let width=image.size.width
        let height=image.size.height
        guard width>0,height>0 else {return 4.0/3.0}
        switch image.imageOrientation {
        case .left,.right,.leftMirrored,.rightMirrored:
            return height/width
        default:
            return width/height
        }
    }

    var body:some View {
        ZStack {
            RoundedRectangle(cornerRadius:9).fill(Color.secondary.opacity(0.09))
            if let image {
                Image(uiImage:image)
                    .resizable()
                    .modifier(FilmNegativePreview(enabled:negative))
                    .scaledToFill()
                    .frame(maxWidth:.infinity,maxHeight:.infinity)
                    .clipped()
                    .cornerRadius(9)
            } else {
                VStack(spacing:5) {
                    Image(systemName:"photo.on.rectangle.angled")
                        .font(.system(size:27))
                    Text("RAW")
                        .font(.caption2)
                }
                .foregroundColor(.secondary)
            }
        }
        .aspectRatio(actualAspectRatio,contentMode:.fit)
        .task(id:item.id) {
            image=nil
            let url=item.url
            let bytes=await Task.detached(priority:.utility) {
                Build134LocalRAWStorage.thumbnailData(for:url)
            }.value
            image=bytes.flatMap { UIImage(data:$0) }
        }
        .accessibilityLabel(item.cameraCapture
            ? "相机 RAW 缩略图" : "导入 RAW 缩略图")
    }
}

/// Display-only approximate orange-mask negative, never an optical input.
private struct FilmNegativePreview: ViewModifier {
    let enabled:Bool
    @ViewBuilder func body(content:Content) -> some View {
        if enabled {
            content.colorInvert().colorMultiply(Color(red:1,green:0.64,blue:0.38))
        } else {
            content
        }
    }
}

struct Build134LocalRAWManagerView: View {
    @ObservedObject var model: PhotoEditorModel
    var filmMode:Bool=false
    @Environment(\.dismiss) private var dismiss
    @State private var saved=[Build134LocalRAWStorage.Entry]()
    @State private var selected:Build134LocalRAWStorage.Entry?
    @State private var failure:String?
    @State private var filmLedger=FilmCameraLedger.load()
    private let columns=[
        GridItem(.flexible(),spacing:10),
        GridItem(.flexible(),spacing:10)
    ]

    private func reload() {
        do {
            saved=try Build134LocalRAWStorage.list()
            filmLedger=FilmCameraLedger.load()
            failure=nil
        } catch {
            failure=error.localizedDescription
        }
    }

    private func openForProcessing(_ item:Build134LocalRAWStorage.Entry) {
        guard !model.busy else {return}
        guard Build134LocalRAWStorage.isManaged(item.url) else {
            failure="RAW 原片已移动或删除，无法打开"
            reload()
            return
        }
        model.openSavedRAWFromLibrary(item.url)
        dismiss()
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment:.leading,spacing:14) {
                    if !filmMode {
                    Text("先连续拍摄，再从这里选 RAW 冲印。缩略图只用于浏览；冲印仍读取完整 DNG／RAF 原片。")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                    Text("本机 RAW · \(saved.count) 张")
                        .font(.subheadline.weight(.semibold))
                    }
                    if let failure {
                        Text("操作失败："+failure)
                            .font(.footnote)
                            .foregroundColor(.red)
                    }
                    if saved.isEmpty {
                        Text("暂无本机 RAW。相机选择 RAW DNG，拍摄后会自动保存在这里。")
                            .font(.footnote)
                            .foregroundColor(.secondary)
                            .padding(.vertical,24)
                    }
                    LazyVGrid(columns:columns,spacing:12) {
                        ForEach(saved) { item in
                            VStack(alignment:.leading,spacing:6) {
                                Button {openForProcessing(item)} label: {
                                    VStack(alignment:.leading,spacing:5) {
                                        Build134RAWThumbnail(item:item,negative:filmMode || filmLedger.roll(for:item.url) != nil)
                                        if !filmMode {
                                        Text(item.cameraCapture ? "相机 DNG" : "导入 RAW")
                                            .font(.caption.weight(.semibold))
                                            .foregroundColor(.primary)
                                        Text(item.url.lastPathComponent)
                                            .font(.system(size:10,design:.monospaced))
                                            .lineLimit(1)
                                            .foregroundColor(.secondary)
                                        }
                                    }
                                }
                                .buttonStyle(.plain)
                                .disabled(model.busy)
                                if !filmMode {
                                HStack(spacing:3) {
                                    Text(ByteCountFormatter.string(
                                        fromByteCount:item.bytes,countStyle:.file
                                    ))
                                    .lineLimit(1)
                                    Spacer(minLength:2)
                                    if model.isCurrentSavedRAW(item.url) {
                                        Image(systemName:"checkmark.circle.fill")
                                            .accessibilityLabel("当前编辑中")
                                    }
                                    Button(role:.destructive) {
                                        selected=item
                                    } label: {
                                        Image(systemName:"trash")
                                            .frame(width:30,height:32)
                                    }
                                    .buttonStyle(.borderless)
                                    .disabled(model.busy)
                                    .accessibilityLabel("删除本机文件 "+item.url.lastPathComponent)
                                }
                                .font(.caption2)
                                .foregroundColor(.secondary)
                                }
                            }
                            .padding(8)
                            .background(
                                RoundedRectangle(cornerRadius:12)
                                    .fill(Color.secondary.opacity(0.05))
                            )
                        }
                    }
                }
                .padding(12)
            }
            .navigationTitle(filmMode ? "暗房" : "本机 RAW 素材库")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement:.navigationBarLeading) {
                    if !filmMode { Button("刷新") {reload()} }
                }
                ToolbarItem(placement:.navigationBarTrailing) {
                    Button("完成") {dismiss()}
                }
            }
            .onAppear(perform:reload)
            .alert(item:$selected) { item in
                Alert(
                    title:Text("确认永久删除 RAW？"),
                    message:Text(
                        item.url.lastPathComponent +
                        (model.isCurrentSavedRAW(item.url)
                          ? "\n当前冲印正在使用此原片，删除后将退出本次编辑。"
                          : "") +
                        "\n此操作不可撤销。只有 App 内的保存副本会删除。"
                    ),
                    primaryButton:.destructive(Text("删除本机 RAW")) {
                        do {
                            guard !model.busy else {
                                throw Build134LocalRAWStorage.Failure.invalid(
                                    "正在冲印，禁止删除所需 RAW"
                                )
                            }
                            try Build134LocalRAWStorage.delete(item.url)
                            model.didDeleteSavedRAW(item.url)
                            reload()
                        } catch {
                            failure=error.localizedDescription
                        }
                    },
                    secondaryButton:.cancel(Text("取消"))
                )
            }
        }
    }
}


/// Minimal darkroom: no editor settings, no preview rendering, no global
/// stock mutations. Each frame is submitted to the existing RAW engine once.
struct FilmDarkroomView: View {
    @ObservedObject var model: PhotoEditorModel
    @Environment(\.dismiss) private var dismiss
    @AppStorage("FilmCamera.darkroomStock") private var filmID = "kodak_portra_400"
    @AppStorage("FilmCamera.darkroomPaper") private var chosenPaper = "auto"
    private let gold=Color(red:0.86,green:0.73,blue:0.48)
    private let panel=Color(red:0.13,green:0.10,blue:0.10)
    @State private var entries:[Build134LocalRAWStorage.Entry] = []
    @State private var ledger=FilmCameraLedger.load()
    @State private var rollFilter="all"
    @State private var selected:Set<String> = []
    @State private var running=false
    @State private var progress=""
    @State private var failures:[String] = []
    @State private var prints:[FilmPrintStore.Entry] = []
    @State private var showPrints=false
    @State private var managingPrints=false
    @State private var selectedPrints:Set<String> = []
    private struct PrintPresentation:Identifiable {
        let entry:FilmPrintStore.Entry
        let batch:[FilmPrintStore.Entry]
        var archiveBrowsing=false
        var immersive=false
        var id:String {entry.id}
    }
    @State private var viewingPrint:PrintPresentation?
    @State private var revealing:FilmPrintStore.Entry?
    @State private var developedBatch:[FilmPrintStore.Entry]=[]
    @State private var finishedRevealID:String?
    @State private var deletion:Deletion?
    private enum Deletion:Identifiable {
        case raw([Build134LocalRAWStorage.Entry])
        case print([FilmPrintStore.Entry])
        var id:String {
            switch self {
            case .raw(let items):return "raw-"+items.map(\.id).joined(separator:",")
            case .print(let items):return "print-"+items.map(\.id).joined(separator:",")
            }
        }
    }

    private var films:[MeasuredStock] {
        GeneratedMeasuredProfiles.entries.filter {
            $0.medium == "film" && $0.stage == "filming" &&
            SpectralPhysics.supportedFilmIDs.contains($0.id)
        }
    }
    private var visibleEntries:[Build134LocalRAWStorage.Entry] {
        if rollFilter=="all" {return entries}
        if rollFilter=="unassigned" {return entries.filter{ledger.roll(for:$0.url)==nil}}
        return entries.filter {ledger.roll(for:$0.url)?.id.uuidString==rollFilter}
    }
    private func reloadPrints() {
        do {
            prints=try FilmPrintStore.list()
            selectedPrints.formIntersection(Set(prints.map(\.id)))
            if prints.isEmpty {managingPrints=false}
        }
        catch {failures.append(error.localizedDescription)}
    }
    private func reload() {
        do {
            entries=try Build134LocalRAWStorage.list().filter {
                ["dng","raf"].contains($0.url.pathExtension.lowercased())
            }
            ledger=FilmCameraLedger.load()
            selected.formIntersection(Set(entries.map(\.id)))
            if rollFilter != "all" && rollFilter != "unassigned" &&
                !ledger.rolls.contains(where:{$0.id.uuidString==rollFilter}) {rollFilter="all"}
        } catch {failures.append(error.localizedDescription)}
        reloadPrints()
    }

    var body:some View {
        NavigationStack {
            VStack(spacing:12) {
                HStack {
                    VStack(alignment:.leading,spacing:4) {
                        Text("DARKROOM").font(.system(size:11,weight:.semibold,design:.monospaced)).tracking(3).foregroundColor(gold)
                        Text(showPrints ? "成片档案" : "选择底片").font(.title2.weight(.semibold))
                    }
                    Spacer()
                    Text(showPrints ? "\(prints.count) 张成片" : "\(entries.count) 张 RAW")
                        .font(.caption.monospacedDigit()).foregroundColor(gold)
                }.padding(.horizontal,16).padding(.top,10)
                Picker("暗房",selection:$showPrints) {
                    Text("底片").tag(false)
                    Text("成片").tag(true)
                }
                .pickerStyle(.segmented)
                .padding(.horizontal,12)
                .disabled(running || model.busy)
                if showPrints {printGrid} else {negativeGrid}
                // Selection never leaks into the negatives tab.
                Color.clear.frame(height:0).onChange(of:showPrints) { _ in
                    managingPrints=false
                    selectedPrints.removeAll()
                }
                if !progress.isEmpty {
                    HStack(spacing:8) {
                        if running {ProgressView().tint(gold)}
                        Text(progress).font(.caption).foregroundColor(gold)
                    }.padding(8)
                }
                if !failures.isEmpty {
                    ScrollView {
                        Text(failures.joined(separator:"\n"))
                            .font(.caption).foregroundColor(.red)
                    }.frame(maxHeight:100)
                }
            }
            .padding(.bottom,12)
            .frame(maxWidth:.infinity,maxHeight:.infinity)
            .background(LinearGradient(colors:[Color(red:0.15,green:0.035,blue:0.035),Color.black,Color.black],startPoint:.top,endPoint:.bottom).ignoresSafeArea())
            .tint(gold)
            .navigationTitle("冲印房")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(Color.black,for:.navigationBar)
            .toolbarBackground(.visible,for:.navigationBar)
            .toolbar {
                ToolbarItem(placement:.navigationBarTrailing) {
                    Button("完成") {dismiss()}.disabled(running || model.busy)
                }
            }
            .preferredColorScheme(.dark)
            .interactiveDismissDisabled(running || model.busy)
            .fullScreenCover(item:$viewingPrint,onDismiss:{reloadPrints()}) { print in
                FilmPrintDetail(entry:print.entry,model:model,batchEntries:print.batch,archiveBrowsing:print.archiveBrowsing,startsImmersive:print.immersive,onArchiveChanged:{reloadPrints()})
            }
            .overlay {
                if let first=developedBatch.first {
                    FilmPrintDetail(entry:first,model:model,batchEntries:developedBatch,
                        developing:running,revealingID:revealing?.id,onRevealFinished:{id in finishedRevealID=id},onReturn:{
                            developedBatch=[]
                            revealing=nil
                            reloadPrints()
                        },onArchiveChanged:{reloadPrints()})
                    .frame(maxWidth:.infinity,maxHeight:.infinity)
                    .background(Color.black)
                    .zIndex(1)
                }
            }
            .alert(item:$deletion) { target in
                switch target {
                case .raw(let items):
                    return Alert(title:Text("删除 \(items.count) 张原始底片？"),
                        message:Text("永久删除 App 内 RAW；关联快速成片仍可查看，但无法再完整冲印。"),
                        primaryButton:.destructive(Text("删除")) {remove(target)},
                        secondaryButton:.cancel())
                case .print(let items):
                    return Alert(title:Text("删除 \(items.count) 张成片？"),
                        message:Text("仅删除 App 内成片及其配方，原始底片和系统相册不受影响。"),
                        primaryButton:.destructive(Text("删除")) {remove(target)},
                        secondaryButton:.cancel())
                }
            }
            .onAppear {
                reload()
                if !films.contains(where:{$0.id==filmID}),let first=films.first {filmID=first.id}
                if chosenPaper != "auto" && !SpectralPhysics.supportedPaperIDs.contains(chosenPaper) {chosenPaper="auto"}
            }
        }
    }

    private var printGrid:some View {
        VStack(spacing:8) {
            HStack {
                if managingPrints {
                    Button(selectedPrints.count == prints.count && !prints.isEmpty ? "取消全选" : "全选") {
                        if selectedPrints.count == prints.count {selectedPrints.removeAll()}
                        else {selectedPrints=Set(prints.map(\.id))}
                    }.disabled(prints.isEmpty)
                    Spacer()
                    Text("已选 \(selectedPrints.count) 张").font(.caption).foregroundColor(gold)
                    Spacer()
                    Button("取消") {
                        managingPrints=false
                        selectedPrints.removeAll()
                    }
                } else {
                    Button {if let first=prints.first {viewingPrint=PrintPresentation(entry:first,batch:prints,archiveBrowsing:true,immersive:true)}} label: {Label("浏览",systemImage:"rectangle.on.rectangle")}
                        .disabled(prints.isEmpty)
                    Spacer()
                    Button("批量管理") {
                        selectedPrints.removeAll()
                        managingPrints=true
                    }.disabled(prints.isEmpty)
                }
            }.font(.subheadline).padding(.horizontal,16)
                .disabled(running || model.busy)
            ScrollView {
                if prints.isEmpty {
                    Text("暂无成片").font(.caption).foregroundColor(.secondary).padding(.top,40)
                }
                LazyVGrid(columns:[GridItem(.flexible()),GridItem(.flexible())],spacing:12) {
                    ForEach(prints) { print in
                        VStack(spacing:4) {
                            Button {
                                if managingPrints {
                                    if selectedPrints.contains(print.id) {selectedPrints.remove(print.id)}
                                    else {selectedPrints.insert(print.id)}
                                } else {
                                    viewingPrint=PrintPresentation(entry:print,batch:prints,archiveBrowsing:true)
                                }
                            } label: {
                                FilmPrintImage(url:print.url,maxPixelSize:320)
                                    .frame(maxWidth:.infinity)
                                    .clipShape(RoundedRectangle(cornerRadius:4))
                                    .padding(5)
                                    .background(Color.white.opacity(0.08),in:RoundedRectangle(cornerRadius:8))
                                    .overlay(RoundedRectangle(cornerRadius:8).strokeBorder(selectedPrints.contains(print.id) ? gold : Color.clear,lineWidth:2))
                                    .overlay(alignment:.topTrailing) {
                                        if managingPrints {
                                            Image(systemName:selectedPrints.contains(print.id) ? "checkmark.circle.fill" : "circle")
                                                .foregroundColor(gold)
                                                .padding(6)
                                                .background(Color.black.opacity(0.65),in:Circle())
                                                .padding(5)
                                        }
                                    }
                            }
                            .buttonStyle(.plain)
                            .disabled(running || model.busy)
                            .accessibilityLabel(managingPrints ? (selectedPrints.contains(print.id) ? "已选成片" : "选择成片") : "查看成片")
                            if !managingPrints {
                                Button(role:.destructive) {deletion = .print([print])} label: {
                                    Image(systemName:"trash").font(.caption).padding(8)
                                }
                                .disabled(running || model.busy)
                                .accessibilityLabel("删除成片")
                            }
                        }
                    }
                }.padding(12)
            }
            if managingPrints {
                Button(role:.destructive) {
                    let targets=prints.filter {selectedPrints.contains($0.id)}
                    if !targets.isEmpty {deletion = .print(targets)}
                } label: {
                    Label("删除 \(selectedPrints.count) 张成片",systemImage:"trash")
                        .frame(maxWidth:.infinity).padding(.vertical,5)
                }
                .buttonStyle(.borderedProminent)
                .tint(.red)
                .disabled(running || model.busy || selectedPrints.isEmpty)
                .padding(.horizontal,16)
            }
        }
    }

    private var negativeGrid:some View {
        VStack(spacing:8) {
            HStack {
                Picker("胶卷",selection:$rollFilter) {
                    Text("全部底片").tag("all")
                    ForEach(ledger.rolls) { roll in Text(roll.title).tag(roll.id.uuidString) }
                    Text("未分卷").tag("unassigned")
                }
                .onChange(of:rollFilter) {_ in selected.removeAll()}
                Spacer()
                Button(selected.count == visibleEntries.count && !visibleEntries.isEmpty ? "取消全选" : "全选") {
                    if selected.count == visibleEntries.count {selected.removeAll()}
                    else {selected=Set(visibleEntries.map(\.id))}
                }.font(.caption).disabled(visibleEntries.isEmpty)
                Menu {
                    Button("新建胶卷") {
                        do {try ledger.rewind();rollFilter=ledger.current.id.uuidString}
                        catch {failures.append(error.localizedDescription)}
                    }
                    Button("删除当前胶卷底片",role:.destructive) {
                        deletion = .raw(visibleEntries)
                    }
                    .disabled(rollFilter=="all" || rollFilter=="unassigned" || visibleEntries.isEmpty)
                } label: {Image(systemName:"ellipsis.circle").padding(8)}
            }
            .padding(.horizontal,12)
            .disabled(running || model.busy)
            ScrollView {
                if visibleEntries.isEmpty {Text("暂无底片").font(.caption).padding(.top,24)}
                LazyVGrid(columns:[GridItem(.flexible()),GridItem(.flexible())],spacing:12) {
                    ForEach(visibleEntries) { entry in
                        Button {
                            if selected.contains(entry.id) {selected.remove(entry.id)}
                            else {selected.insert(entry.id)}
                        } label: {
                            Build134RAWThumbnail(item:entry,negative:true)
                                .padding(6)
                                .background(panel,in:RoundedRectangle(cornerRadius:8))
                                .overlay(RoundedRectangle(cornerRadius:8).strokeBorder(selected.contains(entry.id) ? gold : Color.white.opacity(0.10),lineWidth:selected.contains(entry.id) ? 2 : 1))
                                .overlay(alignment:.topTrailing) {
                                    if selected.contains(entry.id) {
                                        Image(systemName:"checkmark.circle.fill")
                                            .foregroundColor(gold)
                                            .padding(6)
                                            .background(Color.black.opacity(0.65),in:Circle())
                                            .padding(5)
                                    }
                                }
                        }
                        .buttonStyle(.plain)
                        .disabled(running || model.busy)
                        .accessibilityLabel(selected.contains(entry.id) ? "已选底片" : "选择底片")
                    }
                }.padding(12)
            }
            VStack(spacing:8) {
                HStack {
                    Label("胶卷",systemImage:"film").font(.caption).foregroundColor(.secondary)
                    Spacer()
                    Picker("胶片型号",selection:$filmID) {
                        ForEach(films) { stock in Text(stock.name).tag(stock.id) }
                    }.labelsHidden()
                }
                Divider()
                HStack {
                    Label("相纸",systemImage:"photo").font(.caption).foregroundColor(.secondary)
                    Spacer()
                    Picker("相纸",selection:$chosenPaper) {
                        Text("胶卷默认").tag("auto")
                        ForEach(SpectralPhysics.supportedPaperIDs.sorted(),id:\.self) { id in
                            Text(GeneratedMeasuredProfiles.entries.first(where:{$0.id==id})?.name ?? id).tag(id)
                        }
                    }.labelsHidden()
                }
            }.padding(12).background(panel,in:RoundedRectangle(cornerRadius:12))
            .padding(.horizontal,16)
            .disabled(running || model.busy)
            HStack {
                Button(role:.destructive) {
                    deletion = .raw(visibleEntries.filter{selected.contains($0.id)})
                } label: {Label("删除",systemImage:"trash")}
                .disabled(running || model.busy || selected.isEmpty)
                Spacer()
                Button {developSelected()} label: {
                    VStack(spacing:3) {
                        Text(running ? "冲印中…" : "快速冲印 · \(selected.count) 张").font(.subheadline.weight(.semibold))
                        Text("精细算法 · 预览尺寸").font(.caption2)
                    }.frame(maxWidth:.infinity).padding(.vertical,4)
                }
                    .buttonStyle(.borderedProminent)
                    .foregroundColor(.black)
                    .disabled(running || model.busy || selected.isEmpty ||
                              !films.contains(where:{$0.id==filmID}))
            }.padding(.horizontal,16)
        }
    }

    private func remove(_ target:Deletion) {
        guard !running,!model.busy else {return}
        failures=[]
        switch target {
        case .raw(let items):
            for item in items {
                do {
                    try Build134LocalRAWStorage.delete(item.url)
                    model.didDeleteSavedRAW(item.url)
                    try ledger.forget(item.url)
                } catch {failures.append(error.localizedDescription)}
            }
        case .print(let items):
            var removed=0
            for entry in items {
                do {
                    try FilmPrintStore.delete(entry)
                    selectedPrints.remove(entry.id)
                    removed+=1
                } catch {failures.append("成片 "+entry.id+"："+error.localizedDescription)}
            }
            progress="已删除 \(removed) / \(items.count) 张成片"
            if failures.isEmpty {
                managingPrints=false
                selectedPrints.removeAll()
            }
        }
        reload()
    }

    private func developSelected() {
        guard !running,!model.busy,
              let stock=films.first(where:{$0.id==filmID}) else {return}
        let jobs=visibleEntries.filter {selected.contains($0.id)}
        guard !jobs.isEmpty else {return}
        let paperID=SpectralPhysics.supportedPaperIDs.contains(chosenPaper) ? chosenPaper : (stock.targetPrint.flatMap {
            SpectralPhysics.supportedPaperIDs.contains($0) ? $0 : nil
        } ?? "kodak_portra_endura")
        developedBatch=[]
        running=true
        model.busy=true
        failures=[]
        Task { @MainActor in
            defer {running=false;model.busy=false;revealing=nil}
            var completed=0
            var results:[FilmPrintStore.Entry]=[]
            for (index,entry) in jobs.enumerated() {
                progress="快速精细冲印 \(index+1) / \(jobs.count)"
                do {
                    let url=entry.url
                    let recipe=FilmPrintStore.Recipe(rawName:url.lastPathComponent,
                        filmID:stock.id,paperID:paperID,presetVersion:1)
                    let print=try await Task.detached(priority:.userInitiated) {
                        let file=try FilmDarkroomEngine.develop(url,filmID:stock.id,targetPaper:paperID,quick:true)
                        defer {_ = Build98ExportTemporaryFiles.removeAfterUse(file)}
                        return try FilmPrintStore.archive(file,recipe:recipe)
                    }.value
                    completed+=1
                    results.append(print)
                    reloadPrints()
                    finishedRevealID=nil
                    revealing=print
                    developedBatch=results
                    // Wait for the actual image animation, not the decode start.
                    for _ in 0..<300 {
                        if finishedRevealID==print.id {break}
                        try? await Task.sleep(nanoseconds:100_000_000)
                    }
                    revealing=nil
                } catch {
                    failures.append("第 \(index+1) 张："+error.localizedDescription)
                }
            }
            progress="已冲印 \(completed) / \(jobs.count) 张"
            if !results.isEmpty {
                // Keep the original selection and film/paper settings for another print.
                // Release the job lock before presenting the result and enabling export.
                revealing=nil
                running=false
                model.busy=false
                // Keep inline viewer mounted.
            }
        }
    }
}
