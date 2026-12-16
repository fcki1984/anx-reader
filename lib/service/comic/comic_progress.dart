/// The stored page is one-based. Fraction tracks the viewport within a long
/// page and is independent of device width and orientation.
class ComicProgress {
  const ComicProgress({this.page = 1, this.total = 0, this.fraction = 0});

  final int page;
  final int total;
  final double fraction;

  double get percentage => total < 1 ? 0 : (page / total).clamp(0, 1);

  String encode() =>
      'cbz:1:$page:$total:${(fraction.clamp(0, 1) * 1000000).round()}';

  static ComicProgress parse(String location) {
    final parts = location.split(':');
    if (parts.length != 5 || parts[0] != 'cbz' || parts[1] != '1') {
      return const ComicProgress();
    }
    final page = int.tryParse(parts[2]);
    final total = int.tryParse(parts[3]);
    final fraction = int.tryParse(parts[4]);
    if (page == null ||
        total == null ||
        fraction == null ||
        page < 1 ||
        total < page ||
        fraction < 0 ||
        fraction > 1000000) {
      return const ComicProgress();
    }
    return ComicProgress(
        page: page, total: total, fraction: fraction / 1000000);
  }
}
