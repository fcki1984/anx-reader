import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/service/comic/comic_archive.dart';
import 'package:anx_reader/service/reading_cache.dart';
import 'package:anx_reader/utils/ui/status_bar.dart';
import 'package:flutter/material.dart';
import 'package:scrollable_positioned_list/scrollable_positioned_list.dart';

import 'comic_images.dart';

enum _Mode { ltr, rtl, strip }

const _defaultMode = 'comicDefaultMode';
const _defaultWidth = 'comicDefaultWidth';

_Mode get _preferredMode =>
    _Mode.values.asNameMap()[Prefs().prefs.getString(_defaultMode)] ??
    _Mode.ltr;
int get _preferredWidth =>
    (Prefs().prefs.getInt(_defaultWidth) ?? 100).clamp(60, 100);

/// A null book edits the defaults. Existing per-volume mode keys from 2.0.0
/// remain in place and the two overrides are independent.
class ComicSettings extends StatefulWidget {
  const ComicSettings({super.key, this.book, this.onChange});
  final Book? book;
  final VoidCallback? onChange;

  @override
  State<ComicSettings> createState() => _ComicSettingsState();
}

String _modeFor(Book book) =>
    'localReadingCache.comicMode.${cacheBookHash(book)}';
String _widthFor(Book book) =>
    'localReadingCache.comicWidth.${cacheBookHash(book)}';

class _ComicSettingsState extends State<ComicSettings> {
  final prefs = Prefs().prefs;
  late final book = widget.book;
  late final modeKey = book == null ? _defaultMode : _modeFor(book!);
  late final widthKey = book == null ? _defaultWidth : _widthFor(book!);
  int? _pending;

  void changed() {
    setState(() => _pending = null);
    widget.onChange?.call();
  }

  @override
  Widget build(BuildContext context) {
    final l = L10n.of(context);
    final mode =
        _Mode.values.asNameMap()[prefs.getString(modeKey)] ?? _preferredMode;
    final width =
        (_pending ?? prefs.getInt(widthKey) ?? _preferredWidth).clamp(60, 100);
    return Padding(
        padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 12),
        child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(l.comicReadingDefaults,
                  style: Theme.of(context).textTheme.titleLarge),
              if (book == null) ...[
                const SizedBox(height: 16),
                ExcludeSemantics(
                    child: SizedBox(
                        height: 120,
                        child: ColoredBox(
                          color: Theme.of(context)
                              .colorScheme
                              .surfaceContainerHighest,
                          child: Center(
                              child: FractionallySizedBox(
                            widthFactor: width / 100,
                            child: ColoredBox(
                                color: Theme.of(context).colorScheme.surface,
                                child: Flex(
                                    direction: mode == _Mode.strip
                                        ? Axis.vertical
                                        : Axis.horizontal,
                                    textDirection: mode == _Mode.rtl
                                        ? TextDirection.rtl
                                        : TextDirection.ltr,
                                    children: [
                                      for (final number in [1, 2])
                                        Expanded(
                                            child: Container(
                                          margin: const EdgeInsets.all(4),
                                          alignment: Alignment.center,
                                          decoration: BoxDecoration(
                                              color: number == 1
                                                  ? Theme.of(context)
                                                      .colorScheme
                                                      .primaryContainer
                                                  : null,
                                              border: Border.all(
                                                  color: Theme.of(context)
                                                      .colorScheme
                                                      .outlineVariant),
                                              borderRadius:
                                                  BorderRadius.circular(4)),
                                          child: Text('$number',
                                              style: Theme.of(context)
                                                  .textTheme
                                                  .titleLarge),
                                        )),
                                    ])),
                          )),
                        ))),
              ],
              const SizedBox(height: 16),
              SegmentedButton<_Mode>(
                  showSelectedIcon: false,
                  segments: [
                    ButtonSegment(
                        value: _Mode.ltr, label: Text(l.comicReadLtr)),
                    ButtonSegment(
                        value: _Mode.rtl, label: Text(l.comicReadRtl)),
                    ButtonSegment(
                        value: _Mode.strip, label: Text(l.comicReadStrip))
                  ],
                  selected: {mode},
                  onSelectionChanged: (v) {
                    prefs.setString(modeKey, v.single.name);
                    changed();
                  }),
              const SizedBox(height: 20),
              Row(children: [
                Expanded(child: Text(l.comicWidth)),
                Text('$width%')
              ]),
              Slider(
                  min: 60,
                  max: 100,
                  divisions: 40,
                  value: width.toDouble(),
                  onChanged: (v) => setState(() => _pending = v.round()),
                  onChangeEnd: (v) {
                    prefs.setInt(widthKey, v.round());
                    changed();
                  }),
              if (book == null)
                Text(l.comicDefaultInfo,
                    style: Theme.of(context).textTheme.bodySmall)
              else
                TextButton.icon(
                    onPressed: !prefs.containsKey(modeKey) &&
                            !prefs.containsKey(widthKey)
                        ? null
                        : () {
                            prefs.remove(modeKey);
                            prefs.remove(widthKey);
                            changed();
                          },
                    icon: const Icon(Icons.restore),
                    label: Text(l.comicUseDefaults)),
            ]));
  }
}

