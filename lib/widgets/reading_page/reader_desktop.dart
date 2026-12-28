import 'dart:math' as math;

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/enums/ai_chat_display_mode.dart';
import 'package:anx_reader/enums/ai_panel_position.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/utils/env_var.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:pointer_interceptor/pointer_interceptor.dart';

enum ReaderTool { thoughts, notes, chat }

/// The reader owns this state for one book. A tool is built only once it has
/// been requested. Hidden tools stay mounted, including their scroll anchors,
/// draft editors and the AI conversation that owns any outstanding response.
class ReaderDesktopController {
  ReaderDesktopController({
    required this.changed,
    required this.hideChrome,
    required this.focusReader,
    required this.closeChatHistory,
  });

  final VoidCallback changed;
  final VoidCallback hideChrome;
  final VoidCallback focusReader;
  final bool Function() closeChatHistory;

  // Keep the host of the platform view stable for this reading session.
  // Once open, the side panels can dock or overlay on every layout change
  // without recreating the reader, losing a draft or changing its Back stack.
  bool? _tablet;

  bool enabled(BuildContext context) {
    final platform = Theme.of(context).platform;
    if (platform != TargetPlatform.android) {
      return platform == TargetPlatform.windows;
    }
    if (_tablet != null) return _tablet!;
    final size = MediaQuery.sizeOf(context);
    if (size.isEmpty) return false;
    return _tablet = size.shortestSide >= 600 && size.longestSide >= 900;
  }

  bool splitChat(BuildContext context) {
    switch (Prefs().aiChatDisplayMode) {
      case AiChatDisplayMode.popup:
        return false;
      case AiChatDisplayMode.split:
        return true;
      case AiChatDisplayMode.adaptive:
        // A mounted conversation keeps its history and unsent quote on resize.
        if (hasChat) return true;
        final size = MediaQuery.sizeOf(context);
        final android = Theme.of(context).platform == TargetPlatform.android;
        return size.width >= 600 && (!android || size.height >= 480);
    }
  }

  ReaderTool? _tool;
  bool _directory = false;
  bool _directoryFirst = false;
  bool _visitedDirectory = false;
  bool _visitedNotes = false;
  int _thoughtRange = 0;
  Widget? _thought;
  Widget? _chat;

  bool get open => _directory || _tool != null;
  bool get _toolVisible =>
      _tool != null && (_both || !_directory || !_directoryFirst);
  bool get showingChat => _tool == ReaderTool.chat && _toolVisible;
  bool get hasChat => _chat != null;
  bool _both = false;
  bool _toolDocked = false;
  bool _directoryDocked = false;

  void showDirectory() {
    hideChrome();
    if (showingChat && !_both) closeChatHistory();
    _visitedDirectory = _directory = _directoryFirst = true;
    changed();
    focusReader();
  }

  // The sheet's original CFI no longer identifies its live editor after a
  // range adjustment. Only a new lookup consumes the new key. Reopening an
  // unchanged thought, switching tabs or resizing keeps the reply and caret.
  void thoughtRangeChanged() => _thoughtRange++;

  void showThought(Widget thought) {
    _thought = KeyedSubtree(key: ValueKey(_thoughtRange), child: thought);
    _show(ReaderTool.thoughts);
  }

  void showChat(Widget chat) {
    _chat = chat;
    _show(ReaderTool.chat);
  }

  void showNotes() => _show(ReaderTool.notes);

  void _show(ReaderTool next) {
    hideChrome();
    if (showingChat && next != ReaderTool.chat) closeChatHistory();
    if (next == ReaderTool.notes) _visitedNotes = true;
    if (_tool != next || !_toolVisible) focusReader();
    _tool = next;
    _directoryFirst = false;
    changed();
  }

  void closeDirectory() {
    _directory = false;
    _directoryFirst = false;
    changed();
    focusReader();
  }

  void closeTool() {
    if (showingChat) closeChatHistory();
    _tool = null;
    _directoryFirst = _directory;
    changed();
    focusReader();
  }

  void dismiss() {
    if (_directory && _directoryFirst) {
      closeDirectory();
    } else {
      closeTool();
    }
  }

  // An explicit jump should expose the destination. Unlike Escape, it should
  // not bring a previously hidden panel back over the book. A new comparison
  // uses both halves of the viewport, even if a panel was docked before it.
  void openSource({bool comparing = false}) {
    if (comparing || !_toolDocked) {
      if (showingChat) closeChatHistory();
      _tool = null;
    }
    if (comparing || !_directoryDocked) _directory = false;
    _directoryFirst = _directory && (_directoryFirst || _tool == null);
    changed();
    focusReader();
  }
}

