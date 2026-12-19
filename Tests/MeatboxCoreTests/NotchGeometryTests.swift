#if canImport(CoreGraphics)
    import CoreGraphics
#endif
import Foundation
@testable import MeatboxCore
import Testing

struct NotchGeometryTests {
    private let screen = CGRect(x: -1600, y: -400, width: 1600, height: 1000)
    private let left = CGRect(x: -1600, y: 562, width: 700, height: 38)
    private let right = CGRect(x: -700, y: 562, width: 700, height: 38)

    private func geometry(_ visible: CGRect, scale: CGFloat = 2) -> NotchGeometry {
        NotchGeometry(frame: screen, visible: visible, scale: scale, inset: 38,
                      left: left, right: right)
    }

    @Test(arguments: [true, false])
    func setup(flat: Bool) {
        let layout = NotchGeometry(frame: screen, visible: screen, scale: 2,
                                   inset: flat ? 0 : 38, left: left, right: right)
        let frame = layout.frame(for: .setup)
        #expect(frame.width == (flat ? 536 : 556))
        #expect(frame.maxY == layout.top)
        #expect(NotchShapeState(.setup, flat: flat).bottomRadius == 24)
        let window = layout.detached(setup: true)
        #expect(window.width == 560)
        let tiny = CGRect(x: 20, y: 30, width: 280, height: 240)
        #expect(geometry(tiny).detached(window, setup: true) == tiny)
        #expect(geometry(tiny).frame(for: .setup).height == 218)
    }

    @Test(arguments: [0.0, 456.25, 1200.0])
    func frozenReviewHeightAndScreenClamp(measured: CGFloat) {
        let initial = geometry(screen)
        let visit = NotchGeometry.Visit(usableWidth: initial.available.width - 20,
                                        layout: .ordinary, measuredHeight: measured)
        let expected = min(680, max(320, ceil(measured)))
        #expect(visit.body == .detail)
        #expect(visit.size == CGSize(width: 620, height: expected))
        let short = geometry(CGRect(x: -1600, y: -400, width: 1600, height: 280))
        #expect(visit.fits(short, ear: 10))
        #expect(short.frame(size: visit.size).height == short.available.height)
        let narrow = geometry(CGRect(x: -1600, y: -400, width: 520, height: 1000))
        #expect(!visit.fits(narrow, ear: 10))
        #expect(narrow.frame(size: visit.size).width == narrow.available.width)
        #expect(initial.frame(size: visit.size).height == expected)
    }

    @Test func cameraAndMenuBar() {
        let layout = geometry(screen)
        #expect(layout.frame(for: .collapsed) == CGRect(x: -906, y: 542, width: 212, height: 20))
        #expect(layout.frame(for: .peek(.row)) == CGRect(x: -1008, y: 466, width: 416, height: 96))
        #expect(layout.frame(for: .peek(.status)).height == 86)
        let lip = layout.frame(for: .collapsed)
        let hover = layout.frame(size: CGSize(width: lip.width + 4, height: lip.height + 2))
        #expect(hover == CGRect(x: -908, y: 540, width: 216, height: 22))
        #expect(layout.bridge == nil)
        let lower = geometry(CGRect(x: -1600, y: -400, width: 1600, height: 950))
        #expect(lower.bridge == CGRect(x: -900, y: 550, width: 200, height: 12))
        #expect(lower.frame(for: .wide).maxY == lower.bridge?.minY)
        #expect(lower.frame(for: .pairing(details: false)).height == 364)
        #expect(lower.frame(for: .pairing(details: true)).height == 520)
        #expect(lower.frame(for: .detail).size == CGSize(width: 620, height: 680))
        #expect(lower.frame(for: .inbox).size == CGSize(width: 520, height: 600))
        #expect(lower.detached().size == CGSize(width: 1080, height: 760))
    }

    @Test func invalidCutoutUsesFlatEntry() {
        let cases: [(CGRect?, CGRect?)] = [
            (nil, right), (left, nil), (right, left), (left, right),
            (left, right.offsetBy(dx: 900, dy: 0)), (left, right.offsetBy(dx: -200, dy: 0)),
        ]
        for (first, second) in cases {
            let height: CGFloat = first == left && second == right ? 0 : 38
            let layout = NotchGeometry(frame: screen, visible: screen, scale: 2,
                                       inset: height, left: first, right: second)
            #expect(layout.neck == nil)
            #expect(layout.frame(for: .peek(.row)).size == CGSize(width: 396, height: 96))
            let pill = CGRect(x: -834, y: 570, width: 68, height: 24)
            #expect(layout.frame(for: .collapsed) == pill)
            #expect(layout.frame(for: .wide).maxY == pill.maxY)
        }
    }

