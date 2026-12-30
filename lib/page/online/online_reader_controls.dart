import 'dart:math' as math;

import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

/// Place above the reader in its existing Stack. Only the two bars participate
/// in hit testing. The document keeps its full viewport when they appear.
class OnlineReaderControls extends StatefulWidget {
  const OnlineReaderControls({
    required this.state,
    required this.onAction,
    super.key,
  });

  final Map<String, dynamic> state;
  final void Function(String action, double? value) onAction;

  @override
  State<OnlineReaderControls> createState() => _OnlineReaderControlsState();
}

typedef _Tool = (String, IconData, String);

class _OnlineReaderControlsState extends State<OnlineReaderControls> {
  final _sliderFocus = FocusNode();
  final _pageEntry = TextEditingController();
  bool _editing = false;
  double? _preview;

  Map<String, dynamic> get _state => widget.state;
  bool get _pdf => _state['format'] == 'pdf';
  bool get _busy => _state['busy'] == true;
  bool get _visible => _state['visible'] == true;
  bool get _back => _state['canBack'] == true;
  bool get _forward => _state['canForward'] == true;
  int _number(String key) {
    final value = _state[key];
    return value is num && value.isFinite && value > 0 ? value.toInt() : 0;
  }

  int get _pages => _number('pages');
  int get _page => _number('page').clamp(1, math.max(1, _pages));
  bool get _canSeek => !_busy && (!_pdf || _pages > 1);
  bool _contains(String field, String action) {
    final list = _state[field];
    return list is List && list.contains(action);
  }

  double get _progress {
    if (_pdf) return _pages > 1 ? (_page - 1) / (_pages - 1) : 0;
    final value = _state['progress'];
    return value is num && value.isFinite ? value.clamp(0, 1).toDouble() : 0;
  }

