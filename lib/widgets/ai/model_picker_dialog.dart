import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/service/config/service_endpoint.dart';
import 'package:anx_reader/models/ai_provider.dart';
import 'package:anx_reader/service/ai/ai_model_service.dart';
import 'package:anx_reader/widgets/common/anx_button.dart';
import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;

/// Only returns additions. A gateway's list may omit previously saved models.
Future<List<String>?> showModelPickerDialog({
  required BuildContext context,
  required AiProvider provider,
}) {
  return showDialog<List<String>>(
    context: context,
    builder: (_) => _ModelPickerDialog(provider: provider),
  );
}

class _ModelPickerDialog extends StatefulWidget {
  const _ModelPickerDialog({required this.provider});

  final AiProvider provider;

  @override
  State<_ModelPickerDialog> createState() => _ModelPickerDialogState();
}

class _ModelPickerDialogState extends State<_ModelPickerDialog> {
  late final _saved = widget.provider.availableModels.toSet();
  final _selected = <String>{};
  final _manual = TextEditingController();
  List<String> _models = [];
  String _filter = '';
  String? _error;
  bool _isFetching = false;

  @override
  void dispose() {
    _manual.dispose();
    super.dispose();
  }

  Future<void> _fetchModels() async {
    final provider = widget.provider;
    final l10n = L10n.of(context);
    final key = provider.currentApiKey;
    if (!validServiceAddress(provider.url) ||
        key == null ||
        key.trim().isEmpty) {
      setState(() => _error = l10n.aiCatalogMissing);
      return;
    }
    FocusScope.of(context).unfocus();
    setState(() {
      _isFetching = true;
      _error = null;
    });
    try {
      final models = await fetchAiModels(
        serviceId: 'ai-provider:${provider.id}',
        protocol: provider.protocol,
        url: provider.url,
        apiKey: key,
      );
      if (!mounted) return;
      _models = models;
      if (models.isEmpty) _error = l10n.settingsAiProviderNoModelsFound;
    } catch (error) {
      _error = error is http.ClientException &&
              RegExp(r'^HTTP \d{3}$').hasMatch(error.message)
          ? l10n.settingsAiProviderFetchModelsFailed(error.message)
          : l10n.aiCatalogFetchFailed;
    } finally {
      if (mounted) setState(() => _isFetching = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = L10n.of(context);
    final theme = Theme.of(context);
    final typed = _manual.text
        .split('\n')
        .map((id) => id.trim())
        .where((id) => id.isNotEmpty)
        .toSet();
    final additions = {..._selected, ...typed}..removeAll(_saved);
    final filtered =
        _models.where((id) => id.toLowerCase().contains(_filter)).toList();

    return Dialog(
      insetPadding: const EdgeInsets.all(16),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 480, maxHeight: 620),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Flexible(
              child: CustomScrollView(
                shrinkWrap: true,
                slivers: [
                  SliverPadding(
                    padding: const EdgeInsets.fromLTRB(20, 20, 20, 0),
                    sliver: SliverList.list(children: [
                      Text(l10n.aiCatalogAdd,
                          style: theme.textTheme.titleLarge),
                      const SizedBox(height: 16),
                      TextField(
                        controller: _manual,
                        minLines: 1,
                        maxLines: 4,
                        autocorrect: false,
                        enableSuggestions: false,
                        onChanged: (_) => setState(() {}),
                        decoration: InputDecoration(
                          labelText: l10n.aiCatalogManual,
                          border: const OutlineInputBorder(),
                        ),
                      ),
                      if (_models.isEmpty) ...[
                        const SizedBox(height: 12),
                        AnxButton.outlined(
                          onPressed: _fetchModels,
                          isLoading: _isFetching,
                          child: Text(l10n.settingsAiProviderFetchModels),
                        ),
                      ],
                      if (_error != null)
                        Padding(
                          padding: const EdgeInsets.only(top: 8),
                          child: Text(_error!,
                              style: TextStyle(color: theme.colorScheme.error)),
                        ),
                      if (_models.isNotEmpty) ...[
                        const SizedBox(height: 12),
                        TextField(
                          onChanged: (value) => setState(
                              () => _filter = value.trim().toLowerCase()),
                          decoration: InputDecoration(
                            prefixIcon: const Icon(Icons.search),
                            hintText: l10n.aiCatalogFilter,
                          ),
                        ),
                        if (filtered.isEmpty) Text(l10n.aiCatalogNoResults),
                      ],
                    ]),
                  ),
                  SliverList.builder(
                    itemCount: filtered.length,
                    itemBuilder: (_, index) {
                      final id = filtered[index];
                      final locked = _saved.contains(id) || typed.contains(id);
                      return CheckboxListTile(
                        title: Text(id),
                        value: locked || _selected.contains(id),
                        onChanged: locked
                            ? null
                            : (checked) {
                                setState(() {
                                  if (checked == true) {
                                    _selected.add(id);
                                  } else {
                                    _selected.remove(id);
                                  }
                                });
                              },
                      );
                    },
                  ),
                ],
              ),
            ),
            Padding(
              padding: const EdgeInsets.all(12),
              child: OverflowBar(
                alignment: MainAxisAlignment.end,
                spacing: 8,
                children: [
                  TextButton(
                    onPressed: () => Navigator.pop(context),
                    child: Text(l10n.commonCancel),
                  ),
                  AnxButton(
                    onPressed: additions.isEmpty
                        ? null
                        : () => Navigator.pop(context, additions.toList()),
                    child: Text(l10n.aiCatalogAddCount(additions.length)),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
