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

    @Test(arguments: [
        (NotchGeometry.Body.collapsed, true),
        (.peek(.status), true),
        (.peek(.row), true),
        (.pairing(details: false), false),
        (.pairing(details: true), false),
        (.setup, false),
        (.inbox, true),
        (.detail, true),
        (.wide, true),
    ])
    func dismissesOnOutsideClick(body: NotchGeometry.Body, expected: Bool) {
        #expect(body.dismissesOnOutsideClick == expected)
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
        #expect(layout.frame(for: .collapsed) == CGRect(x: -906, y: 534, width: 212, height: 28))
        #expect(layout.frame(for: .peek(.row)) == CGRect(x: -1008, y: 466, width: 416, height: 96))
        #expect(layout.frame(for: .peek(.status)).height == 86)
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

    @Test func hotZones() {
        let cutout = geometry(screen)
        let visible = CGRect(x: -1600, y: -400, width: 1600, height: 950)
        let bridged = geometry(visible)
        func flat(_ frame: CGRect, _ visible: CGRect) -> NotchGeometry {
            NotchGeometry(frame: frame, visible: visible, scale: 2, inset: 0, left: nil, right: nil)
        }
        let menu = flat(screen, visible)
        let row = flat(screen, screen)
        let above = screen.offsetBy(dx: 0, dy: screen.height)
        let short = CGRect(x: -1600, y: 540, width: 1600, height: 10)
        let cases: [(NotchGeometry, [(CGPoint, Bool)])] = [
            (cutout, [
                (CGPoint(x: -800, y: 580), true),
                (CGPoint(x: -800, y: screen.maxY), true),
                (CGPoint(x: -800, y: cutout.top), false),
                (CGPoint(x: -800, y: cutout.top - 0.5), false),
                (CGPoint(x: left.maxX, y: 580), true),
                (CGPoint(x: right.minX, y: 580), false),
                (CGPoint(x: left.maxX - 1, y: 580), false),
            ]),
            (bridged, [
                (CGPoint(x: -800, y: bridged.top + 0.5), true),
                (CGPoint(x: -800, y: bridged.top), false),
            ]),
            (menu, [
                (CGPoint(x: -834, y: 551), true),
                (CGPoint(x: -766, y: 551), false),
                (CGPoint(x: -800, y: 550), false),
            ]),
            (row, [
                (CGPoint(x: -800, y: 599), false),
                (CGPoint(x: -800, y: 599.5), true),
                (CGPoint(x: -800, y: screen.maxY), true),
            ]),
            (flat(above, above), [(CGPoint(x: -800, y: screen.maxY), false)]),
            (flat(screen, short), [(CGPoint(x: -800, y: screen.maxY), false)]),
        ]
        for (layout, samples) in cases {
            for (point, expected) in samples {
                #expect(layout.hotZoneContains(point) == expected)
            }
        }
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
            let pill = CGRect(x: -834, y: 566, width: 68, height: 28)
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

extension NotchGeometryTests {
    #if canImport(CoreGraphics)
        @Test(arguments: [true, false])
        func collapsedOutline(flat: Bool) {
            let layout = NotchGeometry(
                frame: screen, visible: screen, scale: 2,
                inset: flat ? 0 : 38, left: flat ? nil : left, right: flat ? nil : right
            )
            let rect = layout.frame(for: .collapsed)
            let shape = NotchShapeState(.collapsed, flat: flat)
            let path = NotchGeometry.outline(
                in: rect, ear: shape.ear, bottomRadius: shape.bottomRadius,
                topRadius: shape.topRadius
            )
            #expect(rect.height == 28)
            #expect(path.contains(CGPoint(x: rect.midX, y: rect.midY)))
            if flat {
                #expect(shape.ear == 0 && shape.topRadius == 12 && shape.bottomRadius == 12)
                let outsideCorners = [
                    (3.0, 3.0), (rect.width - 3.0, 3.0),
                    (3.0, rect.height - 3.0), (rect.width - 3.0, rect.height - 3.0),
                ]
                for (offsetX, offsetY) in outsideCorners {
                    #expect(!path.contains(CGPoint(x: rect.minX + offsetX, y: rect.minY + offsetY)))
                }
                let insideCorners = [
                    (4.0, 4.0), (rect.width - 4.0, 4.0),
                    (4.0, rect.height - 4.0), (rect.width - 4.0, rect.height - 4.0),
                ]
                for (offsetX, offsetY) in insideCorners {
                    #expect(path.contains(CGPoint(x: rect.minX + offsetX, y: rect.minY + offsetY)))
                }
                #expect(path.contains(CGPoint(x: rect.minX + 0.5, y: rect.midY)))
                #expect(path.contains(CGPoint(x: rect.maxX - 0.5, y: rect.midY)))
            } else {
                #expect(shape.ear == 6 && shape.topRadius == 0 && shape.bottomRadius == 10)
                #expect(path.contains(CGPoint(x: rect.minX + 3, y: rect.maxY - 0.25)))
                #expect(path.contains(CGPoint(x: rect.maxX - 3, y: rect.maxY - 0.25)))
                #expect(path.contains(CGPoint(x: rect.minX + 5, y: rect.maxY - 0.25)))
                #expect(path.contains(CGPoint(x: rect.maxX - 5, y: rect.maxY - 0.25)))
                for sampleY in [rect.minY + 0.5, rect.minY + 11, rect.maxY - 6.1] {
                    #expect(!path.contains(CGPoint(x: rect.minX + 0.5, y: sampleY)))
                    #expect(!path.contains(CGPoint(x: rect.minX + 5.5, y: sampleY)))
                    #expect(!path.contains(CGPoint(x: rect.maxX - 5.5, y: sampleY)))
                    #expect(!path.contains(CGPoint(x: rect.maxX - 0.5, y: sampleY)))
                }
                #expect(path.contains(CGPoint(x: rect.minX + 6.5, y: rect.maxY - 6.1)))
                #expect(path.contains(CGPoint(x: rect.maxX - 6.5, y: rect.maxY - 6.1)))
            }
        }
    #endif

    @Test func collapsedAlignmentAndHotZones() {
        let flush = geometry(screen)
        let flushCollapsed = flush.frame(for: .collapsed)
        #expect(flush.bridge == nil)
        #expect(flushCollapsed.maxY == flush.top && flushCollapsed.midX == flush.center)
        #expect(flush.hotZoneContains(CGPoint(x: flush.center, y: flush.top + 0.5)))
        #expect(!flush.hotZoneContains(CGPoint(x: flush.center, y: flush.top)))

        let bridged = geometry(CGRect(x: -1600, y: -400, width: 1600, height: 950))
        let bridgedCollapsed = bridged.frame(for: .collapsed)
        #expect(bridged.bridge == CGRect(x: -900, y: 550, width: 200, height: 12))
        #expect(bridgedCollapsed == CGRect(x: -906, y: 522, width: 212, height: 28))
        #expect(bridgedCollapsed.maxY == bridged.bridge?.minY)
        #expect(bridgedCollapsed.midX == bridged.center)
        #expect(bridged.hotZoneContains(CGPoint(x: bridged.center, y: bridged.top + 0.5)))
        #expect(!bridged.hotZoneContains(CGPoint(x: bridged.center, y: bridged.top)))

        let flat = NotchGeometry(frame: screen, visible: screen, scale: 2,
                                 inset: 0, left: nil, right: nil)
        let flatCollapsed = flat.frame(for: .collapsed)
        #expect(flat.bridge == nil)
        #expect(flatCollapsed.maxY == flat.top && flatCollapsed.midX == flat.center)
        #expect(flat.hotZoneContains(CGPoint(x: flatCollapsed.minX, y: screen.maxY)))
        #expect(!flat.hotZoneContains(CGPoint(x: flatCollapsed.maxX, y: screen.maxY)))
        #expect(!flat.hotZoneContains(CGPoint(x: flat.center, y: screen.maxY - 1)))
    }

    @Test(arguments: [1.0, 1.25, 1.5, 2, 3])
    func collapsedConstrainedAndScaled(scale: CGFloat) {
        let short = geometry(CGRect(x: 20, y: 30, width: 280, height: 30), scale: scale)
        #expect(short.constrained)
        #expect(short.frame(for: .collapsed).height == short.available.height)
        let narrow = geometry(CGRect(x: 20, y: 30, width: 80, height: 240), scale: scale)
        #expect(narrow.constrained)
        #expect(narrow.frame(for: .collapsed).size == CGSize(width: 48, height: 28))
        let fractional = CGRect(x: -1456.3, y: -387.9, width: 1380.7, height: 898.8)
        let notched = geometry(fractional, scale: scale)
        let flat = NotchGeometry(frame: screen, visible: fractional, scale: scale,
                                 inset: 0, left: nil, right: nil)
        let tolerance = 0.501 / scale
        for layout in [notched, flat] {
            let collapsed = layout.frame(for: .collapsed)
            #expect(abs(collapsed.maxY - layout.top) <= tolerance)
            #expect(abs(collapsed.height - 28) <= 1 / scale + 0.0001)
            for edge in [collapsed.minX, collapsed.maxX, collapsed.minY, collapsed.maxY] {
                #expect(abs(edge * scale - (edge * scale).rounded()) < 0.0001)
            }
        }
    }
}
