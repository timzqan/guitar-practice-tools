// main.swift — 曲谱阅读器
// PDF / 图片打开、缩放、仅增强墨迹、可持久化的护眼底色、可隐藏工具栏

import SwiftUI
import AppKit
import PDFKit
import Combine
import UniformTypeIdentifiers

// MARK: - 颜色持久化

extension NSColor {
    var hexString: String {
        let c = usingColorSpace(.sRGB) ?? NSColor.black
        return String(format: "%02X%02X%02X",
                      Int(c.redComponent * 255),
                      Int(c.greenComponent * 255),
                      Int(c.blueComponent * 255))
    }

    static func fromHex(_ hex: String) -> NSColor? {
        guard hex.count == 6, let v = Int(hex, radix: 16) else { return nil }
        return NSColor(calibratedRed: CGFloat((v >> 16) & 0xFF) / 255,
                       green: CGFloat((v >> 8) & 0xFF) / 255,
                       blue: CGFloat(v & 0xFF) / 255,
                       alpha: 1)
    }
}

struct ScrollRequest {
    let id: Int
    let points: CGFloat   // 正数向下滚动
    var dx: CGFloat = 0   // 横向微调（非 0 时不再自动居中）
}

enum PageMode: Hashable {
    case continuous
    case single
}

// MARK: - 模型

final class ReaderModel: ObservableObject {
    static let shared = ReaderModel()

    @Published var pages: [NSImage?] = []
    @Published var pageSizes: [CGSize] = []
    @Published var fileName: String = "未打开曲谱"
    @Published var zoom: Double = 1.0
    @Published var contrast: Double = 1.6
    @Published var background: NSColor
    @Published var slotColors: [NSColor]
    @Published var activeSlot: Int = 0
    @Published var message: String?
    @Published var showToolbar: Bool = true
    @Published var viewportWidth: CGFloat = 900
    @Published var fitMode: Bool = false
    @Published var pageMode: PageMode = .continuous
    @Published var currentPage: Int = 0
    @Published var docGeneration: Int = 0
    @Published var scrollRequest: ScrollRequest?
    @Published var centerToken: Int = 0
    @Published var recentFiles: [URL] = []
    @Published var autoScroll: Int = 0
    @Published var autoScrollPaused: Bool = false
    @Published var invert: Bool = true
    @Published var scrollStep: Double = 17.0 / 24.0
    @Published var showContrastPopover: Bool = false
    @Published var showColorPopover: Bool = false
    @Published var viewportHeight: CGFloat = 600
    private var scrollSeq = 0
    private var autoTimer: Timer?
    private var lastAutoLevel: Int = 2
    private let recentKey = "recentDocs"
    @Published var restoreFraction: Double?

    private var currentURL: URL?
    private var lastSavedFraction: Double = -1
    private var lastFraction: Double = 0
    private var lastURL: URL?

    private var raw: [CGImage] = []
    private var generation = 0
    private var pending: DispatchWorkItem?

    private let slotsKey = "slotColors"
    private let backgroundKey = "lastBackground"
    private let contrastKey = "lastContrast"

    static let defaults: [NSColor] = [
        NSColor(calibratedRed: 0.78, green: 0.93, blue: 0.80, alpha: 1),   // 护眼绿
        NSColor(calibratedRed: 0.96, green: 0.93, blue: 0.84, alpha: 1),   // 米黄
        NSColor(calibratedRed: 0.90, green: 0.90, blue: 0.90, alpha: 1),   // 浅灰
        NSColor(calibratedRed: 0.87, green: 0.92, blue: 0.97, alpha: 1),   // 淡蓝
    ]

    init() {
        var slots = ReaderModel.defaults
        if let saved = UserDefaults.standard.stringArray(forKey: slotsKey), saved.count == 4 {
            for (i, hex) in saved.enumerated() {
                if let c = NSColor.fromHex(hex) { slots[i] = c }
            }
        }
        slotColors = slots
        if let hex = UserDefaults.standard.string(forKey: backgroundKey),
           let c = NSColor.fromHex(hex) {
            background = c
        } else {
            background = slots[0]
        }
        let paths = UserDefaults.standard.stringArray(forKey: recentKey) ?? []
        recentFiles = paths.map { URL(fileURLWithPath: $0) }
            .filter { FileManager.default.fileExists(atPath: $0.path) }

        if UserDefaults.standard.object(forKey: contrastKey) != nil {
            contrast = UserDefaults.standard.double(forKey: contrastKey)
        }
    }

    var textColor: NSColor { NSColor(calibratedWhite: 0.10, alpha: 1) }

    var visiblePages: [NSImage?] {
        if pageMode == .single {
            guard !pages.isEmpty else { return [] }
            let idx = min(max(0, currentPage), pages.count - 1)
            return [pages[idx]]
        }
        return pages
    }

    var visibleSizes: [CGSize] {
        if pageMode == .single {
            guard !pageSizes.isEmpty else { return [] }
            let idx = min(max(0, currentPage), pageSizes.count - 1)
            return [pageSizes[idx]]
        }
        return pageSizes
    }

