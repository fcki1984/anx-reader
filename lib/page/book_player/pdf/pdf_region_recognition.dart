import 'dart:typed_data';

import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/ai_provider.dart';
import 'package:anx_reader/page/settings_page/ocr.dart';
import 'package:anx_reader/service/ai/ai_ocr_service.dart';
import 'package:anx_reader/service/ai/langchain_runner.dart';
import 'package:anx_reader/service/pdf_ocr/vision_ocr.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

/// Both PDF crop entry points use the same explicit destination and consent.
/// This quick transcription never writes a page layer or sends book metadata.
Future<String?> recognizePdfRegion(BuildContext context, Uint8List png,
    {required bool allowCopy}) async {
  final model = VisionOcr.configured();
  return showDialog<String>(
    context: context,
    builder: (_) =>
        _RegionResult(image: png, model: model, allowCopy: allowCopy),
  );
}

class _RegionResult extends StatefulWidget {
  const _RegionResult(
      {required this.image, required this.model, required this.allowCopy});
  final Uint8List image;
  final AiProvider? model;
  final bool allowCopy;

  @override
  State<_RegionResult> createState() => _RegionResultState();
}

class _RegionResultState extends State<_RegionResult> {
  final _runner = CancelableLangchainRunner();
  String? _result;
  bool _running = false;
  bool _failed = false;
  bool _copied = false;

  Future<void> _run(bool formula) async {
    if (_running || widget.model == null) return;
    setState(() {
      _running = true;
      _failed = false;
    });
    try {
      final result = await AiOcrService.recognizeImageStream(widget.image,
          formula: formula,
          provider: widget.model,
          runner: _runner,
          isCurrent: () => mounted).last;
      if (mounted)
        setState(() {
          _result = result.isEmpty ? null : result;
          _failed = result.isEmpty;
        });
    } catch (_) {
      if (mounted) setState(() => _failed = true);
    } finally {
      if (mounted) setState(() => _running = false);
    }
  }

  @override
  void dispose() {
    _runner.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l = L10n.of(context);
    final model = widget.model;
    final result = _result;
    return AlertDialog(
      scrollable: true,
      title: Text(result == null ? l.ocrRegionSelect : l.ocrRegionPreview),
      content: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          if (model == null)
            const OcrModelTile()
          else ...[
            Text(VisionOcr.destination(model),
                style: Theme.of(context).textTheme.titleSmall),
            const SizedBox(height: 8),
            if (result != null)
              widget.allowCopy ? SelectableText(result) : Text(result)
            else ...[
              Text(l.ocrRegionConfirm),
              if (_failed) Text(l.pdfOcrError),
              if (_running) const LinearProgressIndicator(),
            ],
          ],
        ],
      ),
      actions: [
        TextButton(
            onPressed: () => Navigator.pop(context),
            child: Text(l.commonCancel)),
        if (result != null) ...[
          if (widget.allowCopy)
            IconButton(
                tooltip: l.commonCopy,
                icon: Icon(_copied ? Icons.check : Icons.copy_outlined),
                onPressed: () async {
                  await Clipboard.setData(ClipboardData(text: result));
                  if (mounted) setState(() => _copied = true);
                }),
          FilledButton(
              onPressed: () => Navigator.pop(context, result),
              child: Text(l.commonOk)),
        ] else if (model != null && !_running) ...[
          OutlinedButton(
              onPressed: () => _run(true), child: Text(l.ocrRegionFormula)),
          FilledButton(
              onPressed: () => _run(false), child: Text(l.ocrRegionText)),
        ],
      ],
    );
  }
}