const _bar = Color(0xff161c1b);
const _mint = Color(0xff96d6bd);

class ComicReadingPage extends StatefulWidget {
  const ComicReadingPage({
    super.key,
    required this.book,
    required this.onProgress,
    this.initialPage = 1,
    this.initialFraction = 0,
  });

  final Book book;
  final void Function(int page, int total, double fraction) onProgress;
  final int initialPage;
  final double initialFraction;

  @override
  State<ComicReadingPage> createState() => _ComicReadingPageState();
}

class _ComicReadingPageState extends State<ComicReadingPage> {
  late final _modeKey = _modeFor(widget.book);
  late final _widthKey = _widthFor(widget.book);
  late int _width;
  void _readPreferences() {
    _mode = _Mode.values.asNameMap()[Prefs().prefs.getString(_modeKey)] ??
        _preferredMode;
    _width =
        (Prefs().prefs.getInt(_widthKey) ?? _preferredWidth).clamp(60, 100);
  }

  void _configure() {
    showModalBottomSheet<void>(
        context: context,
        useSafeArea: true,
        isScrollControlled: true,
        builder: (_) => SafeArea(
            child: SingleChildScrollView(
                child: ComicSettings(
                    book: widget.book,
                    onChange: () {
                      if (!mounted) return;
                      setState(() {
                        _readPreferences();
                        _revision++;
                      });
                    }))));
  }

  late _Mode _mode;
  ComicImages? _images;
  bool _failed = false;
  final _controls = ValueNotifier(false);
  late int _page;
  double _fraction = 0;
  int? _preview;
  (int, double)? _reported;
  int _revision = 0;

  bool get _strip => _mode == _Mode.strip;
  int get _direction => _mode == _Mode.rtl ? -1 : 1;

  @override
  void initState() {
    super.initState();
    hideStatusBar();
    _readPreferences();
    _open();
  }

  Future<void> _open() async {
    if (_failed) setState(() => _failed = false);
    try {
      final archive = await ComicArchive.open(widget.book.fileFullPath);
      if (!mounted) {
        await archive.close();
        return;
      }
      setState(() {
        _images = ComicImages(archive, onLoad: () {
          // A fast scroll can stop on a placeholder before its real height
          // is known. Remeasure the strip when the image finishes loading.
          if (mounted && _strip) setState(() {});
        });
        _page = widget.initialPage.clamp(1, archive.length);
        // Paged views show the whole page but retain its strip bookmark.
        _fraction = _page == widget.initialPage
            ? widget.initialFraction.clamp(0, 1)
            : 0;
      });
    } catch (_) {
      if (mounted) setState(() => _failed = true);
    }
  }

  @override
  void dispose() {
    _controls.dispose();
    _images?.dispose();
    showStatusBar();
    super.dispose();
  }

  void _progress(int page, double fraction) {
    if (!mounted) return;
    if (_page != page) setState(() => _page = page);
    _fraction = fraction;
    // Keep the toolbar on the actual page, but never persist a placeholder
    // or a broken image over the last readable position.
    if (_images!.imageAt(page - 1) == null || _reported == (page, fraction)) {
      return;
    }
    _reported = (page, fraction);
    widget.onProgress(page, _images!.length, fraction);
    if (!_strip && page < _images!.length) _images!.request(page);
  }

  void _go(int page) {
    if (page < 1 || page > _images!.length) return;
    setState(() {
      if (page != _page) _fraction = 0;
      _page = page;
      _preview = null;
      _revision++;
    });
  }