    func setPageMode(_ mode: PageMode) {
        if mode != .continuous { stopAutoScroll() }
        if mode == .single, !pages.isEmpty {
            let n = pages.count
            if n > 1 {
                currentPage = min(n - 1, max(0, Int((lastFraction * Double(n - 1)).rounded())))
            }
        }
        if mode == .continuous, !pages.isEmpty, pages.count > 1 {
            restoreFraction = Double(currentPage) / Double(pages.count - 1)
        }
        pageMode = mode
        savePageIndex()
    }

    /// 微调：每次按键移动少量像素（连按/长按会逐步累积）
    func nudge(dx: CGFloat, dy: CGFloat) {
        scrollSeq += 1
        scrollRequest = ScrollRequest(id: scrollSeq, points: dy, dx: dx)
    }

    func scrollHalfViewport(_ direction: CGFloat) {
        scrollSeq += 1
        scrollRequest = ScrollRequest(id: scrollSeq, points: direction * viewportHeight * CGFloat(scrollStep))
    }

    // MARK: 自动滚屏

    func setAutoScroll(_ level: Int) {
        autoTimer?.invalidate()
        autoTimer = nil
        autoScroll = max(0, min(3, level))
        autoScrollPaused = false
        guard autoScroll > 0 else { return }
        lastAutoLevel = autoScroll

        let rate: CGFloat = [0, 20, 30, 45][autoScroll]   // 每秒滚动点数
        let timer = Timer(timeInterval: 0.05, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.scrollSeq += 1
            self.scrollRequest = ScrollRequest(id: self.scrollSeq, points: rate * 0.05)
        }
        RunLoop.main.add(timer, forMode: .common)
        autoTimer = timer
    }

    func stopAutoScroll() {
        autoTimer?.invalidate()
        autoTimer = nil
        autoScroll = 0
        autoScrollPaused = false
    }

    func pauseAutoScroll() {
        autoTimer?.invalidate()
        autoTimer = nil
        autoScroll = 0
        autoScrollPaused = true
    }

    func resumeAutoScroll() {
        setAutoScroll(lastAutoLevel)
    }

    func toggleAutoScrollPause() {
        if autoScroll > 0 {
            pauseAutoScroll()
        } else if autoScrollPaused {
            resumeAutoScroll()
        }
    }

    var autoScrollActive: Bool { autoScroll > 0 }

    func nextPage() {
        guard pageMode == .single, currentPage + 1 < pages.count else { return }
        currentPage += 1
        centerToken += 1
        savePageIndex()
    }

    func prevPage() {
        guard pageMode == .single, currentPage > 0 else { return }
        currentPage -= 1
        centerToken += 1
        savePageIndex()
    }

    private func pageKey(_ url: URL) -> String { "page." + url.path }

    private func savePageIndex() {
        guard let url = lastURL else { return }
        UserDefaults.standard.set(currentPage, forKey: pageKey(url))
    }

    private func savedPageIndex() -> Int {
        guard let url = lastURL else { return 0 }
        return UserDefaults.standard.integer(forKey: pageKey(url))
    }

    // MARK: 底色槽位

    func setSlot(_ index: Int, color: NSColor) {
        guard index >= 0, index < slotColors.count else { return }
        activeSlot = index
        slotColors[index] = color
        UserDefaults.standard.set(slotColors.map { $0.hexString }, forKey: slotsKey)
        background = color
        UserDefaults.standard.set(color.hexString, forKey: backgroundKey)
        reprocess()
    }

    func applySlot(_ index: Int) {
        guard index >= 0, index < slotColors.count else { return }
        activeSlot = index
        background = slotColors[index]
        UserDefaults.standard.set(background.hexString, forKey: backgroundKey)
        reprocess()
    }

    func setInvert(_ value: Bool) {
        invert = value
        reprocess()
    }

    func setContrast(_ value: Double) {
        contrast = value
        UserDefaults.standard.set(value, forKey: contrastKey)
        reprocess(debounce: true)
    }

    // MARK: 打开

