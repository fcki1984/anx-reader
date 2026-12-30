import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/service/comic/comic_archive.dart';
import 'package:anx_reader/service/comic/comic_options.dart';
import 'package:anx_reader/service/reading_cache.dart';
import 'package:anx_reader/utils/ui/status_bar.dart';
import 'package:anx_reader/widgets/reading_page/reader_drawer.dart';
import 'package:anx_reader/widgets/reading_page/reader_route.dart';
import 'package:anx_reader/widgets/reading_page/reader_panel.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:scrollable_positioned_list/scrollable_positioned_list.dart';

import 'comic_images.dart';

enum _Mode { ltr, rtl, strip }

enum _Layout { single, split, pair }

const _defaultMode = 'comicDefaultMode';
const _defaultWidth = 'comicDefaultWidth';
const _defaultTrim = 'comicDefaultTrim';
const _defaultLayout = 'comicDefaultLayout';

class _LocalOptions implements ComicOptions {
  _LocalOptions(this.book);
  final Book? book;
  final _prefs = Prefs().prefs;
  static const _defaults = {
    'mode': _defaultMode,
    'width': _defaultWidth,
    'trim': _defaultTrim,
    'layout': _defaultLayout,
  };
  late final _keys = book == null
      ? _defaults
      : {
          'mode': _modeFor(book!),
          'width': _widthFor(book!),
          'trim': _trimFor(book!),
          'layout': _layoutFor(book!),
        };
  @override
  bool get canEdit => true;
  @override
  bool get hasOverrides => _keys.values.any(_prefs.containsKey);
  @override
  String get mode => _name('mode', _Mode.values.asNameMap(), _Mode.ltr);
  @override
  String get layout =>
      _name('layout', _Layout.values.asNameMap(), _Layout.single);
  String _name<T extends Enum>(
          String key, Map<String, T> choices, T fallback) =>
      (choices[_prefs.getString(_keys[key]!)] ??
              choices[_prefs.getString(_defaults[key]!)] ??
              fallback)
          .name;
  @override
  int get width =>
      (_prefs.getInt(_keys['width']!) ?? _prefs.getInt(_defaultWidth) ?? 100)
          .clamp(20, 100);
  @override
  bool get trim =>
      _prefs.getBool(_keys['trim']!) ?? _prefs.getBool(_defaultTrim) ?? false;
  @override
  Future<void> save(Map<String, dynamic>? patch) async {
    if (patch == null) {
      await Future.wait(_keys.values.map(_prefs.remove));
      return;
    }
    final entry = patch.entries.single;
    final key = _keys[entry.key]!;
    switch (entry.value) {
      case final bool value:
        await _prefs.setBool(key, value);
      case final int value:
        await _prefs.setInt(key, value);
      case final String value:
        await _prefs.setString(key, value);
    }
  }
}

/// SettingsPageBody supplies a Cupertino scaffold on phones. The in-reader
/// sheet already supplies both Material and a scrollable viewport.
class ComicDefaultsPage extends StatelessWidget {
  const ComicDefaultsPage({super.key});

  @override
  Widget build(BuildContext context) => const Material(
        type: MaterialType.transparency,
        child: SingleChildScrollView(child: ComicSettings()),
      );
}

/// A null book edits the defaults. Existing per-volume mode keys from 2.0.0
/// remain in place and each override is independent.
class ComicSettings extends StatefulWidget {
  const ComicSettings(
      {super.key,
      this.book,
      this.onChange,
      this.options,
      this.defaults = false});
  final ComicOptions? options;
  final bool defaults;
  final Book? book;
  final VoidCallback? onChange;

  @override
  State<ComicSettings> createState() => _ComicSettingsState();
}

String _modeFor(Book book) =>
    'localReadingCache.comicMode.${cacheBookHash(book)}';
String _widthFor(Book book) =>
    'localReadingCache.comicWidth.${cacheBookHash(book)}';
String _layoutFor(Book book) =>
    'localReadingCache.comicLayout.${cacheBookHash(book)}';

String _trimFor(Book book) =>
    'localReadingCache.comicTrim.${cacheBookHash(book)}';

