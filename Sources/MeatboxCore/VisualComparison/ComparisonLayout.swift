public enum ComparisonLayout {
    public static let spacing = 12.0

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
}
