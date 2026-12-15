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

    @Test func cameraAndMenuBar() {
        let layout = geometry(screen)
        #expect(layout.frame(for: .collapsed) == CGRect(x: -906, y: 540, width: 212, height: 22))
        #expect(layout.frame(for: .peek) == CGRect(x: -986, y: 462, width: 372, height: 100))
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
            let pill = CGRect(x: -834, y: 570, width: 68, height: 24)
            #expect(layout.frame(for: .collapsed) == pill)
            #expect(layout.frame(for: .wide).maxY == pill.maxY)
        }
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