class _ComicSettingsState extends State<ComicSettings> {
  late final options = widget.options ?? _LocalOptions(widget.book);
  bool get defaults =>
      widget.options == null ? widget.book == null : widget.defaults;
  int? _pending;
  bool _saving = false;

  Future<void> change(Map<String, dynamic>? patch) async {
    if (_saving) return;
    if (widget.options != null) setState(() => _saving = true);
    final onChange = widget.onChange;
    await options.save(patch);
    if (options.canEdit) onChange?.call();
    if (mounted) {
      setState(() {
        _pending = null;
        _saving = false;
      });
    }
  }

  @override
  Widget build(BuildContext context) =>
      AbsorbPointer(absorbing: _saving, child: _controls(context));

  Widget _controls(BuildContext context) {
    final l = L10n.of(context);
    if (!options.canEdit) {
      return Padding(
          padding: const EdgeInsets.all(24),
          child: Text(l.onlineReadingChanged));
    }
    final mode = _Mode.values.byName(options.mode);
    final width = _pending ?? options.width;
    return Padding(
        padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 12),
        child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: [
              // Windows already labels the defaults pane in its app bar.
              if (!defaults ||
                  Theme.of(context).platform != TargetPlatform.windows)
                Text(l.comicReadingDefaults,
                    style: Theme.of(context).textTheme.titleLarge),
              if (defaults) ...[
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
                    change({'mode': v.single.name});
                  }),
              if (mode != _Mode.strip) ...[
                const SizedBox(height: 12),
                SegmentedButton<_Layout>(
                  showSelectedIcon: false,
                  segments: [
                    ButtonSegment(
                        value: _Layout.single, label: Text(l.comicSinglePage)),
                    ButtonSegment(
                        value: _Layout.split, label: Text(l.comicSplitSpreads)),
                    ButtonSegment(
                        value: _Layout.pair, label: Text(l.comicPairedPages)),
                  ],
                  selected: {_Layout.values.byName(options.layout)},
                  onSelectionChanged: (v) {
                    change({'layout': v.single.name});
                  },
                ),
              ],
              SwitchListTile.adaptive(
                  contentPadding: EdgeInsets.zero,
                  title: Text(l.comicTrim),
                  subtitle: Text(l.comicTrimInfo),
                  value: options.trim,
                  onChanged: (v) {
                    change({'trim': v});
                  }),
              Row(children: [
                Expanded(child: Text(l.comicWidth)),
                Text('$width%')
              ]),
              Slider(
                  min: 20,
                  max: 100,
                  divisions: 80,
                  value: width.toDouble(),
                  onChanged: (v) => setState(() => _pending = v.round()),
                  onChangeEnd: (v) {
                    change({'width': v.round()});
                  }),
              if (defaults)
                Text(l.comicDefaultInfo,
                    style: Theme.of(context).textTheme.bodySmall)
              else
                TextButton.icon(
                    onPressed: options.hasOverrides ? () => change(null) : null,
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
    required Book this.book,
    required void Function(int, int, double) this.onProgress,
    this.initialPage = 1,
    this.initialFraction = 0,
  })  : pages = null,
        options = null,
        title = null,
        onClose = null,
        onOnlineProgress = null;

  const ComicReadingPage.online({
    super.key,
    required ComicPages this.pages,
    required ComicOptions this.options,
    required String this.title,
    required VoidCallback this.onClose,
    required this.initialPage,
    required this.initialFraction,
    required void Function(int, double, double, bool) this.onOnlineProgress,
  })  : book = null,
        onProgress = null;

  final Book? book;
  final ComicPages? pages;
  final ComicOptions? options;
  final String? title;
  final VoidCallback? onClose;
  final void Function(int page, double fraction, double percentage, bool moved)?
      onOnlineProgress;
  final void Function(int page, int total, double fraction)? onProgress;
  final int initialPage;
  final double initialFraction;

  @override
  State<ComicReadingPage> createState() => _ComicReadingPageState();
}

typedef _Turn = ({int page, bool second, int? partner});

