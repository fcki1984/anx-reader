import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/utils/webView/library_webview.dart';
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
    this.answerText = '',
  });

  final ParsedToolStep step;
  final String? sessionId;
  final String answerText;
  final ValueChanged<String> onDraft;
  final Set<int> citationNumbers;
  final ValueChanged<int> onCite;

  bool get _enabled =>
      SessionTools(sessionId).enabled.contains(VisualizationTool.id);

  ({Map<String, dynamic>? doc, String text, bool oversize}) _read() {
    // A reply may be the only available text for older saved calls. Never
    // derive a displayable answer from tool output, errors or script content.
    final fallback = (doc: null, text: answerText.trim(), oversize: false);
    if (step.name != VisualizationTool.id || step.status == 'pending') {
      return fallback;
    }
    try {
      final input = jsonDecode(step.input ?? '');
      if (input is! Map<String, dynamic>) return fallback;
      final text = VisualizationTool.textFromInput(input) ?? fallback.text;
      if (step.status == 'failed') {
        return (doc: null, text: text, oversize: input['oversize'] == true);
      }
      if (step.status != 'success') return fallback;
      if (jsonDecode(step.output ?? '')
          case {
            'name': VisualizationTool.id,
            'status': 'ok',
            'data': {'accepted': true}
          }) {
        try {
          VisualizationTool.validate(input);
          return (doc: input, text: text, oversize: false);
        } on FormatException {
          final source = input['html'];
          return (
            doc: null,
            text: text,
            oversize: source is String && !visualizationFits(source)
          );
        }
      }
    } on FormatException {
      return fallback;
    }
    return fallback;
  }

  Future<void> _open(BuildContext context, String title, String text,
      {String? html}) async {
    if (html != null && !_enabled) return;
    final draft = await Navigator.of(context).push<String>(MaterialPageRoute(
        fullscreenDialog: true,
        builder: (_) => VisualizationPage(
            title: title, html: html, text: text, sessionId: sessionId)));
    if (context.mounted && html != null && draft != null && _enabled) {
      onDraft(draft);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l = L10n.of(context);
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final (:doc, :text, :oversize) = _read();
    final canOpen = doc != null && _enabled;
    final pending = step.status == 'pending';
    final title = doc?['title'] as String?;
    String readText() => text.isNotEmpty || doc == null
        ? text
        : VisualizationTool.legacyText(doc['html'] as String);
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
              else ...[
                const SizedBox(height: 4),
                if (canOpen)
                  Text(l.aiVisualizationLocal,
                      style: theme.textTheme.bodySmall
                          ?.copyWith(color: colors.onSurfaceVariant))
                else
                  Text(oversize
                      ? l.aiVisualizationOversize
                      : doc == null
                          ? l.aiVisualizationFallback
                          : l.aiVisualizationDisabled),
                if (doc == null && answerText.trim().isEmpty)
                  SelectableText(text.isEmpty ? l.aiVisualizationNoText : text),
                if (doc != null || answerText.trim().isNotEmpty)
                  Wrap(
                      spacing: 8,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        if (canOpen)
                          FilledButton.tonalIcon(
                              onPressed: () => _open(
                                  context, title!, readText(),
                                  html: doc['html']),
                              icon: const Icon(Icons.open_in_full, size: 17),
                              label: Text(l.aiVisualizationOpen)),
                        TextButton.icon(
                            onPressed: () => _open(context,
                                title ?? l.aiVisualizationName, readText()),
                            icon: const Icon(Icons.subject, size: 17),
                            label: Text(l.aiVisualizationReadText)),
                      ]),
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
      this.text = '',
      required this.sessionId});
  final String title;
  final String? html;
  final String text;
  final String? sessionId;

  bool get supported => AnxPlatform.isAndroid || WindowsWebView.current != null;

  @override
  State<VisualizationPage> createState() => _VisualizationPageState();
}

class _VisualizationPageState extends State<VisualizationPage> {
  Timer? _timer;
  bool _busy = false;
  bool _ready = false;
  bool _failed = false;
  bool _textOnly = false;
  int _polls = 0;
  late final String _html = visualizationDocument(
      html: widget.html!,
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
    if (mounted && !_failed && !_textOnly) setState(() => _failed = true);
  }

  Future<void> _poll(InAppWebViewController controller) async {
    if (!mounted ||
        _busy ||
        _failed ||
        _textOnly ||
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
      if (!mounted ||
          _failed ||
          _textOnly ||
          ModalRoute.of(context)?.isCurrent != true) return;
      if (value == false) {
        _fail();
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
      if (mounted &&
          !_failed &&
          !_textOnly &&
          yes == true &&
          ModalRoute.of(context)?.isCurrent == true) {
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
    final showView =
        widget.html != null && widget.supported && !_failed && !_textOnly;
    return Scaffold(
      appBar: AppBar(
          title:
              Text(widget.title, maxLines: 1, overflow: TextOverflow.ellipsis),
          leading: const CloseButton(),
          actions: [
            if (showView)
              TextButton(
                onPressed: () {
                  _timer?.cancel();
                  setState(() => _textOnly = true);
                },
                child: Text(l.aiVisualizationReadText),
              ),
          ]),
      body: SafeArea(
          child: !showView
              ? SingleChildScrollView(
                  padding: const EdgeInsets.all(20),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      if (widget.html != null && !_textOnly)
                        Padding(
                          padding: const EdgeInsets.only(bottom: 12),
                          child: Text(l.aiVisualizationFallback),
                        ),
                      SelectableText(widget.text.isEmpty
                          ? l.aiVisualizationNoText
                          : widget.text),
                    ],
                  ))
              : Column(children: [
                  if (!_ready) const LinearProgressIndicator(),
                  Expanded(
                      key: const ValueKey('visualization-surface'),
                      child: LibraryWebView(builder: (environment) {
                        _timer ??= Timer(const Duration(seconds: 10), _fail);
                        return InAppWebView(
                          webViewEnvironment: environment,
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
                          onRenderProcessGone: (_, __) => _fail(),
                          onProcessFailed: (_, __) => _fail(),
                          onReceivedError: (_, request, __) {
                            if (request.isForMainFrame == true) _fail();
                          },
                          onWebViewCreated: (controller) {
                            if (!mounted || _failed || _textOnly) return;
                            _timer?.cancel();
                            _timer = Timer.periodic(
                                const Duration(milliseconds: 350),
                                (_) => _poll(controller));
                          },
                          onPermissionRequest: (_, request) =>
                              PermissionResponse(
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
                        );
                      }))
                ])),
    );
  }
}