    func chooseFile() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.allowedContentTypes = [.pdf, .image]
        panel.prompt = "打开"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        open(url: url)
    }

    private func rememberRecent(_ url: URL) {
        var paths = (UserDefaults.standard.stringArray(forKey: recentKey) ?? [])
            .filter { $0 != url.path }
        paths.insert(url.path, at: 0)
        if paths.count > 10 { paths = Array(paths.prefix(10)) }
        UserDefaults.standard.set(paths, forKey: recentKey)
        recentFiles = paths.map { URL(fileURLWithPath: $0) }
    }

    func open(url: URL) {
        rememberRecent(url)
        currentURL = url
        lastURL = url
        lastSavedFraction = -1
        currentPage = savedPageIndex()
        fileName = url.lastPathComponent
        message = nil
        // 关掉上一个文件：立即释放已解码的位图，降低内存占用
        raw.removeAll()
        pages.removeAll()
        pageSizes.removeAll()
        docGeneration += 1

        let ext = url.pathExtension.lowercased()
        if ext == "pdf" {
            renderPDF(url)
        } else if let img = NSImage(contentsOf: url),
                  let cg = img.cgImage(forProposedRect: nil, context: nil, hints: nil) {
            raw = [cg]
            restoreFraction = savedFraction()
            reprocess()
        } else {
            message = "无法读取该文件"
        }
    }

    private func renderPDF(_ url: URL) {
        guard let doc = PDFDocument(url: url), doc.pageCount > 0 else {
            message = "无法读取该 PDF"
            return
        }
        message = "加载中…"

        let scale: CGFloat = 2.0
        let contrast = self.contrast
        let bg = self.background
        let fg = self.textColor
        let invert = self.invert
        let gen = docGeneration
        let restore = pageMode == .continuous ? savedFraction() : nil
        let shouldFit = fitMode

        // 1) 先用页面尺寸搭好整本文档（很快），立即定位到上次位置
        var sizes: [CGSize] = []
        for k in 0..<doc.pageCount {
            guard let p = doc.page(at: k) else { continue }
            let b = p.bounds(for: .mediaBox)
            sizes.append(CGSize(width: b.width * scale, height: b.height * scale))
        }
        guard !sizes.isEmpty else {
            message = "PDF 没有可显示的页面"
            return
        }

        self.pageSizes = sizes
        self.pages = Array(repeating: nil, count: sizes.count)
        self.message = nil
        if shouldFit {
            self.applyFit()
        } else {
            self.zoom = 1.30
        }
        if let r = restore { self.restoreFraction = r }
        self.centerToken += 1

        // 2) 后台逐页渲染并填充
        let pageCount = sizes.count
        // 若恢复了阅读位置，优先渲染该位置附近的页面
        var order = Array(0..<pageCount)
        if let r = restore {
            let target = min(pageCount - 1, max(0, Int((r * Double(pageCount - 1)).rounded())))
            var seq: [Int] = []
            var lo = target
            var hi = target
            while seq.count < pageCount {
                if hi < pageCount { seq.append(hi); hi += 1 }
                if lo > 0 { lo -= 1; seq.append(lo) }
            }
            order = seq
        }

        DispatchQueue.global(qos: .userInitiated).async {
            var rawSoFar: [CGImage] = []
            var output: [NSImage?] = Array(repeating: nil, count: pageCount)

            for (n, i) in order.enumerated() {
                autoreleasepool {
                    guard let page = doc.page(at: i) else { return }
                    let box = page.bounds(for: .mediaBox)
                    let w = max(1, Int(box.width * scale))
                    let h = max(1, Int(box.height * scale))
                    guard let ctx = CGContext(data: nil, width: w, height: h,
                                              bitsPerComponent: 8, bytesPerRow: 0,
                                              space: CGColorSpaceCreateDeviceRGB(),
                                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
                    ctx.setFillColor(NSColor.white.cgColor)
                    ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
                    ctx.scaleBy(x: scale, y: scale)
                    page.draw(with: .mediaBox, to: ctx)
                    guard let cg = ctx.makeImage() else { return }
                    rawSoFar.append(cg)
                    output[i] = ReaderModel.render(cg, contrast: contrast, bg: bg, fg: fg, invert: invert)
                }

                if n == 0 || (n + 1) % 2 == 0 || n == pageCount - 1 {
                    let rawSnap = rawSoFar
                    let outSnap = output
                    DispatchQueue.main.async {
                        guard self.docGeneration == gen else { return }
                        self.raw = rawSnap
                        self.pages = outSnap
                    }
                }
            }
        }
    }


    // MARK: 渲染

    func reprocess(debounce: Bool = false) {
        pending?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.reprocessNow() }
        pending = work
        let delay = debounce ? 0.15 : 0.0
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func reprocessNow() {
        guard !raw.isEmpty else { return }
        generation += 1
        let gen = generation
        let contrast = self.contrast
        let bg = self.background
        let fg = self.textColor
        let invert = self.invert
        let raws = self.raw

        DispatchQueue.global(qos: .userInitiated).async {
            var out: [NSImage?] = []
            for cg in raws {
                out.append(ReaderModel.render(cg, contrast: contrast, bg: bg, fg: fg, invert: invert))
            }
            DispatchQueue.main.async {
                guard gen == self.generation else { return }
                self.pages = out
                if self.fitMode { self.applyFit() }
            }
        }
    }

    /// 只增强墨迹：先估计纸面亮度并把纸面归一到纯亮，再按 γ 加深笔迹，
    /// 纸面像素始终精确映射到底色，不会随增强改变。
    private static func render(_ cg: CGImage, contrast: Double,
                               bg: NSColor, fg: NSColor, invert: Bool) -> NSImage? {
        let w = cg.width
        let h = cg.height
        guard w > 0, h > 0,
              let ctx = CGContext(data: nil, width: w, height: h,
                                  bitsPerComponent: 8, bytesPerRow: w * 4,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        guard let data = ctx.data else { return nil }
        let ptr = data.bindMemory(to: UInt8.self, capacity: w * h * 4)

        // 1) 统计亮度直方图，估计纸面亮度（92 分位）
        var hist = [Int](repeating: 0, count: 256)
        for y in 0..<h {
            var idx = y * w * 4
            for _ in 0..<w {
                let r = Int(ptr[idx]), g = Int(ptr[idx + 1]), b = Int(ptr[idx + 2])
                hist[(r * 299 + g * 587 + b * 114) / 1000] += 1
                idx += 4
            }
        }
        let total = w * h
        var acc = 0
        var paper = 255
        let target = Int(Double(total) * 0.92)
        for i in 0..<256 {
            acc += hist[i]
            if acc >= target { paper = i; break }
        }
        let paperLevel = max(128, paper)      // 不低于 0.5，避免把深色图压爆
        let P = Double(paperLevel) / 255.0

        // 2) 生成查找表：纸面 → 底色；墨迹按 γ 加深
        let gamma = max(1.0, contrast)
        let inkOnlyPower = 1.0 / gamma
        let inkColor = invert ? bg : fg
        let paperColor = invert ? fg : bg
        let fgC = inkColor.usingColorSpace(.sRGB) ?? NSColor.black
        let bgC = paperColor.usingColorSpace(.sRGB) ?? NSColor.white
        let fR = Double(fgC.redComponent * 255), fG = Double(fgC.greenComponent * 255), fB = Double(fgC.blueComponent * 255)
        let bR = Double(bgC.redComponent * 255), bG = Double(bgC.greenComponent * 255), bB = Double(bgC.blueComponent * 255)

        var lutR = [UInt8](repeating: 0, count: 256)
        var lutG = [UInt8](repeating: 0, count: 256)
        var lutB = [UInt8](repeating: 0, count: 256)
        for i in 0..<256 {
            let L = Double(i) / 255.0
            let Ln = min(1.0, L / P)                 // 纸面(~P) → 1
            let ink = pow(max(0.0, 1.0 - Ln), inkOnlyPower)
            let t = min(1.0, max(0.0, ink))
            lutR[i] = UInt8(clamping: Int(bR + (fR - bR) * t))
            lutG[i] = UInt8(clamping: Int(bG + (fG - bG) * t))
            lutB[i] = UInt8(clamping: Int(bB + (fB - bB) * t))
        }

        for y in 0..<h {
            var idx = y * w * 4
            for _ in 0..<w {
                let r = Int(ptr[idx]), g = Int(ptr[idx + 1]), b = Int(ptr[idx + 2])
                let lum = (r * 299 + g * 587 + b * 114) / 1000
                ptr[idx]     = lutR[lum]
                ptr[idx + 1] = lutG[lum]
                ptr[idx + 2] = lutB[lum]
                ptr[idx + 3] = 255
                idx += 4
            }
        }

        guard let out = ctx.makeImage() else { return nil }
        return NSImage(cgImage: out, size: NSSize(width: out.width, height: out.height))
    }

    // MARK: 阅读位置

    private func positionKey(_ url: URL) -> String {
        "scroll." + url.path
    }

    private func savedFraction() -> Double? {
        guard let url = currentURL,
              let v = UserDefaults.standard.object(forKey: positionKey(url)) as? Double,
              v >= 0, v <= 1 else { return nil }
        return v
    }

    func noteScroll(fraction: Double) {
        guard let url = currentURL else { return }
        let clamped = min(1, max(0, fraction))
        lastFraction = clamped
        guard abs(clamped - lastSavedFraction) > 0.002 else { return }
        lastSavedFraction = clamped
        UserDefaults.standard.set(clamped, forKey: positionKey(url))
    }

    func zoomBy(_ factor: Double) {
        fitMode = false
        zoom = max(0.2, min(5.0, zoom * factor))
        centerToken += 1
    }

    func requestCenter() {
        centerToken += 1
    }

    func fitWidth() {
        fitMode = true
        applyFit()
        centerToken += 1
    }

    func applyFit() {
        guard let first = pageSizes.first, first.width > 0 else { return }
        let margin: CGFloat = 24
        let available = max(120, viewportWidth - margin)
        zoom = max(0.2, min(5.0, available / first.width))
    }
}

// MARK: - 画布

final class CanvasScrollView: NSScrollView {
    var onLayout: ((CGFloat) -> Void)?

    override func layout() {
        super.layout()
        guard let doc = documentView else { return }
        let scrollerW = verticalScroller?.frame.width ?? 0
        let visibleW = bounds.width - scrollerW
        doc.setFrameOrigin(NSPoint(x: 0, y: 0))
        onLayout?(visibleW)
    }

    /// 滚轮/触控板只做上下滚动：把横向分量清零后再交给系统处理
    override func scrollWheel(with event: NSEvent) {
        guard let cg = event.cgEvent?.copy() else {
            super.scrollWheel(with: event)
            return
        }
        cg.setIntegerValueField(.scrollWheelEventDeltaAxis2, value: 0)
        cg.setDoubleValueField(.scrollWheelEventPointDeltaAxis2, value: 0)
        cg.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis2, value: 0)
        if let adjusted = NSEvent(cgEvent: cg) {
            super.scrollWheel(with: adjusted)
        } else {
            super.scrollWheel(with: event)
        }
    }
}