class _ComicReadingPageState extends State<ComicReadingPage>
    with SingleTickerProviderStateMixin {
  late final _options = widget.options ?? _LocalOptions(widget.book);
  bool get _online => widget.pages != null;
  late final _halfKey =
      'localReadingCache.comicSecondHalf.${cacheBookHash(widget.book!)}';
  late int _width;
  late _Layout _pageLayout;
  bool _second = false;
  bool _moved = false;
  bool _showWholeSpread = false;
  void _readPreferences() {
    _mode = _Mode.values.byName(_options.mode);
    _width = _options.width;
    _pageLayout = _Layout.values.byName(_options.layout);
  }

  void _configure() {
    showReaderSheet<void>(
        context: context,
        sheetAnimationStyle: MediaQuery.disableAnimationsOf(context)
            ? AnimationStyle.noAnimation
            : null,
        useSafeArea: true,
        isScrollControlled: true,
        builder: (_) => SafeArea(
            child: SingleChildScrollView(
                child: ComicSettings(
                    book: widget.book,
                    options: widget.options,
                    onChange: () {
                      if (!mounted) return;
                      setState(() {
                        _readPreferences();
                        final old = _images!;
                        if (old.trim != _options.trim) {
                          _images = _createImages(old.archive);
                          old.dispose(closeArchive: false);
                        }
                        _revision++;
                      });
                    }))));
  }

  late _Mode _mode;
  ComicImages? _images;
  bool _failed = false;
  bool _closed = false;
  late final _bars = AnimationController(
      vsync: this, duration: const Duration(milliseconds: 140));
  final _controls = ValueNotifier(false);

  void _showControls(bool show) {
    _controls.value = show;
    if (!show) _preview = null;
    if (MediaQuery.disableAnimationsOf(context)) {
      _bars.value = show ? 1 : 0;
    } else if (show) {
      _bars.forward();
    } else {
      _bars.reverse();
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (MediaQuery.disableAnimationsOf(context) && _bars.isAnimating) {
      _bars.value = _controls.value ? 1 : 0;
    }
  }

  late int _page;
  double _fraction = 0;
  int? _preview;
  (int, double)? _reported;
  int _revision = 0;

  bool get _strip => _mode == _Mode.strip;
  bool get _split => !_strip && _pageLayout == _Layout.split;
  // Fixed pairs (2,3), (4,5), ... keep page jumps independent of how many
  // earlier images have loaded. A landscape or broken partner stands alone.
  int? get _partner => _partnerOf(_page);
  int? _partnerOf(int page) {
    if (_strip || _pageLayout != _Layout.pair || page == 1) return null;
    final other = page.isEven ? page + 1 : page - 1;
    return other <= _images!.length ? other : null;
  }

  bool get _paired {
    final other = _partner;
    if (other == null) return false;
    final first = _images!.imageAt(_page - 1);
    final second = _images!.imageAt(other - 1);
    return first != null &&
        second != null &&
        first.width <= first.height &&
        second.width <= second.height;
  }

  int _target(int delta) {
    if (!_paired) return _page + delta;
    final start = _page - _page % 2;
    return delta > 0 ? start + 2 : start - 1;
  }

  bool get _wide {
    if (!_split) return false;
    final image = _images!.imageAt(_page - 1);
    return image != null && image.width > image.height;
  }

  int get _direction => _mode == _Mode.rtl ? -1 : 1;

  @override
  void initState() {
    super.initState();
    ReaderSystemBars.enter(this, immersive: !_online && Prefs().hideStatusBar);
    _readPreferences();
    _open();
  }

  ComicImages _createImages(ComicPages archive) =>
      ComicImages(archive, trim: _options.trim, onLoad: () {
        if (mounted && (_strip || _wide || _partner != null)) setState(() {});
      });

  Future<void> _open() async {
    if (_failed) setState(() => _failed = false);
    try {
      final archive =
          widget.pages ?? await ComicArchive.open(widget.book!.fileFullPath);
      if (_closed) {
        await archive.close();
        return;
      }
      setState(() {
        _images = _createImages(archive);
        _page = widget.initialPage.clamp(1, archive.length);
        _second = _page == widget.initialPage &&
            (_online
                ? _split && widget.initialFraction == .5
                : Prefs().prefs.getInt(_halfKey) == _page);
        // Paged views show the whole page but retain its strip bookmark.
        _fraction = _page == widget.initialPage
            ? widget.initialFraction.clamp(0, 1)
            : 0;
      });
    } catch (_) {
      if (mounted && !_closed) {
        setState(() => _failed = true);
        ReaderRoute.markReady(context);
      }
    }
  }

  @override
  void dispose() {
    _closed = true;
    ReaderSystemBars.leave(this);
    _bars.dispose();
    _controls.dispose();
    _images?.dispose();
    super.dispose();
  }

  void _progress(int page, double fraction, bool atEnd) {
    if (_closed) return;
    if (_page != page) {
      setState(() {
        _page = page;
        _second = false;
      });
    }
    _fraction = fraction;
    // Keep the toolbar on the actual page, but never persist a placeholder
    // or a broken image over the last readable position.
    if (_images!.imageAt(page - 1) == null) return;
    if (_online) {
      final count = _images!.length;
      // Web comicPosition uses reading order, not the physical left/right half.
      final offset = _strip
          ? fraction
          : _wide && _second
              ? .5
              : 0.0;
      final read = _strip
          ? (page == count && atEnd
              ? count
              : page - 1 + fraction.clamp(0, .999999))
          : _wide && !_second
              ? page - .5
              : page;
      widget.onOnlineProgress!(page, offset, read / count, _moved);
      _moved = false;
    } else {
      // Keep the on-device half bookmark separate from the synced strip offset.
      // Never let a corrupt page displace the last readable bookmark.
      if (_split || _reported?.$1 != page) {
        final prefs = Prefs().prefs;
        final saved = prefs.getInt(_halfKey);
        if (_wide && _second) {
          if (saved != page) prefs.setInt(_halfKey, page);
        } else if (saved != null && (saved != page || _split)) {
          prefs.remove(_halfKey);
        }
      }
      if (_reported == (page, fraction)) return;
      _reported = (page, fraction);
      widget.onProgress!(page, _images!.length, fraction);
    }
    if (!_strip && _target(1) <= _images!.length) {
      _images!.request(_target(1) - 1);
    }
  }

  bool _turnWithinPage(int delta) => _wide && _second == (delta < 0);

  _Turn? _destination(int step) {
    final delta = step * _direction;
    final within = _turnWithinPage(delta);
    final page = within ? _page : _target(delta);
    if (page < 1 || page > _images!.length) return null;
    return (
      page: page,
      second: within ? !_second : _split && delta < 0,
      partner: _partnerOf(page),
    );
  }

  void _turn(int step) {
    final target = _destination(step);
    if (target != null) _go(target.page, second: target.second);
  }

  KeyEventResult _keyEvent(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent || _images == null) {
      return KeyEventResult.ignored;
    }
    if (event.logicalKey == LogicalKeyboardKey.arrowLeft) {
      _turn(-1);
      return KeyEventResult.handled;
    }
    if (event.logicalKey == LogicalKeyboardKey.arrowRight) {
      _turn(1);
      return KeyEventResult.handled;
    }
    if (event.logicalKey == LogicalKeyboardKey.escape) {
      if (_controls.value) {
        _showControls(false);
        return KeyEventResult.handled;
      }
    }
    return KeyEventResult.ignored;
  }

  void _go(int page, {bool second = false}) {
    if (page < 1 || page > _images!.length) return;
    setState(() {
      if (page != _page) _fraction = 0;
      _moved = true;
      _page = page;
      _second = second;
      _preview = null;
      _revision++;
    });
  }

  Future<void> _jump(L10n l, int total) async {
    final form = GlobalKey<FormState>();
    var input = '$_page';
    final target = await showDialog<int>(
      context: context,
      useRootNavigator: !_online,
      animationStyle: MediaQuery.disableAnimationsOf(context)
          ? AnimationStyle.noAnimation
          : null,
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
      child: Focus(
        autofocus: true,
        onKeyEvent: _keyEvent,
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
                                : const _ComicLoading())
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
                              split: _split && !_showWholeSpread,
                              partner: _partner,
                              rtl: _mode == _Mode.rtl,
                              rightHalf: _second != (_mode == _Mode.rtl),
                              onToggle: () => _showControls(!_controls.value),
                              destination: _destination,
                              onTurn: _turn,
                              onSkip: (page) =>
                                  _go(page, second: _split && page < _page),
                              onProgress: _progress,
                              onScroll: () => _moved = true,
                            );
                          })),
                builder: (context, visible, viewport) => PopScope<void>(
                    canPop: !visible && !_online,
                    onPopInvokedWithResult: (popped, _) {
                      if (popped) {
                        // Stop late decodes writing progress during the exit.
                        _closed = true;
                      } else if (visible) {
                        _showControls(false);
                      } else {
                        widget.onClose?.call();
                      }
                    },
                    child: Stack(fit: StackFit.expand, children: [
                      viewport!,
                      if (images != null || _failed)
                        Positioned(
                            top: 0,
                            left: 0,
                            right: 0,
                            child: _ComicBar(
                                animation: _failed
                                    ? const AlwaysStoppedAnimation(1.0)
                                    : _bars,
                                top: true,
                                child: ColoredBox(
                                  color: _bar,
                                  child: Padding(
                                    padding:
                                        const EdgeInsets.fromLTRB(4, 4, 18, 4),
                                    child: Row(children: [
                                      BackButton(
                                          color: Colors.white,
                                          onPressed: widget.onClose ??
                                              () => Navigator.pop(context)),
                                      const SizedBox(width: 4),
                                      Expanded(
                                          child: Text(
                                              widget.title ??
                                                  widget.book!.title,
                                              maxLines: 1,
                                              overflow: TextOverflow.ellipsis,
                                              style: const TextStyle(
                                                  fontWeight: FontWeight.w500,
                                                  fontSize: 16))),
                                      if (images != null)
                                        if (_wide)
                                          IconButton(
                                              tooltip: _showWholeSpread
                                                  ? l.comicShowSplitSpread
                                                  : l.comicShowWholeSpread,
                                              onPressed: () => setState(() =>
                                                  _showWholeSpread =
                                                      !_showWholeSpread),
                                              icon: Icon(_showWholeSpread
                                                  ? Icons.call_split
                                                  : Icons.fit_screen)),
                                      if (images != null)
                                        IconButton(
                                            tooltip: l.comicReadingDefaults,
                                            onPressed: _configure,
                                            icon: const Icon(Icons.tune)),
                                    ]),
                                  ),
                                ))),
                      if (images != null)
                        Positioned(
                            bottom: 0,
                            left: 0,
                            right: 0,
                            child: _ComicBar(
                                animation: _bars,
                                top: false,
                                child: StatefulBuilder(
                                    builder: (_, update) =>
                                        _tray(l, images.length, update)))),
                    ]))),
          ),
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
        onPressed: _destination(step) != null ? () => _turn(step) : null,
      );
    }

    final page = _preview ?? _page;
    final half = _wide && page == _page
        ? '${_second ? l.comicSecondHalf : l.comicFirstHalf}${_split && !_online ? ' · ${l.comicHalfLocalOnly}' : ''}'
        : '';
    final paired = _preview == null && _paired;
    final start = page - page % 2;
    final range = paired ? '$start–${start + 1}' : '$page';
    final label = paired
        ? '${l.shelfComicPages(start, total)}, ${l.shelfComicPages(start + 1, total)}'
        : l.shelfComicPages(page, total);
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
                  child: Text('$range / $total${half.isEmpty ? '' : '\n$half'}',
                      textAlign: TextAlign.center,
                      semanticsLabel: [
                        if (total > 1) l.comicJumpToPage,
                        label,
                        if (half.isNotEmpty) half,
                      ].join(', ')),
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

