import PDFKit
import PencilKit
import SwiftUI

/// Pen strokes, one PencilKit file per page, on this iPad only. Kept by paper
/// id outside the downloaded library, so syncing or moving a paper never
/// touches them, and included in iPad backups.
struct InkStore {
    private let folder: URL

    init(paperId: String) {
        let safe = paperId.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(CharacterSet(charactersIn: "-_"))) ?? paperId
        folder = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Ink/\(safe)", isDirectory: true)
    }

    private func file(_ page: Int) -> URL { folder.appendingPathComponent("\(page + 1).drawing") }

    func load(_ page: Int) throws -> PKDrawing {
        guard FileManager.default.fileExists(atPath: file(page).path) else { return PKDrawing() }
        return try PKDrawing(data: Data(contentsOf: file(page)))
    }

    func save(_ drawing: PKDrawing, page: Int) throws {
        let fm = FileManager.default
        if drawing.strokes.isEmpty {
            if fm.fileExists(atPath: file(page).path) { try fm.removeItem(at: file(page)) }
            return
        }
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        try drawing.dataRepresentation().write(to: file(page), options: .atomic)
    }
}

enum PenColor: String, CaseIterable, Identifiable {
    case black, blue, red, green
    var id: String { rawValue }
    var ui: UIColor {
        switch self {
        case .black: return UIColor(red: 0.07, green: 0.07, blue: 0.07, alpha: 1)
        case .blue: return UIColor(red: 0.12, green: 0.44, blue: 0.92, alpha: 1)
        case .red: return UIColor(red: 0.85, green: 0.18, blue: 0.13, alpha: 1)
        case .green: return UIColor(red: 0.10, green: 0.56, blue: 0.29, alpha: 1)
        }
    }
}

enum PenSize: Double, CaseIterable, Identifiable {
    case fine = 1.5, medium = 3, thick = 6
    var id: Double { rawValue }
    var label: String { "\(self)".capitalized }
    var dot: CGFloat { self == .fine ? 6 : self == .medium ? 11 : 18 }
}

/// Page that can draw itself light-on-dark.
private final class ReaderPage: PDFPage {
    static var inverted = false
    override func draw(with box: PDFDisplayBox, to context: CGContext) {
        super.draw(with: box, to: context)
        guard Self.inverted else { return }
        context.saveGState()
        context.setBlendMode(.difference)
        context.setFillColor(UIColor.white.cgColor)
        context.fill(context.boundingBoxOfClipPath)
        context.restoreGState()
    }
}

/// A highlight made on the Mac. Only added to the open document, never saved.
private final class HighlightMark: PDFAnnotation {
    override func draw(with box: PDFDisplayBox, in context: CGContext) {
        context.saveGState()
        context.setBlendMode(ReaderPage.inverted ? .normal : .multiply)
        context.setFillColor(UIColor(red: 0.98, green: 0.8, blue: 0.08, alpha: ReaderPage.inverted ? 0.3 : 0.42).cgColor)
        context.fill(bounds)
        context.restoreGState()
    }
}

/// The ink over one page. PDFView stretches whatever lies over a page when it
/// zooms, which blurs ink drawn at the page's own size. So the canvas is made as
/// large as the page appears, zoomed to match, and shrunk back to page size:
/// strokes keep page coordinates but are drawn with the pixels on screen.
private final class InkPage: UIView {
    let canvas = PKCanvasView()
    /// How much larger than the page itself it's drawn.
    var sharpness: CGFloat = 1 { didSet { if sharpness != oldValue { setNeedsLayout() } } }

    override init(frame: CGRect) {
        super.init(frame: frame)
        canvas.backgroundColor = .clear
        canvas.isOpaque = false
        canvas.isScrollEnabled = false
        canvas.contentInsetAdjustmentBehavior = .never
        canvas.pinchGestureRecognizer?.isEnabled = false
        // Ink keeps its own color: PencilKit would flip black in dark mode.
        canvas.overrideUserInterfaceStyle = .light
        addSubview(canvas)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard bounds.width > 0, bounds.height > 0 else { return }
        // Huge canvases cost memory: past this many pixels, ink softens slightly.
        let limit = 8192 / (max(bounds.width, bounds.height) * traitCollection.displayScale)
        let scale = max(1, min(sharpness, limit))
        let size = CGSize(width: bounds.width * scale, height: bounds.height * scale)
        guard canvas.bounds.size != size || canvas.zoomScale != scale else { return }
        canvas.transform = .identity
        canvas.frame = CGRect(origin: .zero, size: size)
        canvas.minimumZoomScale = min(scale, canvas.zoomScale)
        canvas.maximumZoomScale = max(scale, canvas.zoomScale)
        canvas.zoomScale = scale
        canvas.minimumZoomScale = scale
        canvas.maximumZoomScale = scale
        canvas.contentSize = size
        canvas.contentOffset = .zero
        canvas.transform = CGAffineTransform(scaleX: 1 / scale, y: 1 / scale)
        canvas.center = CGPoint(x: bounds.midX, y: bounds.midY)
    }
}

