/// A Web turn can expose the selection, five initial search hits, then up
/// to twelve tool calls returning at most fifty annotations each. Keep the
/// previous aggregate allowance for excerpt text even with more short rows.
abstract final class WebCitationLimits {
  static const count = 1 + 5 + 12 * 50;
  static const excerpt = 8192;
  static const totalExcerpt = 160 * excerpt;
}