class _ComicLoading extends StatelessWidget {
  const _ComicLoading();

  @override
  Widget build(BuildContext context) => MediaQuery.disableAnimationsOf(context)
      ? const Icon(Icons.hourglass_empty)
      : const CircularProgressIndicator();
}

class _ComicBar extends StatelessWidget {
  const _ComicBar(
      {required this.animation, required this.top, required this.child});

  final Animation<double> animation;
  final bool top;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: animation,
      child: child,
      builder: (_, bar) {
        if (animation.isDismissed) return const SizedBox.shrink();
        final hidden = 1 - Curves.easeOut.transform(animation.value);
        return ClipRect(
            child: FractionalTranslation(
                translation: Offset(0, top ? -hidden : hidden), child: bar));
      },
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
    required this.split,
    required this.partner,
    required this.rtl,
    required this.rightHalf,
    required this.onToggle,
    required this.onTurn,
    required this.destination,
    required this.onSkip,
    required this.onProgress,
    required this.onScroll,
  });
  final ComicImages images;
  final Size size;
  final double width;
  final int initialPage;
  final double initialFraction;
  final bool strip;
  final bool split;
  final int? partner;
  final bool rtl;
  final bool rightHalf;
  final VoidCallback onToggle;
  final ValueChanged<int> onTurn;
  final _Turn? Function(int) destination;
  final ValueChanged<int> onSkip;
  final void Function(int, double, bool) onProgress;
  final VoidCallback onScroll;

  @override
  State<_ComicViewport> createState() => _ComicViewportState();
}