final class CanvasDocumentView: NSView {
    private var images: [NSImage?] = []
    private var sizes: [CGSize] = []
    private var backgroundColor: NSColor = .windowBackgroundColor
    private var zoom: CGFloat = 1
    private let gap: CGFloat = 20

    override var isFlipped: Bool { true }

    func update(images: [NSImage?], sizes: [CGSize], background: NSColor,
                zoom: CGFloat, viewport: CGFloat) {
        self.images = images
        self.sizes = sizes
        self.backgroundColor = background
        self.zoom = zoom

        var width: CGFloat = 0
        var height: CGFloat = 0
        for s in sizes {
            width = max(width, s.width * zoom)
            height += s.height * zoom + gap
        }
        if !sizes.isEmpty { height -= gap }
        let docWidth = max(max(width, 200), viewport)
        setFrameSize(NSSize(width: docWidth, height: max(height, 200)))
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        backgroundColor.setFill()
        bounds.fill()

        var y: CGFloat = 0
        for i in sizes.indices {
            let w = sizes[i].width * zoom
            let h = sizes[i].height * zoom
            let x = (bounds.width - w) / 2
            let rect = NSRect(x: x, y: y, width: w, height: h)
            if i < images.count, let img = images[i] {
                img.draw(in: rect)
            } else {
                NSColor.black.withAlphaComponent(0.10).setFill()
                rect.fill()
            }
            y += h + gap
        }
    }
}