class _DesktopScope extends InheritedWidget {
  const _DesktopScope({
    required this.controller,
    this.sidebar = false,
    required super.child,
  });
  final ReaderDesktopController controller;
  final bool sidebar;

  @override
  bool updateShouldNotify(_DesktopScope oldWidget) =>
      oldWidget.controller != controller || oldWidget.sidebar != sidebar;
}

/// Keep the same element tree when moving between a docked and an overlay
/// sidebar. In particular, do not detach the platform view or the PDF viewer.
class ReaderDesktop extends StatefulWidget {
  const ReaderDesktop({
    super.key,
    required this.controller,
    required this.directory,
    required this.notes,
    required this.onOpenChat,
    required this.child,
    this.protectViewport = false,
  });

  final ReaderDesktopController controller;
  final Widget Function(VoidCallback navigated) directory;
  final WidgetBuilder notes;
  final VoidCallback onOpenChat;
  final Widget child;
  final bool protectViewport;

  static ReaderDesktopController? of(BuildContext context) =>
      context.getInheritedWidgetOfExactType<_DesktopScope>()?.controller;

  static bool inSidebar(BuildContext context) =>
      context.getInheritedWidgetOfExactType<_DesktopScope>()?.sidebar == true;

  @override
  State<ReaderDesktop> createState() => _ReaderDesktopState();
}

class _ReaderDesktopState extends State<ReaderDesktop> {
  ReaderDesktopController get c => widget.controller;
  static const _widthKey = 'localReadingCache.readerPanelWidth';
  static const _heightKey = 'localReadingCache.readerPanelHeight';
  double get _handle =>
      Theme.of(context).platform == TargetPlatform.android ? 24 : 12;
  double? _preview;
  bool _toolFocused = false;

  @override
  void initState() {
    super.initState();
    FocusManager.instance.addEarlyKeyEventHandler(_dismissHistory);
  }

  @override
  void dispose() {
    FocusManager.instance.removeEarlyKeyEventHandler(_dismissHistory);
    super.dispose();
  }

  // Chat's nested Scaffold may own Escape even when its instant history
  // drawer is implemented as local history. Remove exactly that entry.
  KeyEventResult _dismissHistory(KeyEvent event) {
    if (!c.showingChat ||
        event is! KeyDownEvent ||
        event.logicalKey != LogicalKeyboardKey.escape) {
      return KeyEventResult.ignored;
    }
    final route = ModalRoute.of(context);
    if (route?.isCurrent != true || !route!.willHandlePopInternally) {
      return KeyEventResult.ignored;
    }
    if (_composing) return KeyEventResult.skipRemainingHandlers;
    if (!c.closeChatHistory()) return KeyEventResult.ignored;
    c.focusReader();
    return KeyEventResult.handled;
  }

  bool get _composing {
    final focus = FocusManager.instance.primaryFocus?.context;
    final editor = focus?.widget is EditableText
        ? focus!.widget as EditableText
        : focus?.findAncestorWidgetOfExactType<EditableText>();
    final value = editor?.controller.value;
    return value != null &&
        value.isComposingRangeValid &&
        !value.composing.isCollapsed;
  }

  KeyEventResult _key(FocusNode _, KeyEvent event) {
    if (event is! KeyDownEvent ||
        event.logicalKey != LogicalKeyboardKey.escape) {
      return KeyEventResult.ignored;
    }
    final route = ModalRoute.of(context);
    if (route == null ||
        !route.isCurrent ||
        (!route.willHandlePopInternally &&
            route.popDisposition != RoutePopDisposition.doNotPop)) {
      return KeyEventResult.ignored;
    }
    if (_composing) return KeyEventResult.skipRemainingHandlers;
    // Let the reader's PopScope dismiss the same topmost selection, toolbar,
    // or chat history drawer as the Back button.
    Navigator.of(context).maybePop();
    return KeyEventResult.handled;
  }

  Widget _tab(
          ReaderTool tool, IconData icon, String name, VoidCallback action) =>
      IconButton(
        key: ValueKey('reader-tab-${tool.name}'),
        isSelected: c._tool == tool,
        tooltip: name,
        onPressed: action,
        icon: Icon(icon, size: 21),
        style: IconButton.styleFrom(
            backgroundColor: c._tool == tool
                ? Theme.of(context).colorScheme.secondaryContainer
                : null),
      );

