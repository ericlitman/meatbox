public enum ComparisonLayout {
    public static let spacing = 12.0
    public static let pairImageMaxWidth = 800.0

    public static func requiredWidth(count: Int) -> Double {
        Double(max(0, count)) * 280 + Double(max(0, count - 1)) * spacing
    }

    public static func columns(count: Int, width: Double) -> Int {
        guard count > 1,
              width >= requiredWidth(count: count) else { return 1 }
        return count
    }

    public static func wellHeight(available: Double, phone: Bool) -> Double {
        phone ? min(440, max(220, available * 0.42)) : min(500, max(240, available * 0.54))
    }

    public static func pairImageSize(
        containerWidth: Double, aspectRatio: Double, availableHeight: Double?, phone: Bool
    ) -> PixelSize {
        let ratio = aspectRatio.isFinite && aspectRatio > 0 ? aspectRatio : 1.6
        let widthLimit = max(0, containerWidth)
        let maxWidth = phone ? widthLimit : min(widthLimit, pairImageMaxWidth)
        let idealHeight = maxWidth / ratio
        let heightCap = availableHeight.map { max(phone ? 180 : 200, $0) }
            ?? (phone ? 440 : 560)
        let height = min(idealHeight, heightCap)
        return PixelSize(width: min(maxWidth, height * ratio), height: height)
    }

    public static func macInspectorSize(
        source: PixelSize?, visible: PixelSize?, chrome: PixelSize
    ) -> PixelSize {
        let ideal = if let source, source.valid {
            PixelSize(width: max(480, source.width + chrome.width),
                      height: max(540, source.height + chrome.height))
        } else {
            PixelSize(width: 1280, height: 840)
        }
        guard let visible, visible.valid else { return ideal }
        let maxWidth = visible.width > 48 ? visible.width - 48 : visible.width
        let maxHeight = visible.height > 48 ? visible.height - 48 : visible.height
        return PixelSize(width: min(maxWidth, ideal.width), height: min(maxHeight, ideal.height))
    }

    public static func readableInspectZoom(
        source: PixelSize, viewport: PixelSize, minimumFraction: Double = 0.6
    ) -> Double {
        guard source.valid, viewport.valid, minimumFraction > 0, minimumFraction.isFinite else {
            return 1
        }
        let fillScale = max(viewport.width / source.width, viewport.height / source.height)
        return fillScale >= minimumFraction ? 1 : minimumFraction / fillScale
    }
}