struct CanvasView: NSViewRepresentable {
    @ObservedObject var model: ReaderModel

    final class Coordinator: NSObject {
        let model: ReaderModel
        var lastZoom: CGFloat = 1.0
        var lastGeneration: Int = -1
        var lastScrollID: Int = -1
        var lastCenterToken: Int = -1
        init(model: ReaderModel) { self.model = model }

        @objc func boundsChanged(_ note: Notification) {
            guard let clip = note.object as? NSClipView,
                  let doc = clip.documentView else { return }
            let maxY = max(0, doc.frame.height - clip.bounds.height)
            let frac = maxY > 0 ? Double(clip.bounds.origin.y / maxY) : 0
            DispatchQueue.main.async { self.model.noteScroll(fraction: frac) }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(model: model) }

    func makeNSView(context: Context) -> CanvasScrollView {
        let scroll = CanvasScrollView()
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.horizontalScrollElasticity = .none
        scroll.allowsMagnification = false
        scroll.backgroundColor = .windowBackgroundColor
        scroll.contentView.backgroundColor = .windowBackgroundColor
        scroll.contentView.drawsBackground = true
        scroll.drawsBackground = true
        scroll.documentView = CanvasDocumentView()

        scroll.onLayout = { [weak model] width in
            DispatchQueue.main.async {
                guard let model, width > 0 else { return }
                if abs(model.viewportWidth - width) > 1 {
                    model.viewportWidth = width
                    if model.fitMode { model.applyFit() }
                    model.requestCenter()
                }
            }
        }

        scroll.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(context.coordinator,
                                               selector: #selector(Coordinator.boundsChanged(_:)),
                                               name: NSView.boundsDidChangeNotification,
                                               object: scroll.contentView)
        return scroll
    }

    static func dismantleNSView(_ nsView: CanvasScrollView, coordinator: Coordinator) {
        NotificationCenter.default.removeObserver(coordinator)
    }

    func updateNSView(_ scroll: CanvasScrollView, context: Context) {
        let coord = context.coordinator
        let genChanged = coord.lastGeneration != model.docGeneration
        if genChanged {
            coord.lastZoom = model.zoom
            coord.lastGeneration = model.docGeneration
        }

        let oldZoom = coord.lastZoom
        let oldOffset = scroll.contentView.bounds.origin.y
        let zoomChanged = !genChanged && abs(model.zoom - oldZoom) > 0.0001

        let scrollerWidth = scroll.verticalScroller?.frame.width ?? 0
        let viewport = max(200, scroll.bounds.width - scrollerWidth)
        let vh = scroll.contentView.bounds.height
        if vh > 0, abs(model.viewportHeight - vh) > 1 {
            DispatchQueue.main.async { model.viewportHeight = vh }
        }
        if let doc = scroll.documentView as? CanvasDocumentView {
            doc.update(images: model.visiblePages, sizes: model.visibleSizes,
                       background: model.background, zoom: model.zoom, viewport: viewport)
        }

        // 横向居中（除非用户拖动了横向滚动条）
        if model.centerToken != coord.lastCenterToken {
            coord.lastCenterToken = model.centerToken
            DispatchQueue.main.async {
                guard let doc = scroll.documentView else { return }
                let clip = scroll.contentView
                let x = max(0, (doc.frame.width - clip.bounds.width) / 2)
                clip.scroll(to: NSPoint(x: x, y: clip.bounds.origin.y))
                scroll.reflectScrolledClipView(clip)
            }
        }

        // 上下键：连续模式下每次滚动半屏
        if let req = model.scrollRequest, req.id != coord.lastScrollID {
            coord.lastScrollID = req.id
            DispatchQueue.main.async {
                guard let doc = scroll.documentView else { return }
                let clip = scroll.contentView
                let maxY = max(0, doc.frame.height - clip.bounds.height)
                let maxX = max(0, doc.frame.width - clip.bounds.width)
                let target = min(max(0, clip.bounds.origin.y + req.points), maxY)
                let x: CGFloat
                if req.dx != 0 {
                    x = min(max(0, clip.bounds.origin.x + req.dx), maxX)
                } else {
                    x = max(0, (doc.frame.width - clip.bounds.width) / 2)
                }
                clip.scroll(to: NSPoint(x: x, y: target))
                scroll.reflectScrolledClipView(clip)
            }
        }

        // 缩放后保持原来显示的页面位置
        if zoomChanged, oldZoom > 0.01 {
            let anchor = oldOffset / oldZoom      // 换算成未缩放的文档坐标
            DispatchQueue.main.async {
                guard let doc = scroll.documentView else { return }
                let clip = scroll.contentView
                let maxY = max(0, doc.frame.height - clip.bounds.height)
                let target = min(max(0, anchor * model.zoom), maxY)
                let x = max(0, (doc.frame.width - clip.bounds.width) / 2)
                clip.scroll(to: NSPoint(x: x, y: target))
                scroll.reflectScrolledClipView(clip)
            }
        }
        coord.lastZoom = model.zoom

        // 恢复上次阅读位置（首次打开无记录 → 停在顶部）
        if let frac = model.restoreFraction, !model.pages.isEmpty {
            DispatchQueue.main.async {
                model.restoreFraction = nil
                guard let doc = scroll.documentView else { return }
                let clip = scroll.contentView
                let maxY = max(0, doc.frame.height - clip.bounds.height)
                let x = max(0, (doc.frame.width - clip.bounds.width) / 2)
                clip.scroll(to: NSPoint(x: x, y: CGFloat(frac) * maxY))
                scroll.reflectScrolledClipView(clip)
            }
        }

        // 跟踪可视宽度；适应宽度模式下窗口变化时自动重算
        // 注意：不能用 contentView.bounds（放大后是文档坐标系），要用滚动视图自身宽度
        let scrollerW = scroll.verticalScroller?.frame.width ?? 0
        let width = scroll.bounds.width - scrollerW - 8
        if width > 0, abs(model.viewportWidth - width) > 1 {
            DispatchQueue.main.async {
                model.viewportWidth = width
                if model.fitMode { model.applyFit() }
            }
        }
    }
}

// MARK: - 界面

private func normalizeReaderWindow() {
    guard let w = NSApp.windows.first(where: { $0.title.hasPrefix("曲谱阅读器") }) else { return }
    let vf = (w.screen ?? NSScreen.main)?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
    let portrait = vf.height > vf.width
    var f = w.frame
    if portrait {
        // 竖屏：铺满宽度，高度 1300
        f.size.width = vf.width
        f.size.height = min(1300, vf.height)
    } else {
        // 横屏：宽度 1400，铺满高度
        f.size.width = min(1400, vf.width)
        f.size.height = vf.height
    }
    f.origin.x = vf.minX
    f.origin.y = vf.maxY - f.height
    w.setFrame(f, display: true)
}

private var readerKeyMonitor: Any?
private var readerFlagsMonitor: Any?
private var mouseMonitor: Any?
private var screenObserver: Any?

struct ContentView: View {
    @ObservedObject var model = ReaderModel.shared

