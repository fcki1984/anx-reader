import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/page/home_page.dart' show webViewEnvironment;
import 'package:anx_reader/service/ai/session_tools.dart';
import 'package:anx_reader/service/ai/tools/visualization_tool.dart';
import 'package:anx_reader/service/ai/visualization_document.dart';
import 'package:anx_reader/utils/ai_reasoning_parser.dart';
import 'package:anx_reader/utils/platform_utils.dart';
import 'package:flutter/material.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';

/// Only completed, accepted calls are replayable. History and incoming synced
/// data pass through the same bounds checks as a newly proposed display.
class VisualizationStepTile extends StatelessWidget {
  const VisualizationStepTile({
    super.key,
    required this.step,
    required this.sessionId,
    required this.onDraft,
    required this.citationNumbers,
    required this.onCite,
  });

  final ParsedToolStep step;
  final String? sessionId;
  final ValueChanged<String> onDraft;
  final Set<int> citationNumbers;
  final ValueChanged<int> onCite;

  bool get _enabled =>
      SessionTools(sessionId).enabled.contains(VisualizationTool.id);

  Map<String, dynamic>? _document() {
    if (step.name != VisualizationTool.id || step.status != 'success') {
      return null;
    }
    try {
      final receipt = jsonDecode(step.output ?? '');
      if (receipt
          case {
            'name': VisualizationTool.id,
            'status': 'ok',
            'data': {'accepted': true}
          }) {
        final input = jsonDecode(step.input ?? '');
        if (input is Map<String, dynamic>) {
          VisualizationTool.validate(input);
          return input;
        }
      }
    } on FormatException {
      return null;
    }
    return null;
  }

  Future<void> _open(BuildContext context, String title, String html) async {
    if (!_enabled) return;
    final draft = await Navigator.of(context).push<String>(MaterialPageRoute(
        fullscreenDialog: true,
        builder: (_) =>
            VisualizationPage(title: title, html: html, sessionId: sessionId)));
    if (context.mounted && draft != null && _enabled) onDraft(draft);
  }

  @override
  Widget build(BuildContext context) {
    final l = L10n.of(context);
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final doc = _document();
    final pending = step.status == 'pending';
    final title = doc?['title'] as String?;
    final numbers = (doc?['sources'] as List? ?? const [])
        .cast<int>()
        .where(citationNumbers.contains)
        .toSet();
    return Card(
        margin: EdgeInsets.zero,
        color: colors.surfaceContainerHigh,
        elevation: 0,
        child: Padding(
            padding: const EdgeInsets.all(14),
            child:
                Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Row(children: [
                Icon(Icons.insights_outlined, size: 20, color: colors.primary),
                const SizedBox(width: 8),
                Expanded(
                    child: Text(l.aiVisualizationName,
                        style: theme.textTheme.labelLarge
                            ?.copyWith(color: colors.primary))),
              ]),
              const SizedBox(height: 8),
              if (title != null)
                Text(title,
                    style: theme.textTheme.titleMedium
                        ?.copyWith(fontWeight: FontWeight.w600)),
              if (pending)
                const LinearProgressIndicator()
              else if (doc == null || !_enabled)
                Text(doc == null
                    ? l.aiVisualizationFallback
                    : l.aiVisualizationDisabled)
              else ...[
                const SizedBox(height: 4),
                Text(l.aiVisualizationLocal,
                    style: theme.textTheme.bodySmall
                        ?.copyWith(color: colors.onSurfaceVariant)),
                const SizedBox(height: 10),
                FilledButton.tonalIcon(
                    onPressed: () => _open(context, title!, doc['html']),
                    icon: const Icon(Icons.open_in_full, size: 17),
                    label: Text(l.aiVisualizationOpen)),
              ],
              if (numbers.isNotEmpty)
                Wrap(spacing: 6, children: [
                  for (final n in numbers)
                    ActionChip(
                        label: Text('[$n]'),
                        avatar: const Icon(Icons.format_quote, size: 16),
                        onPressed: () => onCite(n))
                ])
            ])));
  }
}

/// The trusted app chrome is outside the document. The only possible return
/// value is text that the reader has seen and confirmed in a native dialog.
class VisualizationPage extends StatefulWidget {
  const VisualizationPage(
      {super.key,
      required this.title,
      required this.html,
      required this.sessionId});
  final String title;
  final String html;
  final String? sessionId;

  @override
  State<VisualizationPage> createState() => _VisualizationPageState();
}

class _VisualizationPageState extends State<VisualizationPage> {
  Timer? _timer;
  bool _busy = false;
  bool _ready = false;
  bool _failed = false;
  int _polls = 0;
  late final String _html = visualizationDocument(
      html: widget.html,
      dark: Theme.of(context).brightness == Brightness.dark,
      language: Localizations.localeOf(context).toLanguageTag(),
      errorText: L10n.of(context).aiVisualizationFallback);

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  void _fail() {
    _timer?.cancel();
    if (mounted && !_failed) setState(() => _failed = true);
  }