  Future<void> _jump(L10n l, int total) async {
    final form = GlobalKey<FormState>();
    var input = '$_page';
    final target = await showDialog<int>(
      context: context,
      builder: (context) {
        void submit() {
          if (form.currentState!.validate()) {
            Navigator.pop(context, int.parse(input));
          }
        }

        return AlertDialog(
          scrollable: true,
          title: Text(l.comicJumpToPage),
          content: Form(
            key: form,
            child: TextFormField(
              autofocus: true,
              selectAllOnFocus: true,
              initialValue: input,
              keyboardType: TextInputType.number,
              textInputAction: TextInputAction.go,
              decoration: InputDecoration(
                suffixText: '/ $total',
                errorMaxLines: 3,
                hintText: l.comicJumpToPage,
              ),
              onChanged: (value) => input = value.trim(),
              onFieldSubmitted: (_) => submit(),
              validator: (_) {
                final page = int.tryParse(input, radix: 10);
                return page != null && page >= 1 && page <= total
                    ? null
                    : l.comicPageRange(total);
              },
            ),
          ),
          actions: [
            TextButton(
                onPressed: () => Navigator.pop(context),
                child: Text(l.commonCancel)),
            FilledButton(onPressed: submit, child: Text(l.comicJump)),
          ],
        );
      },
    );
    if (mounted && target != null && target != _page) _go(target);
  }

  @override
  Widget build(BuildContext context) {
    final l = L10n.of(context);
    final images = _images;
    final theme = Theme.of(context);
    return Theme(
      data: theme.copyWith(
        colorScheme: const ColorScheme.dark(primary: _mint, surface: _bar),
        iconTheme: const IconThemeData(color: Colors.white),
        textTheme: theme.textTheme
            .apply(bodyColor: Colors.white, displayColor: Colors.white),
      ),
      child: Scaffold(
        resizeToAvoidBottomInset: false,
        backgroundColor: const Color(0xff121715),
        body: SafeArea(
          child: ValueListenableBuilder<bool>(
              valueListenable: _controls,
              child: RepaintBoundary(
                  child: images == null
                      ? Center(
                          child: _failed
                              ? _Problem(
                                  message: l.comicOpenError,
                                  action: l.commonRetry,
                                  onPressed: _open)
                              : const CircularProgressIndicator())
                      : LayoutBuilder(builder: (context, constraints) {
                          final size = constraints.biggest;
                          return _ComicViewport(
                            key: ValueKey((_revision, size)),
                            images: images,
                            size: size,
                            width: size.width * _width / 100,
                            initialPage: _page,
                            initialFraction: _fraction,
                            strip: _strip,
                            onToggle: () => _controls.value = !_controls.value,
                            onTurn: (step) => _go(_page + step * _direction),
                            onSkip: _go,
                            onProgress: _progress,
                          );
                        })),
              builder: (context, visible, viewport) =>
                  Stack(fit: StackFit.expand, children: [
                    viewport!,
                    if (visible || _failed)
                      Positioned(
                          top: 0,
                          left: 0,
                          right: 0,
                          child: ColoredBox(
                            color: _bar,
                            child: Padding(
                              padding: const EdgeInsets.fromLTRB(4, 4, 18, 4),
                              child: Row(children: [
                                const BackButton(color: Colors.white),
                                const SizedBox(width: 4),
                                Expanded(
                                    child: Text(widget.book.title,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: const TextStyle(
                                            fontWeight: FontWeight.w500,
                                            fontSize: 16))),
                                if (images != null)
                                  IconButton(
                                      tooltip: l.comicReadingDefaults,
                                      onPressed: _configure,
                                      icon: const Icon(Icons.tune)),
                              ]),
                            ),
                          )),
                    if (visible && images != null)
                      Positioned(
                          bottom: 0,
                          left: 0,
                          right: 0,
                          child: StatefulBuilder(
                              builder: (_, update) =>
                                  _tray(l, images.length, update))),
                  ])),
        ),
      ),
    );
  }

