public enum ComparisonLayout {
    public static let spacing = 12.0

    public static func columns(count: Int, width: Double) -> Int {
        guard (2 ... 3).contains(count),
              width >= Double(count) * 280 + Double(count - 1) * spacing else { return 1 }
        return count
    }

    public static func wellHeight(available: Double, phone: Bool) -> Double {
        phone ? min(440, max(220, available * 0.42)) : min(500, max(240, available * 0.54))
    }
}