class _ComicViewportState extends State<_ComicViewport>
    with SingleTickerProviderStateMixin {
  final _zoom = TransformationController();
  final _positions = ItemPositionsListener.create();
  late final int _index = widget.initialPage - 1;
  late final ComicFrame _first = widget.images.request(_index);
  late final ComicFrame? _other = widget.partner == null
      ? null
      : widget.images.request(widget.partner! - 1);
  bool get _waiting =>
      !_first.loaded || (_first.portrait && _other?.loaded == false);
  Timer? _single;
  bool _secondTap = false;
  Offset _tap = Offset.zero;
  final _pointers = <int>{};
  Offset? _start;
  double _origin = 0;
  bool _dragging = false;
  late final _offset = AnimationController.unbounded(vsync: this);
  int _settling = 0;
  int _edge = 0;
  bool _zoomed = false;

  @override
  void initState() {
    super.initState();
    _zoom.addListener(_scaleChanged);
    _positions.itemPositions.addListener(_scrolled);
    _first.addListener(_ready);
    _other?.addListener(_ready);
    if (!_waiting) _ready();
  }

  void _ready() {
    if (!_waiting) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        ReaderRoute.markReady(context);
        if (!widget.strip) {
          // A paired screen looks identical from either anchor. Count the
          // final page only once the committed viewport has painted both
          // portraits. Neither a neighbour preview nor a failed scan counts.
          final lastPair = widget.partner == widget.images.length &&
              _first.portrait &&
              _other?.portrait == true;
          widget.onProgress(lastPair ? widget.images.length : _index + 1,
              lastPair ? 0 : widget.initialFraction, false);
        }
      });
    }
    setState(() {});
  }

  void _scrolled() {
    for (final item in _positions.itemPositions.value) {
      if (item.itemLeadingEdge <= 0 && item.itemTrailingEdge > 0) {
        final fraction = -item.itemLeadingEdge /
            (item.itemTrailingEdge - item.itemLeadingEdge);
        widget.onProgress(item.index + 1, fraction,
            item.itemTrailingEdge <= 1 + 1 / widget.size.height);
        return;
      }
    }
  }

  @override
  void dispose() {
    _single?.cancel();
    // A held pointer can outlive this viewport across rotation or a jump.
    _start = null;
    _offset.dispose();
    _first.removeListener(_ready);
    _other?.removeListener(_ready);
    _positions.itemPositions.removeListener(_scrolled);
    _zoom.dispose();
    super.dispose();
  }

  void _scaleChanged() {
    final zoomed = _zoom.value.getMaxScaleOnAxis() > 1.001;
    if (_zoomed != zoomed) {
      _cancelTap();
      if (zoomed) {
        _start = null;
        _offset.value = 0;
      }
      setState(() => _zoomed = zoomed);
    }
  }

  void _doubleTap() {
    _zoom.value = _zoomed
        ? Matrix4.identity()
        : (Matrix4.identity()
          ..translateByDouble(-_tap.dx, -_tap.dy, 0, 1)
          ..scaleByDouble(2, 2, 1, 1));
  }

  void _cancelTap() {
    _single?.cancel();
    if (_edge != 0) setState(() => _edge = 0);
  }

  void _tapDown(PointerDownEvent event) {
    _pointers.add(event.pointer);
    _secondTap = (_single?.isActive ?? false) &&
        (event.localPosition - _tap).distance <= kDoubleTapSlop;
    _cancelTap();
    _tap = event.localPosition;
    // Once a second finger takes over, only InteractiveViewer owns the
    // gesture, even if it ends with a long one-finger pan.
    if (_pointers.length > 1) {
      _start = null;
      _offset.value = 0;
      _dragging = true;
      return;
    }
    _start =
        !widget.strip && !_zoomed && !ReaderBackEdges.contains(context, event)
            ? event.localPosition
            : null;
    // Only a new page drag can take over a settling turn. Android can
    // cancel an edge contact without ever giving the pager a release.
    if (_start != null) _offset.stop();
    _origin = _offset.value;
    _dragging = _origin != 0;
  }

  void _tapUp(TapUpDetails event) {
    if (_dragging) return;
    if (_secondTap) {
      _doubleTap();
      return;
    }
    final x = event.localPosition.dx / widget.size.width;
    if (!widget.strip && !_zoomed && (x < .27 || x > .73)) {
      final step = x < .27 ? -1 : 1;
      if (widget.destination(step) != null) setState(() => _edge = step);
      _single = Timer(kDoubleTapTimeout, () {
        _cancelTap();
        widget.onTurn(step);
      });
    } else {
      _single = Timer(const Duration(milliseconds: 200), widget.onToggle);
    }
  }

  void _move(PointerMoveEvent event) {
    if (_start == null) return;
    final delta = event.localPosition - _start!;
    if (!_dragging) {
      if (delta.distance < kTouchSlop) return;
      if (delta.dx.abs() <= delta.dy.abs()) {
        _start = null;
        return;
      }
      _dragging = true;
    }
    final width = widget.size.width;
    final x = (_origin + delta.dx).clamp(-width, width);
    _offset.value = widget.destination(x < 0 ? 1 : -1) == null ? 0 : x;
  }

  void _release(PointerEvent event) {
    _pointers.remove(event.pointer);
    if (_start == null) return;
    _start = null;
    final x = _offset.value;
    if (x == 0) return;
    final turn = event is PointerUpEvent && x.abs() > 40;
    _settling = turn ? (x < 0 ? 1 : -1) : 0;
    if (MediaQuery.disableAnimationsOf(context)) {
      _finishTurn();
      return;
    }
    final end = -_settling * widget.size.width;
    final distance = (end - x).abs() / widget.size.width;
    _offset
        .animateTo(end,
            duration: Duration(milliseconds: (75 + distance * 130).round()),
            curve: Curves.easeOutCubic)
        .then((_) => _finishTurn());
  }

  void _finishTurn() {
    if (_settling != 0) {
      widget.onTurn(_settling);
    } else {
      _offset.value = 0;
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (MediaQuery.disableAnimationsOf(context) && _offset.isAnimating) {
      _offset.stop();
      WidgetsBinding.instance.addPostFrameCallback((_) {
        // A system-edge contact does not own the pager. Pinch or zoom
        // cancels the turn by clearing the offset instead.
        if (mounted && _start == null && _offset.value != 0) _finishTurn();
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_waiting) return const Center(child: _ComicLoading());
    return Listener(
      onPointerDown: _tapDown,
      onPointerMove: _move,
      onPointerUp: _release,
      onPointerCancel: _release,
      child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTapUp: _tapUp,
          child: InteractiveViewer(
            transformationController: _zoom,
            maxScale: 5,
            child: widget.strip ? _strip() : _pages(),
          )),
    );
  }

  Widget _pages() {
    _Turn? shown;
    Widget? neighbour;
    return AnimatedBuilder(
      animation: _offset,
      child: Center(child: _paged(_index, _first, _other, widget.rightHalf)),
      builder: (context, current) {
        final x = _offset.value;
        final step = x < 0 ? 1 : -1;
        final next = x == 0 ? null : widget.destination(step);
        if (next != shown) {
          shown = next;
          neighbour = next == null ? null : _neighbour(next);
        }
        return Stack(fit: StackFit.expand, children: [
          Transform.translate(offset: Offset(x, 0), child: current),
          if (next != null)
            Transform.translate(
              offset: Offset(x + step * widget.size.width, 0),
              child: IgnorePointer(child: neighbour),
            ),
          if (_edge != 0)
            Positioned(
              key: const ValueKey('comic-pending-turn'),
              left: _edge < 0 ? 0 : null,
              right: _edge > 0 ? 0 : null,
              top: 0,
              bottom: 0,
              child: const IgnorePointer(
                  child: ColoredBox(color: _mint, child: SizedBox(width: 4))),
            ),
        ]);
      },
    );
  }

  Widget _neighbour(_Turn next) {
    final first = widget.images.request(next.page - 1);
    final other =
        next.partner == null ? null : widget.images.request(next.partner! - 1);
    return ListenableBuilder(
        listenable: Listenable.merge([first, other]),
        builder: (_, __) => Center(
            child: _paged(
                next.page - 1, first, other, next.second != widget.rtl)));
  }

  Widget _strip() {
    final image = _first.bounds;
    final ratio = image == null ? 1 : image.height / image.width;
    return NotificationListener<ScrollUpdateNotification>(
        onNotification: (event) {
          if (event.scrollDelta != 0) widget.onScroll();
          return false;
        },
        child: ScrollablePositionedList.builder(
          initialScrollIndex: _index,
          initialAlignment: -widget.initialFraction *
              ratio *
              widget.width /
              widget.size.height,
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
                    minHeight: index == widget.images.length - 1
                        ? widget.size.height
                        : 0),
                child: Align(
                    alignment: Alignment.topCenter,
                    child: _picture(index, frame)),
              ),
            );
          },
        ));
  }

  Widget _paged(
      int index, ComicFrame first, ComicFrame? other, bool rightHalf) {
    if (other == null || !other.portrait || !first.portrait) {
      return _picture(index, first, rightHalf: rightHalf);
    }
    final leftFirst = (index + 1).isEven != widget.rtl;
    final frames = leftFirst ? [first, other] : [other, first];
    return SizedBox(
        width: widget.width,
        height: widget.size.height,
        child: FittedBox(
            child: Row(
                mainAxisSize: MainAxisSize.min,
                textDirection: TextDirection.ltr,
                children: [
              for (final frame in frames)
                SizedBox(
                    height: 1000,
                    width: 1000 * frame.bounds!.width / frame.bounds!.height,
                    child: FittedBox(child: _clip(frame))),
            ])));
  }

  Widget _clip(ComicFrame frame, {bool rightHalf = false}) {
    final image = frame.image!;
    var rect = frame.bounds!;
    if (widget.split && image.width > image.height) {
      // Split about the original centre, even for asymmetric margins.
      rect = rect.intersect(Rect.fromLTRB(
          rightHalf ? (image.width ~/ 2).toDouble() : 0,
          0,
          rightHalf
              ? image.width.toDouble()
              : ((image.width + 1) ~/ 2).toDouble(),
          image.height.toDouble()));
    }
    double position(double start, double diff) =>
        diff == 0 ? 0 : start * 2 / diff - 1;
    return ClipRect(
        child: Align(
            alignment: Alignment(position(rect.left, image.width - rect.width),
                position(rect.top, image.height - rect.height)),
            widthFactor: rect.width / image.width,
            heightFactor: rect.height / image.height,
            child: RawImage(image: image)));
  }

  Widget _picture(int index, ComicFrame frame, {bool rightHalf = false}) {
    final image = frame.image;
    if (image != null) {
      final bounds = frame.bounds!;
      final height = widget.strip
          ? widget.width * bounds.height / bounds.width
          : widget.size.height;
      if (frame.crop != null || (widget.split && image.width > image.height)) {
        return SizedBox(
            width: widget.width,
            height: height,
            child: FittedBox(child: _clip(frame, rightHalf: rightHalf)));
      }
      return RawImage(
          image: image,
          width: widget.width,
          height: height,
          fit: BoxFit.contain);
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
              : const _ComicLoading()),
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