    var body: some View {
        VStack(spacing: 0) {
            if model.pages.isEmpty {
                Text(model.message ?? "把曲谱 PDF 或图片拖到这里，或用 ⌘O 打开")
                    .font(.system(size: 18))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                CanvasView(model: model)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            if model.showToolbar {
                Divider()
                toolbar
            }
        }
        .frame(minWidth: 700, minHeight: 600)
        .background(Color(nsColor: .windowBackgroundColor))
        .onAppear {
            updateWindowTitle()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { normalizeWindowFrame() }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { normalizeWindowFrame() }
            installKeyMonitor()
            if screenObserver == nil {
                screenObserver = NotificationCenter.default.addObserver(
                    forName: NSApplication.didChangeScreenParametersNotification,
                    object: nil, queue: .main) { _ in
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                            normalizeReaderWindow()
                        }
                    }
            }
        }
        .onDisappear {
            if let m = mouseMonitor {
                NSEvent.removeMonitor(m)
                mouseMonitor = nil
            }
            if let m = readerKeyMonitor {
                NSEvent.removeMonitor(m)
                readerKeyMonitor = nil
            }
            if let f = readerFlagsMonitor {
                NSEvent.removeMonitor(f)
                readerFlagsMonitor = nil
            }
        }
        .onChange(of: model.fileName) { _, _ in updateWindowTitle() }
        .onDrop(of: [UTType.fileURL], isTargeted: nil) { providers in
            guard let provider = providers.first else { return false }
            _ = provider.loadObject(ofClass: URL.self) { url, _ in
                guard let url else { return }
                DispatchQueue.main.async { ReaderModel.shared.open(url: url) }
            }
            return true
        }
    }