  Future<void> _poll(InAppWebViewController controller) async {
    if (!mounted ||
        _busy ||
        ModalRoute.of(context)?.isCurrent != true ||
        WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed) {
      return;
    }
    _busy = true;
    try {
      if (!SessionTools(widget.sessionId)
          .enabled
          .contains(VisualizationTool.id)) {
        _fail();
        return;
      }
      final value = await controller
          .evaluateJavascript(
              source:
                  "window.anxFailed?.() ? false : window.anxReady?.() ? window.anxTakeDraft() : null")
          .timeout(const Duration(seconds: 3));
      if (!mounted || ModalRoute.of(context)?.isCurrent != true) return;
      if (value == false) {
        // The renderer shows its localized error and keeps static markup.
        _timer?.cancel();
        setState(() => _ready = true);
        return;
      }
      if (value is! String) {
        if (++_polls > 24) _fail();
        return;
      }
      if (!_ready) setState(() => _ready = true);
      if (value.trim().isEmpty || value.length > 16000) return;
      final l = L10n.of(context);
      final yes = await showDialog<bool>(
          context: context,
          builder: (ctx) => AlertDialog(
                title: Text(l.aiVisualizationDraft),
                content: SingleChildScrollView(child: Text(value)),
                actions: [
                  TextButton(
                      onPressed: () => Navigator.pop(ctx, false),
                      child: Text(l.commonCancel)),
                  FilledButton(
                      onPressed: () => Navigator.pop(ctx, true),
                      child: Text(l.aiVisualizationAdd)),
                ],
              ));
      if (mounted && yes == true && ModalRoute.of(context)?.isCurrent == true) {
        Navigator.of(context).pop(value);
      }
    } catch (_) {
      _fail();
    } finally {
      _busy = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    final l = L10n.of(context);
    final supported = AnxPlatform.isAndroid ||
        (AnxPlatform.isWindows && webViewEnvironment != null);
    return Scaffold(
      appBar: AppBar(
          title:
              Text(widget.title, maxLines: 1, overflow: TextOverflow.ellipsis),
          leading: const CloseButton()),
      body: SafeArea(
          child: !supported || _failed
              ? Center(
                  child: Padding(
                      padding: const EdgeInsets.all(24),
                      child: Text(l.aiVisualizationFallback)))
              : Column(children: [
                  if (!_ready) const LinearProgressIndicator(),
                  Expanded(
                      key: const ValueKey('visualization-surface'),
                      child: InAppWebView(
                        webViewEnvironment: webViewEnvironment,
                        initialData: InAppWebViewInitialData(
                            data: _html, baseUrl: WebUri('about:blank')),
                        initialSettings: InAppWebViewSettings(
                          javaScriptBridgeEnabled: false,
                          javaScriptBridgeForMainFrameOnly: true,
                          javaScriptHandlersForMainFrameOnly: true,
                          javaScriptCanOpenWindowsAutomatically: false,
                          supportMultipleWindows: false,
                          allowFileAccess: false,
                          allowContentAccess: false,
                          allowUniversalAccessFromFileURLs: false,
                          allowFileAccessFromFileURLs: false,
                          blockNetworkLoads: true,
                          domStorageEnabled: false,
                          geolocationEnabled: false,
                          disableContextMenu: true,
                          generalAutofillEnabled: false,
                          passwordAutosaveEnabled: false,
                          pluginScriptsForMainFrameOnly: true,
                          useShouldOverrideUrlLoading: true,
                          useShouldInterceptRequest: true,
                          useOnDownloadStart: true,
                        ),
                        onWebViewCreated: (controller) {
                          _timer?.cancel();
                          _timer = Timer.periodic(
                              const Duration(milliseconds: 350),
                              (_) => _poll(controller));
                        },
                        onPermissionRequest: (_, request) => PermissionResponse(
                            resources: request.resources,
                            action: PermissionResponseAction.DENY),
                        onDownloadStarting: (_, __) => DownloadStartResponse(
                            handled: true,
                            action: DownloadStartResponseAction.CANCEL),
                        onCreateWindow: (_, __) => false,
                        shouldOverrideUrlLoading: (_, action) => const {
                          'about:blank',
                          'about:srcdoc'
                        }.contains(action.request.url.toString())
                            ? NavigationActionPolicy.ALLOW
                            : NavigationActionPolicy.CANCEL,
                        shouldInterceptRequest: (_, request) => const {
                          'about',
                          'blob',
                          'data'
                        }.contains(request.url.scheme)
                            ? null
                            : WebResourceResponse(
                                statusCode: 403,
                                reasonPhrase: 'Blocked',
                                contentType: 'text/plain',
                                headers: const {},
                                data: Uint8List(0)),
                      ))
                ])),
    );
  }
}
