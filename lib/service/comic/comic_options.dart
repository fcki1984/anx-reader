/// A volume overrides only the settings actually edited for this book.
abstract interface class ComicOptions {
  bool get canEdit;
  bool get hasOverrides;
  String get mode;
  String get layout;
  int get width;
  bool get trim;
  Future<void> save(Map<String, dynamic>? patch);
}