  Widget _toolbar(bool bottom) {
    final t = L10n.of(context);
    return Row(children: [
      Expanded(
          child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        child: Row(children: [
          if (c._thought != null)
            _tab(ReaderTool.thoughts, Icons.chat_bubble_outline, t.thoughts,
                () => c._show(ReaderTool.thoughts)),
          _tab(ReaderTool.notes, Icons.edit_note, t.navBarNotes, c.showNotes),
          if (EnvVar.enableAIFeature)
            _tab(ReaderTool.chat, Icons.auto_awesome_outlined, t.aiChat,
                widget.onOpenChat),
        ]),
      )),
      if (c.showingChat)
        IconButton(
          tooltip: bottom ? t.aiShowAtRight : t.aiShowAtBottom,
          onPressed: () {
            setState(() {
              Prefs().aiPanelPosition = bottom
                  ? AiPanelPositionEnum.right
                  : AiPanelPositionEnum.bottom;
            });
          },
          icon: Icon(bottom ? Icons.arrow_forward : Icons.arrow_downward),
        ),
      CloseButton(
          key: const ValueKey('reader-tool-close'), onPressed: c.closeTool),
    ]);
  }

  Widget _keep(bool visible, Widget child) => Offstage(
        offstage: !visible,
        child: ExcludeFocus(
          excluding: !visible,
          child: TickerMode(enabled: visible, child: child),
        ),
      );

  // The tabs, filters and list need a minimum usable viewport even in a
  // short desktop window. The outer scroll view only moves below that height.
  Widget _listPane(Widget child) => LayoutBuilder(builder: (context, bounds) {
        final line = MediaQuery.textScalerOf(context).scale(16);
        final height = math.max(bounds.maxHeight, 220 + line * 10);
        return SingleChildScrollView(
          primary: false,
          child: SizedBox(width: bounds.maxWidth, height: height, child: child),
        );
      });

  Widget _panel({required bool directory, required bool bottom}) {
    final content = directory
        ? _listPane(widget.directory(c.openSource))
        : Stack(fit: StackFit.expand, children: [
            if (c._visitedNotes)
              KeyedSubtree(
                  key: const ValueKey('reader-tool-notes'),
                  child: _keep(c._tool == ReaderTool.notes,
                      _listPane(Builder(builder: widget.notes)))),
            if (c._thought != null)
              KeyedSubtree(
                  key: const ValueKey('reader-tool-thoughts'),
                  child: _keep(c._tool == ReaderTool.thoughts, c._thought!)),
            if (c._chat != null)
              KeyedSubtree(
                  key: const ValueKey('ai-chat-panel'),
                  child: _keep(c.showingChat, c._chat!)),
          ]);
    return PointerInterceptor(
        child: Listener(
      behavior: HitTestBehavior.opaque,
      onPointerDown: (_) => c._directoryFirst = directory,
      child: Material(
        color: Theme.of(context).colorScheme.surface,
        elevation: 3,
        clipBehavior: Clip.hardEdge,
        child: SafeArea(
            child: Column(children: [
          if (directory)
            Align(
                alignment: AlignmentDirectional.centerEnd,
                child: CloseButton(
                    key: const ValueKey('reader-directory-close'),
                    onPressed: c.closeDirectory))
          else
            _toolbar(bottom),
          const Divider(height: 1),
          Expanded(
              child:
                  _DesktopScope(controller: c, sidebar: true, child: content)),
        ])),
      ),
    ));
  }

  Widget _divider(bool bottom, double size, double min, double max) {
    void update(DragUpdateDetails d) => setState(() {
          c._directoryFirst = false;
          _preview = ((_preview ?? size) - d.primaryDelta!).clamp(min, max);
        });
    void cancel() => setState(() => _preview = null);
    void commit(DragEndDetails _) {
      final value = _preview;
      if (value == null) return;
      Prefs().prefs.setDouble(bottom ? _heightKey : _widthKey, value);
      cancel();
    }

    return MouseRegion(
      cursor: bottom
          ? SystemMouseCursors.resizeRow
          : SystemMouseCursors.resizeColumn,
      child: GestureDetector(
        key: const ValueKey('reader-tool-divider'),
        behavior: HitTestBehavior.opaque,
        onHorizontalDragUpdate: bottom ? null : update,
        onHorizontalDragCancel: bottom ? null : cancel,
        onHorizontalDragEnd: bottom ? null : commit,
        onVerticalDragUpdate: bottom ? update : null,
        onVerticalDragCancel: bottom ? cancel : null,
        onVerticalDragEnd: bottom ? commit : null,
        child: bottom
            ? Divider(height: _handle, thickness: 2)
            : VerticalDivider(width: _handle, thickness: 2),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (!c.enabled(context)) return widget.child;
    return _DesktopScope(
        controller: c,
        child: FocusScope(
          onKeyEvent: _key,
          child: LayoutBuilder(builder: (context, box) {
            final w = box.maxWidth;
            final h = box.maxHeight;
            final bottom = c._tool == ReaderTool.chat &&
                Prefs().aiPanelPosition == AiPanelPositionEnum.bottom;
            final scale = MediaQuery.textScalerOf(context).scale(16) / 16;
            final minReader = 480.0 * scale.clamp(1.0, 1.35);
            final left = math.min(w, 328.0);
            final min = bottom ? 260.0 : 356.0;
            final max = math.max(
                min,
                math.min((bottom ? h : w) * .64,
                    (bottom ? h - 320 : w - minReader) - _handle));
            final pref =
                Prefs().prefs.getDouble(bottom ? _heightKey : _widthKey);
            final fallback =
                bottom ? Prefs().aiPanelHeight : Prefs().aiPanelWidth;
            final size =
                math.min(bottom ? h : w, (pref ?? fallback).clamp(min, max));
            final dock = !widget.protectViewport &&
                (bottom
                    ? h >= size + _handle + 320
                    : w >= size + _handle + minReader);
            final dockDirectory =
                !widget.protectViewport && w >= left + minReader;
            final both = dock &&
                dockDirectory &&
                (bottom || w >= left + size + _handle + minReader);
            final wasShowingChat = c.showingChat;
            c._both = both;
            final directory =
                c._directory && (both || c._tool == null || c._directoryFirst);
            final tool = c._toolVisible;
            c._toolDocked = tool && dock;
            c._directoryDocked = directory && dockDirectory;
            if (wasShowingChat && !c.showingChat) {
              // A resize can hide chat without a button press. Mutating the
              // route's history during this layout would invalidate its build.
              WidgetsBinding.instance.addPostFrameCallback((_) {
                if (mounted && !c.showingChat) c.closeChatHistory();
              });
            }
            final inset = MediaQuery.viewInsetsOf(context).bottom;
            final x = directory && dockDirectory ? left : 0.0;
            final right = tool && dock && !bottom ? size + _handle : 0.0;
            final y = tool && dock && bottom ? size + _handle : 0.0;
            final media = MediaQuery.of(context);
            // Sidebars already end above the keyboard. Keep the book's size
            // stable, but let inline editors avoid the part that overlaps it.
            Widget surface(Widget child, double width, double height,
                    {double keyboard = 0}) =>
                MediaQuery(
                  data: media.copyWith(
                      size: Size(width, height),
                      viewInsets: EdgeInsets.only(bottom: keyboard)),
                  child: child,
                );
            final pad = inset.clamp(0.0, math.max(0.0, h - 140)).toDouble();
            // An inline PDF editor can own the keyboard while chat is docked
            // below it. Raising that chat over the book would hide the editor.
            final toolPad = bottom && !_toolFocused ? 0.0 : pad;
            final toolHeight =
                bottom ? math.min(size, h - toolPad) : h - toolPad;
            return Stack(fit: StackFit.expand, children: [
              Positioned(
                key: const ValueKey('reader-desktop-book'),
                left: x,
                right: right,
                top: 0,
                bottom: y,
                child: Listener(
                  onPointerDown: (_) {
                    if (c.open) c.focusReader();
                  },
                  child: surface(widget.child, w - x - right, h - y,
                      keyboard: math.max(0.0, inset - y)),
                ),
              ),
              if (c._visitedDirectory)
                Positioned(
                  key: const ValueKey('reader-desktop-directory'),
                  left: 0,
                  width: left,
                  top: 0,
                  bottom: pad,
                  child: _keep(
                      directory,
                      surface(_panel(directory: true, bottom: false), left,
                          h - pad)),
                ),
              if (c._visitedNotes || c._thought != null || c._chat != null)
                Positioned(
                  key: const ValueKey('reader-desktop-tool'),
                  right: 0,
                  width: bottom ? w - x : size,
                  bottom: toolPad,
                  height: toolHeight,
                  child: Focus(
                    canRequestFocus: false,
                    onFocusChange: (focused) =>
                        setState(() => _toolFocused = focused),
                    child: _keep(
                        tool,
                        surface(_panel(directory: false, bottom: bottom),
                            bottom ? w - x : size, toolHeight)),
                  ),
                ),
              if (tool && dock && (!bottom || toolPad == 0))
                Positioned(
                  right: bottom ? 0 : size,
                  left: bottom ? x : null,
                  top: bottom ? null : 0,
                  bottom: bottom ? size : 0,
                  child: _divider(bottom, size, min, max),
                ),
              // A drag only moves this guide. The reader lays out at its final
              // size once on release instead of paginating at pointer frequency.
              if (_preview case final value?)
                Positioned(
                  right: bottom ? 0 : value,
                  left: bottom ? x : null,
                  top: bottom ? null : 0,
                  bottom: bottom ? value : 0,
                  width: bottom ? null : 2,
                  height: bottom ? 2 : null,
                  child: IgnorePointer(
                      child: ColoredBox(
                          color: Theme.of(context).colorScheme.primary)),
                ),
            ]);
          }),
        ));
  }
}