  @override
  void didUpdateWidget(OnlineReaderControls oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!_visible ||
        _busy ||
        oldWidget.state['format'] != _state['format'] ||
        oldWidget.state['title'] != _state['title'] ||
        (_pdf && oldWidget.state['pages'] != _state['pages'])) {
      _editing = false;
      _preview = null;
    }
  }

  @override
  void dispose() {
    _sliderFocus.dispose();
    _pageEntry.dispose();
    super.dispose();
  }

  bool _enabled(String action) =>
      _visible &&
      switch (action) {
        'back' => true,
        'alert' => _state['alert'] == true,
        'historyBack' => !_busy && _back,
        'historyForward' => !_busy && _forward,
        'prev' => !_busy && (!_pdf || _page > 1),
        'next' => !_busy && (!_pdf || _page < _pages),
        'seek' => _canSeek,
        _ => !_busy && _contains('actions', action),
      };

  void _send(String action, [double? value]) {
    if (!_enabled(action)) return;
    if (_editing) setState(() => _editing = false);
    widget.onAction(action, value);
  }

  KeyEventResult _handleKey(FocusNode _, KeyEvent event) {
    if (event is KeyUpEvent || !_visible) return KeyEventResult.ignored;
    final key = event.logicalKey;
    if (key == LogicalKeyboardKey.escape) {
      if (event is KeyDownEvent) {
        if (_editing) {
          setState(() => _editing = false);
        } else {
          _send('back');
        }
      }
      return KeyEventResult.handled;
    }
    final keys = HardwareKeyboard.instance;
    if (_editing ||
        keys.isControlPressed ||
        keys.isMetaPressed ||
        keys.isShiftPressed) {
      return KeyEventResult.ignored;
    }
    final left = key == LogicalKeyboardKey.arrowLeft;
    final right = key == LogicalKeyboardKey.arrowRight;
    if (keys.isAltPressed && (left || right)) {
      _send(left ? 'historyBack' : 'historyForward');
    } else if (keys.isAltPressed ||
        (_sliderFocus.hasFocus && (left || right))) {
      // The focused slider owns its normal directional adjustments.
      return KeyEventResult.ignored;
    } else if (left || key == LogicalKeyboardKey.pageUp) {
      _send('prev');
    } else if (right || key == LogicalKeyboardKey.pageDown) {
      _send('next');
    } else {
      return KeyEventResult.ignored;
    }
    return KeyEventResult.handled;
  }

  List<_Tool> _tools(L10n t) {
    final activeBookmark = _contains('active', 'bookmark');
    final items = _pdf
        ? [
            ('zoomOut', Icons.zoom_out, t.onlineZoomOut),
            ('fit', Icons.fit_screen_outlined, t.onlinePdfFit),
            ('zoomIn', Icons.zoom_in, t.onlineZoomIn),
            ('layout', Icons.view_agenda_outlined, t.onlinePdfLayout),
            ('rotate', Icons.rotate_right, t.pdfRotatePage),
            ('filter', Icons.tonality_outlined, t.onlinePdfFilter),
            ('region', Icons.crop_free, t.onlinePdfRegion),
            (
              'bookmark',
              activeBookmark ? Icons.bookmark_added : Icons.bookmark_border,
              activeBookmark ? t.onlineRemoveBookmark : t.readingPageBookmark
            ),
            ('tts', Icons.graphic_eq, t.contextMenuNarrate),
            ('ocr', Icons.document_scanner_outlined, t.onlineOcrReview),
            ('display', Icons.tune, t.onlinePdfDisplay),
            ('ai', Icons.auto_awesome_outlined, t.aiChat),
            ('toc', Icons.format_list_bulleted, t.readingContents),
            ('thumbs', Icons.grid_view_outlined, t.pdfThumbnails),
            ('search', Icons.search, t.readerFind),
            if (_state['alert'] == true)
              ('alert', Icons.error_outline, t.syncV2ResultDetails),
            ('notes', Icons.border_color_outlined, t.cloudCopyNotes),
            ('more', Icons.more_horiz, t.more),
          ]
        : [
            ('compare', Icons.vertical_split_outlined, t.readerCompare),
            ('translate', Icons.translate, t.translationMode),
            ('focus', Icons.center_focus_strong_outlined, t.readerFocus),
            ('search', Icons.search, t.readerFind),
            ('ai', Icons.auto_awesome_outlined, t.aiChat),
            ('notes', Icons.chat_bubble_outline, t.cloudCopyNotes),
            ('tts', Icons.volume_up_outlined, t.contextMenuNarrate),
            ('style', Icons.tune, t.onlineReaderStyle),
            ('toc', Icons.format_list_bulleted, t.readingContents),
            ('more', Icons.more_horiz, t.more),
          ];
    return items
        .where((item) => item.$1 == 'alert' || _contains('actions', item.$1))
        .toList();
  }

  @override
  Widget build(BuildContext context) {
    if (!_visible) return const SizedBox.shrink();
    final t = L10n.of(context);
    final theme = Theme.of(context);
    final paper = _Paper(theme.colorScheme, _state);
    final reduced = MediaQuery.disableAnimationsOf(context) ||
        _state['reduceMotion'] == true;
    final tools = _tools(t);
    return Theme(
      data: theme.copyWith(
        splashFactory: reduced ? NoSplash.splashFactory : theme.splashFactory,
        iconButtonTheme: IconButtonThemeData(
            style: IconButton.styleFrom(
          animationDuration: reduced ? Duration.zero : null,
          foregroundColor: paper.ink,
          disabledForegroundColor: paper.dim,
          padding: EdgeInsets.zero,
          minimumSize: Size.zero,
          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        )),
      ),
      child: Focus(
        canRequestFocus: false,
        onKeyEvent: _handleKey,
        child: LayoutBuilder(builder: (context, box) {
          final h = box.maxHeight;
          final footerHeight =
              math.max(56.0, MediaQuery.textScalerOf(context).scale(14) + 22);
          return Stack(children: [
            Positioned(
              left: 0,
              right: 0,
              top: 0,
              child: _bar(paper,
                  top: true,
                  child: ConstrainedBox(
                    constraints: BoxConstraints(
                        maxHeight: math.max(
                            48.0, math.min(h / 2 - 24, h - footerHeight - 80))),
                    // Short landscape windows can scroll the toolbar independently.
                    child: SingleChildScrollView(
                        primary: false,
                        child: _header(t, paper, tools, box.maxWidth)),
                  )),
            ),
            Positioned(
              bottom: 0,
              left: 0,
              right: 0,
              child: _bar(paper,
                  top: false,
                  child: SizedBox(
                    height: footerHeight,
                    child: _editing
                        ? _jumpInput(t, paper)
                        : _footer(t, paper, box.maxWidth),
                  )),
            ),
          ]);
        }),
      ),
    );
  }

  Widget _bar(_Paper p, {required bool top, required Widget child}) {
    final edge = BorderSide(color: p.line);
    return Material(
      color: p.background,
      textStyle: Theme.of(context).textTheme.bodyMedium?.copyWith(color: p.ink),
      child: DecoratedBox(
        decoration: BoxDecoration(
            border: top ? Border(bottom: edge) : Border(top: edge)),
        child: child,
      ),
    );
  }

  Widget _button(_Paper p, _Tool tool) {
    final (action, icon, label) = tool;
    final selected = _contains('active', action);
    final color = action == 'alert'
        ? p.warning
        : selected
            ? p.accent
            : p.ink;
    return SizedBox.square(
      dimension: 48,
      child: Semantics(
        selected: selected ? true : null,
        child: IconButton(
          key: ValueKey(action),
          tooltip: label,
          onPressed: _enabled(action) ? () => _send(action) : null,
          iconSize: 21,
          color: color,
          style:
              selected ? IconButton.styleFrom(backgroundColor: p.tint) : null,
          icon: Icon(icon),
        ),
      ),
    );
  }

  Widget _header(L10n t, _Paper p, List<_Tool> tools, double width) {
    final title = _state['title'] is String ? _state['title'] as String : '';
    final subtitle =
        _state['subtitle'] is String ? _state['subtitle'] as String : '';
    final gutter = width < 720 ? 4.0 : 12.0;
    final available = width - 2 * gutter;
    final history = _back || _forward;
    final alert = !_pdf && _state['alert'] == true;
    final heading = Row(children: [
      _button(p, ('back', Icons.arrow_back, t.onboardingBack)),
      Expanded(
          child: Tooltip(
        message: [title, subtitle].where((text) => text.isNotEmpty).join('\n'),
        child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              if (title.isNotEmpty)
                Text(title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                        color: p.ink,
                        fontWeight: FontWeight.w600,
                        fontSize: 15)),
              if (subtitle.isNotEmpty)
                Text(subtitle,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(color: p.secondary, fontSize: 12)),
            ]),
      )),
      if (history) ...[
        _button(p, ('historyBack', Icons.chevron_left, t.onlineHistoryBack)),
        _button(
            p, ('historyForward', Icons.chevron_right, t.onlineHistoryForward)),
      ],
      if (alert)
        _button(p, ('alert', Icons.error_outline, t.syncV2ResultDetails)),
    ]);
    final oneRow = available >=
        160 + (tools.length + 1 + (history ? 2 : 0) + (alert ? 1 : 0)) * 48;
    final maxColumns = math.max(1, (available / 48).floor());
    final rows = (tools.length / maxColumns).ceil();
    final columns = rows > 0 ? (tools.length / rows).ceil() : 1;
    return Padding(
      padding: EdgeInsets.symmetric(vertical: 4, horizontal: gutter),
      child: oneRow
          ? Row(children: [
              Expanded(child: heading),
              for (final item in tools) _button(p, item),
            ])
          : Column(mainAxisSize: MainAxisSize.min, children: [
              heading,
              for (int i = 0; i < tools.length; i += columns)
                Row(children: [
                  for (final item in tools.skip(i).take(columns))
                    Expanded(child: Center(child: _button(p, item))),
                ]),
            ]),
    );
  }

  String _positionLabel(double progress) {
    if (_pdf) {
      return _pages > 0
          ? '${1 + (progress * (_pages - 1)).round()} / $_pages'
          : '…';
    }
    final percent = '${(progress * 100).round()}%';
    if (_preview == null && _pages > 0 && _number('page') > 0) {
      return '$percent · $_page/$_pages';
    }
    return percent;
  }

  Widget _footer(L10n t, _Paper p, double width) {
    final progress = _preview ?? _progress;
    final label = _positionLabel(progress);
    final split = !_pdf &&
        label.contains(' · ') &&
        MediaQuery.textScalerOf(context).scale(13) > 18;
    final text = FittedBox(
      fit: BoxFit.scaleDown,
      child: Text(split ? label.replaceFirst(' · ', '\n') : label,
          maxLines: split ? 2 : 1,
          textAlign: TextAlign.center,
          semanticsLabel: label,
          style: TextStyle(
              color: p.ink,
              height: 1.1,
              fontSize: 13,
              fontFeatures: const [FontFeature.tabularFigures()])),
    );
    return Padding(
      padding: EdgeInsets.symmetric(horizontal: width < 480 ? 4 : 12),
      child: Row(children: [
        _button(p, ('prev', Icons.chevron_left, t.pdfPrevPage)),
        Expanded(
            child: Semantics(
          label: t.syncV2Progress,
          child: Listener(
            onPointerCancel: (_) => setState(() => _preview = null),
            child: SliderTheme(
              data: SliderTheme.of(context).copyWith(
                activeTrackColor: p.accent,
                inactiveTrackColor: p.line,
                thumbColor: p.accent,
                disabledActiveTrackColor: p.dim,
                disabledInactiveTrackColor: p.line,
                disabledThumbColor: p.dim,
                trackHeight: 4,
                overlayShape: const RoundSliderOverlayShape(overlayRadius: 16),
                thumbShape: const RoundSliderThumbShape(
                    enabledThumbRadius: 8, elevation: 0, pressedElevation: 1),
                tickMarkShape: SliderTickMarkShape.noTickMark,
              ),
              child: Slider(
                key: const ValueKey('seek'),
                focusNode: _sliderFocus,
                value: progress,
                divisions: _pdf && _pages > 1 ? _pages - 1 : null,
                semanticFormatterCallback: _positionLabel,
                onChangeStart: !_canSeek ? null : (value) => _preview = value,
                onChanged: !_canSeek
                    ? null
                    : (value) => setState(() => _preview = value),
                onChangeEnd: !_canSeek
                    ? null
                    : (value) {
                        if (_preview == null) return;
                        setState(() => _preview = null);
                        _send('seek', value.clamp(0.0, 1.0));
                      },
              ),
            ),
          ),
        )),
        SizedBox(
          width: math.min(width * 0.34, 148),
          child: _pdf
              ? TextButton(
                  key: const ValueKey('jump'),
                  onPressed: !_canSeek ? null : _startJump,
                  style: TextButton.styleFrom(
                      padding: const EdgeInsets.symmetric(horizontal: 6)),
                  child: Tooltip(message: t.comicJumpToPage, child: text),
                )
              : text,
        ),
        _button(p, ('next', Icons.chevron_right, t.pdfNextPage)),
      ]),
    );
  }

  void _startJump() {
    _pageEntry.value = TextEditingValue(
        text: '$_page',
        selection: TextSelection(baseOffset: 0, extentOffset: '$_page'.length));
    setState(() => _editing = true);
  }

  void _jump() {
    final page = int.tryParse(_pageEntry.text);
    if (page == null || page < 1 || page > _pages || !_canSeek) return;
    _send('seek', (page - 1) / (_pages - 1));
  }

  Widget _jumpInput(L10n t, _Paper p) {
    final page = int.tryParse(_pageEntry.text);
    return TextFieldTapRegion(
      child: Row(children: [
        IconButton(
            tooltip: t.commonCancel,
            onPressed: () => setState(() => _editing = false),
            icon: const Icon(Icons.close)),
        Expanded(
            child: Semantics(
                label: t.comicJumpToPage,
                child: TextField(
                  autofocus: true,
                  controller: _pageEntry,
                  keyboardType: TextInputType.number,
                  textInputAction: TextInputAction.go,
                  inputFormatters: [FilteringTextInputFormatter.digitsOnly],
                  style: TextStyle(color: p.ink),
                  cursorColor: p.accent,
                  onEditingComplete: () {},
                  onSubmitted: (_) => _jump(),
                  onTapOutside: (_) => setState(() => _editing = false),
                  onChanged: (_) => setState(() {}),
                  decoration: InputDecoration(
                    isDense: true,
                    hintText: t.comicJumpToPage,
                    suffixText: ' / $_pages',
                    suffixStyle: TextStyle(color: p.secondary),
                  ),
                ))),
        IconButton(
            tooltip: t.comicJump,
            onPressed:
                page != null && page >= 1 && page <= _pages ? _jump : null,
            icon: const Icon(Icons.check)),
      ]),
    );
  }
}

class _Paper {
  _Paper(ColorScheme scheme, Map<String, dynamic> state) {
    background = _parse(state['background']) ?? scheme.surface;
    ink = _readable(_parse(state['color']) ?? scheme.onSurface);
    accent = _readable(scheme.primary);
    warning = _readable(scheme.error);
    secondary = Color.alphaBlend(ink.withAlpha(196), background);
    dim = Color.alphaBlend(ink.withAlpha(84), background);
    line = Color.alphaBlend(ink.withAlpha(44), background);
    tint = Color.alphaBlend(accent.withAlpha(34), background);
  }

  late final Color background, ink, accent, warning, secondary, dim, line, tint;
  static Color? _parse(Object? value) =>
      value is String && RegExp(r'^#[a-fA-F0-9]{6}$').hasMatch(value)
          ? Color(0xff000000 | int.parse(value.substring(1), radix: 16))
          : null;

  Color _readable(Color candidate) {
    final a = background.computeLuminance();
    final b = candidate.computeLuminance();
    if ((math.max(a, b) + 0.05) / (math.min(a, b) + 0.05) >= 4.5) {
      return candidate;
    }
    return a > 0.179 ? Colors.black : Colors.white;
  }
}