  Widget _tray(L10n l, int total, StateSetter update) {
    Widget stepButton(int step) {
      final delta = step * _direction;
      return IconButton(
        tooltip: delta > 0 ? l.pdfNextPage : l.pdfPrevPage,
        icon: Icon(step > 0 ? Icons.chevron_right : Icons.chevron_left),
        onPressed: _page + delta > 0 && _page + delta <= total
            ? () => _go(_page + delta)
            : null,
      );
    }

    final page = _preview ?? _page;
    return ColoredBox(
      color: _bar,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(10, 0, 10, 8),
        child: Directionality(
          textDirection: TextDirection.ltr,
          child: Row(children: [
            stepButton(-1),
            Expanded(
                child: Directionality(
              textDirection:
                  _direction == 1 ? TextDirection.ltr : TextDirection.rtl,
              child: Slider(
                min: 1,
                divisions: total > 1 ? total - 1 : null,
                max: total.toDouble(),
                value: page.toDouble(),
                semanticFormatterCallback: (v) =>
                    l.shelfComicPages(v.round(), total),
                activeColor: _mint,
                inactiveColor: const Color(0xff4b5c55),
                onChanged: total == 1
                    ? null
                    : (v) => update(() => _preview = v.round()),
                onChangeEnd: (v) {
                  if (v.round() == _page) {
                    update(() => _preview = null);
                  } else {
                    _go(v.round());
                  }
                },
              ),
            )),
            ConstrainedBox(
              constraints: BoxConstraints(
                  maxWidth: MediaQuery.sizeOf(context).width * .34),
              child: TextButton(
                onPressed: total == 1 ? null : () => _jump(l, total),
                child: FittedBox(
                  fit: BoxFit.scaleDown,
                  child: Text('$page / $total',
                      semanticsLabel: total == 1
                          ? l.shelfComicPages(page, total)
                          : '${l.comicJumpToPage}, ${l.shelfComicPages(page, total)}'),
                ),
              ),
            ),
            stepButton(1),
          ]),
        ),
      ),
    );
  }
}

/// Re-created on an explicit jump or a size change. A strip keeps its own
/// scroll position during ordinary reading, even as the page counter updates.
class _ComicViewport extends StatefulWidget {
  const _ComicViewport({
    required super.key,
    required this.images,
    required this.size,
    required this.width,
    required this.initialPage,
    required this.initialFraction,
    required this.strip,
    required this.onToggle,
    required this.onTurn,
    required this.onSkip,
    required this.onProgress,
  });
  final ComicImages images;
  final Size size;
  final double width;
  final int initialPage;
  final double initialFraction;
  final bool strip;
  final VoidCallback onToggle;
  final ValueChanged<int> onTurn;
  final ValueChanged<int> onSkip;
  final void Function(int, double) onProgress;

  @override
  State<_ComicViewport> createState() => _ComicViewportState();
}

class _ComicViewportState extends State<_ComicViewport> {
  final _zoom = TransformationController();
  final _positions = ItemPositionsListener.create();
  late final int _index = widget.initialPage - 1;
  late final ComicFrame _first = widget.images.request(_index);
  Timer? _single;
  bool _secondTap = false;
  Offset _tap = Offset.zero;
  Offset? _start;
  Offset _drag = Offset.zero;
  bool _zoomed = false;

  @override
  void initState() {
    super.initState();
    _zoom.addListener(_scaleChanged);
    _positions.itemPositions.addListener(_scrolled);
    _first.addListener(_ready);
    if (_first.loaded) _ready();
  }

