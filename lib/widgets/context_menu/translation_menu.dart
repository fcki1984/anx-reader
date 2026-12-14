import 'dart:async';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/enums/lang_list.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/service/translate/index.dart';
import 'package:flutter/material.dart';
import 'package:pointer_interceptor/pointer_interceptor.dart';

class TranslationMenu extends StatefulWidget {
  const TranslationMenu({
    super.key,
    required this.content,
    required this.decoration,
    required this.axis,
    this.contextText,
    this.translate,
  });
  final String content;
  final BoxDecoration decoration;
  final Axis axis;
  final String? contextText;
  final Widget Function(String, {String? contextText})? translate;

  @override
  State<TranslationMenu> createState() => _TranslationMenuState();
}

class _TranslationMenuState extends State<TranslationMenu> {
  Widget? _result;
  Timer? _timer;
  bool _expanded = false;

  @override
  void initState() {
    super.initState();
    _schedule();
  }

  @override
  void didUpdateWidget(TranslationMenu oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.content != oldWidget.content ||
        widget.contextText != oldWidget.contextText) {
      _expanded = false;
      _schedule();
    }
  }

  // A changing selection or a pair of language changes should make one request.
  void _schedule() {
    _timer?.cancel();
    _result = null;
    _timer = Timer(const Duration(milliseconds: 300), () {
      final result = (widget.translate ?? translateText)(widget.content,
          contextText: widget.contextText?.trim().isNotEmpty == true
              ? widget.contextText
              : null);
      setState(() => _result = result);
    });
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  Widget _langPicker(bool from) {
    final current = from ? Prefs().translateFrom : Prefs().translateTo;
    return MenuAnchor(
      style: const MenuStyle(
        maximumSize: WidgetStatePropertyAll(Size(300, 300)),
      ),
      menuChildren: [
        for (final lang in LangListEnum.values)
          if (from || lang != LangListEnum.auto)
            PointerInterceptor(
              child: MenuItemButton(
                onPressed: () {
                  if (!mounted || current == lang) return;
                  if (from) {
                    Prefs().translateFrom = lang;
                  } else {
                    Prefs().translateTo = lang;
                  }
                  setState(_schedule);
                },
                child: Text(lang.getNative(context)),
              ),
            ),
      ],
      builder: (context, controller, child) => TextButton(
        key: ValueKey(from ? 'selection-from' : 'selection-to'),
        style: TextButton.styleFrom(
            padding: const EdgeInsets.symmetric(horizontal: 6)),
        onPressed: controller.isOpen ? controller.close : controller.open,
        child: Text(current.getNative(context),
            maxLines: 1, overflow: TextOverflow.ellipsis),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final vertical = widget.axis == Axis.vertical;
    final theme = Theme.of(context);
    return Expanded(
        child: Container(
      height: vertical
          ? double.infinity
          : (MediaQuery.sizeOf(context).height * .34)
              .clamp(150, 320)
              .toDouble(),
      width: vertical ? 178 : double.infinity,
      decoration: widget.decoration,
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
      child: SingleChildScrollView(
          child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(children: [
            Flexible(child: _langPicker(true)),
            const Icon(Icons.arrow_forward, size: 16),
            Flexible(child: _langPicker(false)),
          ]),
          InkWell(
            onTap: () => setState(() => _expanded = !_expanded),
            child: Row(children: [
              Expanded(
                  child: Text(widget.content,
                      maxLines: _expanded ? null : 2,
                      overflow: _expanded ? null : TextOverflow.ellipsis,
                      style: theme.textTheme.bodyMedium?.copyWith(
                          color: theme.colorScheme.onSurfaceVariant))),
              Icon(_expanded ? Icons.expand_less : Icons.expand_more,
                  size: 18, semanticLabel: L10n.of(context).thoughtOriginal),
            ]),
          ),
          const Divider(height: 18),
          _result ?? const LinearProgressIndicator(minHeight: 2),
        ],
      )),
    ));
  }
}