@MainActor
final class PDFController: NSObject, ObservableObject {
    let view = PDFView()
    @Published private(set) var page = 1
    @Published private(set) var pageCount = 0
    @Published private(set) var zoom: CGFloat = 1
    @Published var saveError: String?
    enum Tool { case pen, eraser }
    /// Nil while just reading.
    @Published var tool: Tool? { didSet { applyTool() } }
    @Published var color: PenColor { didSet { UserDefaults.standard.set(color.rawValue, forKey: "reader.penColor"); tool = .pen } }
    @Published var size: PenSize { didSet { UserDefaults.standard.set(size.rawValue, forKey: "reader.penSize"); tool = .pen } }
    @Published var inverted: Bool { didSet { UserDefaults.standard.set(inverted, forKey: "reader.inverted"); redraw() } }

    private let paperId: String
    private let ink: InkStore
    private var file: URL?
    private var highlights: [ReaderHighlight] = []
    private var inkPages: [Int: InkPage] = [:]
    private var sharpen: Task<Void, Never>?

    init(paperId: String) {
        self.paperId = paperId
        ink = InkStore(paperId: paperId)
        let d = UserDefaults.standard
        color = PenColor(rawValue: d.string(forKey: "reader.penColor") ?? "") ?? .blue
        size = PenSize(rawValue: d.double(forKey: "reader.penSize")) ?? .medium
        inverted = d.bool(forKey: "reader.inverted")
        super.init()
        ReaderPage.inverted = inverted
        view.displayMode = .singlePageContinuous
        view.displayDirection = .vertical
        view.autoScales = true
        view.backgroundColor = .clear
        view.pageOverlayViewProvider = self
        let pencil = UIPencilInteraction()
        pencil.delegate = self
        view.addInteraction(pencil)
        for name in [Notification.Name.PDFViewPageChanged, .PDFViewScaleChanged, .PDFViewVisiblePagesChanged] {
            NotificationCenter.default.addObserver(self, selector: #selector(viewChanged), name: name, object: view)
        }
    }

    /// False when the file isn't a readable PDF.
    func open(_ url: URL, highlights: [ReaderHighlight]) -> Bool {
        file = url
        self.highlights = highlights
        guard let document = makeDocument() else { return false }
        show(document, page: UserDefaults.standard.integer(forKey: "reader.page.\(paperId)"))
        return true
    }

    private func makeDocument() -> PDFDocument? {
        guard let file, let data = try? Data(contentsOf: file), let document = PDFDocument(data: data) else { return nil }
        // Must be set before any page is read; `PDFDocument(url:)` pages load lazily through it.
        document.delegate = self
        for highlight in highlights {
            for area in highlight.areas {
                guard area.page >= 1, let page = document.page(at: area.page - 1) else { continue }
                page.addAnnotation(HighlightMark(bounds: Self.rect(area, on: page), forType: .square, withProperties: nil))
            }
        }
        return document
    }

    /// Mac highlights are fractions of the page as displayed, from the top left.
    /// Turn that into the page's own space, which starts bottom left, unrotated.
    private static func rect(_ a: ReaderHighlight.Area, on page: PDFPage) -> CGRect {
        let b = page.bounds(for: .cropBox)
        let (x0, y0, x1, y1) = (a.x, a.y, a.x + a.width, a.y + a.height)
        func point(_ x: Double, _ y: Double) -> CGPoint {
            switch ((page.rotation % 360) + 360) % 360 {
            case 90: return CGPoint(x: b.minX + y * b.width, y: b.minY + x * b.height)
            case 180: return CGPoint(x: b.maxX - x * b.width, y: b.minY + y * b.height)
            case 270: return CGPoint(x: b.maxX - y * b.width, y: b.maxY - x * b.height)
            default: return CGPoint(x: b.minX + x * b.width, y: b.maxY - y * b.height)
            }
        }
        let p = point(x0, y0), q = point(x1, y1)
        return CGRect(x: min(p.x, q.x), y: min(p.y, q.y), width: abs(p.x - q.x), height: abs(p.y - q.y))
    }

    private func show(_ document: PDFDocument, page: Int) {
        inkPages = [:]
        view.document = document
        pageCount = document.pageCount
        view.isInMarkupMode = tool != nil
        if page > 1, let target = document.page(at: min(page, document.pageCount) - 1) {
            // PDFView ignores go(to:) until it has laid out the new document.
            DispatchQueue.main.async { self.view.layoutDocumentView(); self.view.go(to: target) }
        }
    }

    private func redraw() {
        ReaderPage.inverted = inverted
        guard view.document != nil, let document = makeDocument() else { return }
        show(document, page: page)
    }

    @objc private func viewChanged() {
        if let current = view.currentPage, let i = view.document?.index(for: current), i != NSNotFound {
            page = i + 1
            UserDefaults.standard.set(page, forKey: "reader.page.\(paperId)")
        }
        let fit = view.scaleFactorForSizeToFit
        if fit > 0 { zoom = view.scaleFactor / fit }
        sharpenInk()
    }

    /// Redraws the ink for the current zoom once it settles, not all through a pinch.
    private func sharpenInk() {
        sharpen?.cancel()
        sharpen = Task {
            try? await Task.sleep(for: .milliseconds(120))
            guard !Task.isCancelled else { return }
            let visible = Set(view.visiblePages.compactMap { view.document?.index(for: $0) })
            // Pages waiting off screen stay small to save memory.
            for (index, page) in inkPages { page.sharpness = visible.contains(index) ? view.scaleFactor : 1 }
        }
    }

    func turn(_ delta: Int) {
        guard let target = view.document?.page(at: page - 1 + delta) else { return }
        view.go(to: target)
    }

    func zoom(by factor: CGFloat) {
        let fit = view.scaleFactorForSizeToFit
        guard fit > 0 else { return }
        view.minScaleFactor = fit * 0.5
        view.maxScaleFactor = fit * 5
        let next = min(5, max(0.5, zoom * factor))
        if abs(next - 1) < 0.05 { view.autoScales = true; view.scaleFactor = fit } else { view.scaleFactor = fit * next }
    }

    // MARK: Pen

    private var inkTool: PKTool { tool == .eraser ? PKEraserTool(.vector) : PKInkingTool(.pen, color: color.ui, width: size.rawValue) }

    private func applyTool() {
        // Markup mode lets the overlays receive the Pencil, and stops text selection.
        view.isInMarkupMode = tool != nil
        for page in inkPages.values {
            page.isUserInteractionEnabled = tool != nil
            page.canvas.tool = inkTool
        }
    }
}

extension PDFController: PDFDocumentDelegate {
    nonisolated func classForPage() -> AnyClass { ReaderPage.self }
}

extension PDFController: PDFPageOverlayViewProvider {
    func pdfView(_ view: PDFView, overlayViewFor page: PDFPage) -> UIView? {
        guard let index = view.document?.index(for: page), index != NSNotFound else { return nil }
        if let page = inkPages[index] { return page }
        let inkPage = InkPage()
        let canvas = inkPage.canvas
        do { canvas.drawing = try ink.load(index) } catch {
            // Never write over strokes we failed to read.
            saveError = "The pen notes on page \(index + 1) couldn't be read. They're still on this iPad."
            return nil
        }
        canvas.tag = index
        #if targetEnvironment(simulator)
        canvas.drawingPolicy = .anyInput
        #else
        canvas.drawingPolicy = .pencilOnly
        #endif
        inkPage.isUserInteractionEnabled = tool != nil
        canvas.tool = inkTool
        canvas.delegate = self
        canvas.accessibilityIdentifier = "ink-\(index + 1)"
        inkPages[index] = inkPage
        sharpenInk()
        return inkPage
    }

    func pdfView(_ pdfView: PDFView, willEndDisplayingOverlayView overlayView: UIView, for page: PDFPage) {
        if let page = overlayView as? InkPage, inkPages[page.canvas.tag] === page { inkPages[page.canvas.tag] = nil }
    }
}

extension PDFController: PKCanvasViewDelegate {
    func canvasViewDrawingDidChange(_ canvas: PKCanvasView) {
        do { try ink.save(canvas.drawing, page: canvas.tag); saveError = nil } catch {
            saveError = "Your pen notes couldn't be saved: \(error.localizedDescription)"
        }
    }
}

extension PDFController: UIPencilInteractionDelegate {
    /// Double-tap on the Pencil switches between writing and erasing.
    func pencilInteractionDidTap(_ interaction: UIPencilInteraction) {
        guard tool != nil, UIPencilInteraction.preferredTapAction != .ignore else { return }
        tool = tool == .eraser ? .pen : .eraser
    }
}

struct PDFKitView: UIViewRepresentable {
    let controller: PDFController
    func makeUIView(context: Context) -> PDFView { controller.view }
    func updateUIView(_ view: PDFView, context: Context) {}
}