  void _ready() {
    if (!widget.strip) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) widget.onProgress(_index + 1, widget.initialFraction);
      });
    }
    setState(() {});
  }

  void _scrolled() {
    for (final item in _positions.itemPositions.value) {
      if (item.itemLeadingEdge <= 0 && item.itemTrailingEdge > 0) {
        final fraction = -item.itemLeadingEdge /
            (item.itemTrailingEdge - item.itemLeadingEdge);
        widget.onProgress(item.index + 1, fraction);
        return;
      }
    }
  }

  @override
  void dispose() {
    _single?.cancel();
    _first.removeListener(_ready);
    _positions.itemPositions.removeListener(_scrolled);
    _zoom.dispose();
    super.dispose();
  }

  void _scaleChanged() {
    final zoomed = _zoom.value.getMaxScaleOnAxis() > 1.001;
    if (_zoomed != zoomed) setState(() => _zoomed = zoomed);
  }

  void _doubleTap() {
    _zoom.value = _zoomed
        ? Matrix4.identity()
        : (Matrix4.identity()
          ..translateByDouble(-_tap.dx, -_tap.dy, 0, 1)
          ..scaleByDouble(2, 2, 1, 1));
  }

  void _tapDown(PointerDownEvent event) {
    // Reserve a nearby second tap on contact so holding it past the
    // deadline never flashes the toolbar.
    _secondTap = (_single?.isActive ?? false) &&
        (event.localPosition - _tap).distance <= kDoubleTapSlop;
    if (_secondTap) _single!.cancel();
    _tap = event.localPosition;
  }

  void _tapUp(TapUpDetails event) {
    if (_secondTap) {
      _doubleTap();
      return;
    }
    _single?.cancel();
    final x = event.localPosition.dx / widget.size.width;
    if (!widget.strip && !_zoomed && (x < .27 || x > .73)) {
      _single = Timer(kDoubleTapTimeout, () => widget.onTurn(x < .27 ? -1 : 1));
    } else {
      _single = Timer(const Duration(milliseconds: 200), widget.onToggle);
    }
  }

  @override
  Widget build(BuildContext context) {
    if (!_first.loaded) return const Center(child: CircularProgressIndicator());
    return Listener(
      onPointerDown: _tapDown,
      child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTapUp: _tapUp,
          child: InteractiveViewer(
            transformationController: _zoom,
            maxScale: 5,
            onInteractionStart: (event) {
              _drag = Offset.zero;
              _start = !_zoomed && !widget.strip && event.pointerCount == 1
                  ? event.localFocalPoint
                  : null;
            },
            onInteractionUpdate: (event) {
              if (_zoomed || event.pointerCount > 1) _start = null;
              if (_start != null) _drag = event.localFocalPoint - _start!;
            },
            onInteractionEnd: (event) {
              if (_start == null || _zoomed) return;
              _start = null;
              if (_drag.dx.abs() > 40 && _drag.dx.abs() > _drag.dy.abs()) {
                widget.onTurn(_drag.dx < 0 ? 1 : -1);
              }
            },
            child: widget.strip
                ? _strip()
                : Center(child: _picture(_index, _first)),
          )),
    );
  }

  Widget _strip() {
    final image = _first.image;
    final ratio = image == null ? 1 : image.height / image.width;
    return ScrollablePositionedList.builder(
      initialScrollIndex: _index,
      initialAlignment:
          -widget.initialFraction * ratio * widget.width / widget.size.height,
      itemCount: widget.images.length,
      itemPositionsListener: _positions,
      physics: _zoomed
          ? const NeverScrollableScrollPhysics()
          : const ClampingScrollPhysics(),
      itemBuilder: (context, index) {
        final frame = widget.images.request(index);
        return ListenableBuilder(
          listenable: frame,
          builder: (context, _) => ConstrainedBox(
            constraints: BoxConstraints(
                minHeight:
                    index == widget.images.length - 1 ? widget.size.height : 0),
            child: Align(
                alignment: Alignment.topCenter, child: _picture(index, frame)),
          ),
        );
      },
    );
  }

  Widget _picture(int index, ComicFrame frame) {
    final image = frame.image;
    if (image != null) {
      return RawImage(
        image: image,
        width: widget.width,
        height: widget.strip
            ? widget.width * image.height / image.width
            : widget.size.height,
        fit: BoxFit.contain,
      );
    }
    final l = L10n.of(context);
    final next = index + 1 < widget.images.length;
    return SizedBox(
      height: widget.size.height,
      child: Center(
          child: frame.loaded
              ? _Problem(
                  message: l.comicPageError,
                  action: next
                      ? l.comicSkipPage
                      : (index > 0
                          ? l.pdfPrevPage
                          : MaterialLocalizations.of(context)
                              .backButtonTooltip),
                  onPressed: () {
                    if (next || index > 0) {
                      widget.onSkip(next ? index + 2 : index);
                    } else {
                      Navigator.maybePop(context);
                    }
                  },
                )
              : const CircularProgressIndicator()),
    );
  }
}

class _Problem extends StatelessWidget {
  const _Problem(
      {required this.message, required this.action, required this.onPressed});
  final String message;
  final String action;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    return SingleChildScrollView(
      padding: const EdgeInsets.all(16),
      child: Column(mainAxisSize: MainAxisSize.min, children: [
        const Icon(Icons.broken_image_outlined, size: 38, color: _mint),
        const SizedBox(height: 8),
        Text(message, textAlign: TextAlign.center),
        TextButton(onPressed: onPressed, child: Text(action)),
      ]),
    );
  }
}