    private func installKeyMonitor() {
        guard readerKeyMonitor == nil else { return }
        // 轻点 Command（很多非标准键盘的 Fn 发的是 Command）视为“向上”
        var cmdTapAt: TimeInterval = 0
        var cmdTapUsed = false
        readerKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            cmdTapUsed = true
            guard let win = NSApp.keyWindow, win.title.hasPrefix("曲谱阅读器") else { return event }
            let flags = event.modifierFlags
                .intersection(.deviceIndependentFlagsMask)
                .subtracting([.function, .numericPad, .capsLock])


            // 自动滚屏中：空格暂停/继续；↑↓ 移动半屏并继续滚屏；其他键停止
            let auto = ReaderModel.shared
            if auto.autoScrollActive || auto.autoScrollPaused {
                switch event.keyCode {
                case 49:                     // 空格
                    auto.toggleAutoScrollPause()
                    return nil
                case 125, 126:               // ↓ / ↑
                    if auto.autoScrollPaused { auto.resumeAutoScroll() }
                    auto.scrollHalfViewport(event.keyCode == 125 ? 1 : -1)
                    return nil
                default:
                    auto.stopAutoScroll()
                }
            }

            // ⌘= / ⌘+ 放大，⌘- 缩小，⌘0 适应宽度（菜单未命中时兜底）
            if flags.contains(.command), !flags.contains(.option), !flags.contains(.control) {
                switch event.keyCode {
                case 24:
                    ReaderModel.shared.zoomBy(1.15); return nil
                case 27:
                    ReaderModel.shared.zoomBy(1.0 / 1.15); return nil
                case 29:
                    ReaderModel.shared.fitWidth(); return nil
                default:
                    break
                }
            }

            let cmdArrow = flags == [.command] && (event.keyCode == 123 || event.keyCode == 124
                                                || event.keyCode == 125 || event.keyCode == 126)
            guard flags.isEmpty || cmdArrow else { return event }
            let m = ReaderModel.shared

            // ⌘ + 方向键 = 大幅移动（保持原样）；空格 = 大幅向下
            if cmdArrow {
                switch event.keyCode {
                case 126, 123:
                    if m.pageMode == .single { m.prevPage() } else { m.scrollHalfViewport(-1) }
                case 125, 124:
                    if m.pageMode == .single { m.nextPage() } else { m.scrollHalfViewport(1) }
                default:
                    break
                }
                return nil
            }

            // 方向键 = 微微移动（长按连续触发）
            let micro: CGFloat = 10
            switch event.keyCode {
            case 126:     // ↑
                m.nudge(dx: 0, dy: -micro)
                return nil
            case 125:     // ↓
                m.nudge(dx: 0, dy: micro)
                return nil
            case 123:     // ←
                m.nudge(dx: -micro, dy: 0)
                return nil
            case 124:     // →
                m.nudge(dx: micro, dy: 0)
                return nil
            case 49:      // 空格 = 大幅向下（连续模式滚动一屏，逐页模式下一页）
                if m.pageMode == .single {
                    m.nextPage()
                } else {
                    m.scrollHalfViewport(1)
                }
                return nil
            default:
                return event
            }
        }

        // 「向上」动作：Fn(63) 按下，或轻点 Command（非标准键盘的 Fn 常映射为 Command）
        func scrollUp() {
            let m = ReaderModel.shared
            if m.autoScrollActive || m.autoScrollPaused {
                if m.autoScrollPaused { m.resumeAutoScroll() }
                m.scrollHalfViewport(-1)
                return
            }
            if m.pageMode == .single {
                m.prevPage()
            } else {
                m.scrollHalfViewport(-1)
            }
        }

        readerFlagsMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { event in
            guard let win = NSApp.keyWindow, win.title.hasPrefix("曲谱阅读器") else { return event }

            // 标准键盘的 Fn
            if event.keyCode == 63 {
                if event.modifierFlags.contains(.function) {
                    scrollUp()
                    return nil
                }
                return event
            }

            // 非标准键盘：Fn 映射成 Command，轻点（≤0.35s 且未组合其他键）= 向上
            if event.keyCode == 55 {
                if event.modifierFlags.contains(.command) {
                    cmdTapAt = Date().timeIntervalSince1970
                    cmdTapUsed = false
                } else if cmdTapAt > 0, !cmdTapUsed,
                          Date().timeIntervalSince1970 - cmdTapAt <= 0.35 {
                    cmdTapAt = 0
                    scrollUp()
                    return nil
                } else {
                    cmdTapAt = 0
                }
            }
            return event
        }

        mouseMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) { event in
            cmdTapUsed = true
            return event
        }
    }

    private func normalizeWindowFrame() {
        normalizeReaderWindow()
    }


    private func updateWindowTitle() {
        let title = model.fileName == "未打开曲谱"
            ? "曲谱阅读器"
            : "曲谱阅读器 — \(model.fileName)"
        for w in NSApp.windows where w.title.hasPrefix("曲谱阅读器") {
            w.title = title
        }
    }

    private var toolbar: some View {
        HStack(spacing: 8) {
            Menu {
                ForEach(model.recentFiles.prefix(10), id: \.self) { url in
                    Button(url.lastPathComponent) { model.open(url: url) }
                }
                if !model.recentFiles.isEmpty { Divider() }
                Button("其他…") { model.chooseFile() }
            } label: {
                Label("打开", systemImage: "folder")
            }
            .fixedSize()

            Divider().frame(height: 20)

            Label("\(Int(model.zoom * 100))%", systemImage: "magnifyingglass")
                .font(.system(size: 11))
                .fixedSize()
            Slider(value: Binding(get: { model.zoom },
                                  set: { model.fitMode = false; model.zoom = $0 }),
                   in: 0.2...4.0)
                .frame(width: 90)

            Button("适应") { model.fitWidth() }
                .font(.system(size: 11))
                .fixedSize()

            Divider().frame(height: 20)

            Button {
                model.showContrastPopover.toggle()
            } label: {
                Image(systemName: "wand.and.stars").font(.system(size: 13))
            }
            .buttonStyle(.borderless)
            .popover(isPresented: $model.showContrastPopover, arrowEdge: .bottom) {
                HStack(spacing: 10) {
                    Text("增强").font(.system(size: 12))
                    Slider(value: Binding(get: { model.contrast },
                                          set: { model.setContrast($0) }),
                           in: 1.0...3.0)
                        .frame(width: 170)
                    Text(String(format: "%.1f", model.contrast))
                        .font(.system(size: 11, design: .monospaced))
                        .frame(width: 30)
                }
                .padding(14)
            }
            .help("增强文字显示")

            Button {
                model.showColorPopover.toggle()
            } label: {
                Image(systemName: "paintpalette").font(.system(size: 13))
            }
            .buttonStyle(.borderless)
            .popover(isPresented: $model.showColorPopover, arrowEdge: .bottom) {
                HStack(spacing: 6) {
                    ForEach(0..<4, id: \.self) { i in
                        Button {
                            model.applySlot(i)
                        } label: {
                            Circle()
                                .fill(Color(nsColor: model.slotColors[i]))
                                .frame(width: 26, height: 26)
                                .overlay(Circle().stroke(
                                    model.activeSlot == i ? Color.accentColor : Color.black.opacity(0.2),
                                    lineWidth: model.activeSlot == i ? 2 : 1))
                        }
                        .buttonStyle(.plain)
                        .help("底色 \(i + 1)")
                    }
                    ColorPicker("", selection: Binding(
                        get: { Color(nsColor: model.slotColors[model.activeSlot]) },
                        set: { model.setSlot(model.activeSlot, color: NSColor($0)) }
                    ), supportsOpacity: false)
                    .labelsHidden()
                    .frame(width: 30)
                    .padding(.leading, 4)
                }
                .padding(14)
            }
            .help("底色")

            Button {
                model.setInvert(!model.invert)
            } label: {
                Image(systemName: "circle.lefthalf.filled")
                    .font(.system(size: 13))
                    .foregroundStyle(model.invert ? Color.accentColor : Color.primary)
            }
            .buttonStyle(.borderless)
            .help("颜色反转")

            Divider().frame(height: 20)

            if model.pageMode == .continuous {
                Text("滚屏").font(.system(size: 11)).foregroundStyle(.secondary).fixedSize()
                ForEach(1...3, id: \.self) { level in
                    Button {
                        if model.autoScroll == level {
                            model.stopAutoScroll()
                        } else {
                            model.setAutoScroll(level)
                        }
                    } label: {
                        Text("\(level)")
                            .font(.system(size: 10, weight: .semibold))
                            .frame(width: 20, height: 18)
                            .background(model.autoScroll == level ? Color.accentColor : Color.secondary.opacity(0.15))
                            .foregroundStyle(model.autoScroll == level ? Color.white : Color.primary)
                            .clipShape(RoundedRectangle(cornerRadius: 4))
                    }
                    .buttonStyle(.plain)
                    .help("自动滚屏速度 \(level)")
                }
            }

            Text("步长").font(.system(size: 11)).foregroundStyle(.secondary).fixedSize()
            ForEach([(0.5, "1/2"), (2.0 / 3.0, "2/3"), (17.0 / 24.0, "17/24"), (0.75, "3/4")], id: \.0) { item in
                Button {
                    model.scrollStep = item.0
                } label: {
                    Text(item.1)
                        .font(.system(size: 10, weight: .semibold))
                        .frame(width: 30, height: 18)
                        .background(abs(model.scrollStep - item.0) < 0.001 ? Color.accentColor : Color.secondary.opacity(0.15))
                        .foregroundStyle(abs(model.scrollStep - item.0) < 0.001 ? Color.white : Color.primary)
                        .clipShape(RoundedRectangle(cornerRadius: 4))
                }
                .buttonStyle(.plain)
                .help("方向键滚动步长")
            }

            Spacer()

            if model.pageMode == .single, !model.pages.isEmpty {
                Text("\(min(model.currentPage + 1, model.pages.count)) / \(model.pages.count)")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .fixedSize()
            }

            Picker("", selection: Binding(get: { model.pageMode },
                                          set: { model.setPageMode($0) })) {
                Text("连续").tag(PageMode.continuous)
                Text("逐页").tag(PageMode.single)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 104)
            .help("连续显示或逐页显示")

            Button {
                model.showToolbar = false
            } label: {
                Image(systemName: "chevron.down")
            }
            .buttonStyle(.plain)
            .help("隐藏工具栏 (⌥⌘T)")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
    }

}

// MARK: - App

final class AppDelegate: NSObject, NSApplicationDelegate {
    func application(_ application: NSApplication, open urls: [URL]) {
        guard let url = urls.first else { return }
        DispatchQueue.main.async {
            NSApp.activate(ignoringOtherApps: true)
            ReaderModel.shared.open(url: url)
        }
    }
}

@main
struct SheetReaderApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate

    var body: some Scene {
        Window("曲谱阅读器", id: "main") {
            ContentView()
        }
        .defaultSize(width: 1400, height: 900)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("打开…") { ReaderModel.shared.chooseFile() }
                    .keyboardShortcut("o", modifiers: .command)
            }
            CommandGroup(after: .newItem) {
                Divider()
                Button("显示 / 隐藏工具栏") {
                    ReaderModel.shared.showToolbar.toggle()
                }
                .keyboardShortcut("t", modifiers: [.command, .option])
            }
            CommandMenu("显示") {
                Button("放大") { ReaderModel.shared.zoomBy(1.15) }
                    .keyboardShortcut("+", modifiers: .command)
                Button("缩小") { ReaderModel.shared.zoomBy(1.0 / 1.15) }
                    .keyboardShortcut("-", modifiers: .command)
                Divider()
                Button("适应宽度") { ReaderModel.shared.fitWidth() }
                    .keyboardShortcut("0", modifiers: .command)
            }
        }
    }
}