    #if canImport(CoreGraphics)
        @Test(arguments: [true, false])
        func continuousOutline(flat: Bool) {
            let sizes = [CGSize(width: 210, height: 96), CGSize(width: 8, height: 4),
                         CGSize(width: 1, height: 3), .zero]
            for size in sizes {
                let rect = CGRect(origin: CGPoint(x: -53, y: 18), size: size)
                let shape = NotchShapeState(.peek(.row), flat: flat)
                let path = NotchGeometry.outline(
                    in: rect, ear: shape.ear, bottomRadius: shape.bottomRadius,
                    topRadius: shape.topRadius
                )
                if rect.isEmpty {
                    #expect(path.isEmpty)
                    continue
                }
                var elements: [CGPathElementType] = []
                path.applyWithBlock { elements.append($0.pointee.type) }
                #expect(elements.first == .moveToPoint)
                #expect(elements.last == .closeSubpath)
                #expect(elements.filter { $0 == .moveToPoint }.count == 1)
                #expect(elements.filter { $0 == .closeSubpath }.count == 1)
                #expect(elements.filter { $0 == .addQuadCurveToPoint }.count == (flat ? 0 : 2))
                #expect(elements.filter { $0 == .addCurveToPoint }.count == (flat ? 4 : 2))
                #expect(rect.contains(path.boundingBox))
                #expect(path.boundingBoxOfPath.width == rect.width)
                if size.width > 1 {
                    #expect(path.contains(CGPoint(x: rect.midX, y: rect.midY)))
                    #expect(!path.contains(CGPoint(x: rect.minX + 0.1, y: rect.minY + 0.1)))
                }
                if size.width == 210 {
                    let ear = CGPoint(x: rect.minX + 5, y: rect.maxY - 0.25)
                    let edge = CGPoint(x: rect.minX + 5, y: rect.maxY - 5)
                    #expect(path.contains(ear) == !flat)
                    #expect(path.contains(edge) == flat)
                }
            }
        }
    #endif

    @Test func transitionEnvelopes() {
        let layout = geometry(screen)
        let lip = layout.frame(for: .collapsed)
        let peek = layout.frame(for: .peek(.row))
        let expansion = layout.envelope(from: lip, to: peek)
        #expect(expansion.panel == peek)
        #expect(expansion.decoration == CGRect(x: -1044, y: 430, width: 488, height: 132))
        let lower = geometry(CGRect(x: -1600, y: -400, width: 1600, height: 950))
        let wide = lower.frame(for: .wide)
        let collapse = lower.envelope(from: wide, to: lower.frame(for: .collapsed))
        #expect(collapse.panel == wide)
        #expect(collapse.decoration.maxY == lower.bridge?.maxY)
        #expect(collapse.decoration.minY == wide.minY - 36)
        #expect(lower.envelope(from: wide, to: wide).panel == wide)
        let empty = layout.envelope(from: .zero, to: .zero)
        #expect(empty.panel == .zero && empty.decoration.width == 72)
    }

    @Test func sideDockKeepsNeckOnCamera() {
        let area = CGRect(x: -1330, y: -400, width: 1330, height: 948)
        let layout = geometry(area)
        #expect(layout.frame(for: .wide).minX == -1314)
        #expect(layout.bridge?.midX == -800)
        #expect(layout.frame(for: .collapsed).midX == -800)
        #expect(layout.detached(CGRect(x: 20, y: 10, width: 1400, height: 1000)) == area)
    }

    @Test func constrainedScreens() {
        let tiny = CGRect(x: 20, y: 30, width: 280, height: 240)
        let layout = geometry(tiny)
        #expect(layout.constrained)
        #expect(layout.neck == nil)
        #expect(layout.frame(for: .wide) == CGRect(x: 36, y: 46, width: 248, height: 218))
        #expect(layout.detached() == tiny)
        #expect(geometry(.zero).frame(for: .wide).isEmpty)
    }

    @Test(arguments: [1.0, 1.25, 1.5, 2, 3])
    func pixelAlignedAndClamped(scale: CGFloat) {
        let area = CGRect(x: -1456.3, y: -387.9, width: 1380.7, height: 898.8)
        let layout = geometry(area, scale: scale)
        let tolerance = 0.501 / scale
        for size in stride(from: -12, through: 1820, by: 13) {
            let frame = layout.frame(size: CGSize(width: size, height: size))
            #expect(frame.minX >= area.minX + 16 - tolerance)
            #expect(frame.maxX <= area.maxX - 16 + tolerance)
            #expect(frame.minY >= area.minY + 16 - tolerance)
            #expect(abs(frame.maxY - layout.top) <= tolerance)
            for edge in [frame.minX, frame.maxX, frame.minY, frame.maxY] {
                #expect(abs(edge * scale - (edge * scale).rounded()) < 0.0001)
            }
        }
    }
}
