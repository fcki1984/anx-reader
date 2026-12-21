import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/utils/get_path/macos_migration.dart';
import 'package:anx_reader/utils/get_path/storage_migration.dart';
import 'package:anx_reader/utils/platform_utils.dart';
import 'package:flutter/material.dart';

class MigrationPage extends StatefulWidget {
  final Future<void> Function(bool migrationSucceeded) onMigrationComplete;
  final MigrationCheckResult? initialCheckResult;

  const MigrationPage({
    super.key,
    required this.onMigrationComplete,
    this.initialCheckResult,
  });

  @override
  State<MigrationPage> createState() => _MigrationPageState();
}

class _MigrationPageState extends State<MigrationPage> {
  String _currentItem = '';
  int _progress = 0;
  int _total = 5;
  bool _isComplete = false;
  bool _hasFailed = false;
  String? _errorMessage;

  @override
  void initState() {
    super.initState();
    _startMigration();
  }

  Future<void> _startMigration() async {
    try {
      final checkResult =
          widget.initialCheckResult ?? await checkMigrationNeeded();

      if (!checkResult.needsMigration) {
        // No migration needed, proceed immediately on normal target path
        await widget.onMigrationComplete(true);
        return;
      }

      void update(String currentItem, int progress, int total) {
        if (mounted) {
          setState(() {
            _currentItem = currentItem;
            _progress = progress;
            _total = total;
          });
        }
      }

      final success = AnxPlatform.isWindows
          ? await performStorageMigration(
              sourcePath: checkResult.oldPath!,
              destinationPath: checkResult.newPath!,
              onProgress: update)
          : await performMigration(
              oldPath: checkResult.oldPath!,
              newPath: checkResult.newPath!,
              onProgress: update);

      if (mounted) {
        if (success) {
          setState(() {
            _isComplete = true;
          });
          // Small delay to show completion status
          await Future.delayed(const Duration(milliseconds: 500));
          await widget.onMigrationComplete(true);
        } else {
          setState(() {
            _hasFailed = true;
            _errorMessage = L10n.of(context).storageMoveFailed;
          });
          // Stay on original Documents path on failure
          await Future.delayed(const Duration(seconds: 2));
          await widget.onMigrationComplete(false);
        }
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _hasFailed = true;
          _errorMessage = L10n.of(context).storageMoveFailed;
        });
        await Future.delayed(const Duration(seconds: 2));
        await widget.onMigrationComplete(false);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = L10n.of(context);

    return Scaffold(
      body: Center(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(32.0),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(
                _isComplete
                    ? Icons.check_circle_outline
                    : _hasFailed
                        ? Icons.error_outline
                        : Icons.folder_copy_outlined,
                size: 64,
                color: _isComplete
                    ? Colors.green
                    : _hasFailed
                        ? Colors.red
                        : Theme.of(context).colorScheme.primary,
              ),
              const SizedBox(height: 24),
              Text(
                _isComplete
                    ? l10n.migrationComplete
                    : _hasFailed
                        ? l10n.migrationFailed
                        : l10n.migrationInProgress,
                style: Theme.of(context).textTheme.headlineSmall,
                textAlign: TextAlign.center,
              ),
              const SizedBox(height: 16),
              if (!_isComplete && !_hasFailed) ...[
                Text(
                  l10n.migrationDoNotClose,
                  style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                        color: Theme.of(context).colorScheme.onSurfaceVariant,
                      ),
                  textAlign: TextAlign.center,
                ),
                const SizedBox(height: 32),
                LinearProgressIndicator(
                  value: _total > 0 ? _progress / _total : null,
                ),
                const SizedBox(height: 16),
                Text(
                  _currentItem.isNotEmpty
                      ? '${l10n.migrationCurrentItem}: $_currentItem'
                      : l10n.migrationPreparing,
                  style: Theme.of(context).textTheme.bodySmall,
                ),
                const SizedBox(height: 8),
                Text(
                  '$_progress / $_total',
                  style: Theme.of(context).textTheme.bodySmall?.copyWith(
                        color: Theme.of(context).colorScheme.onSurfaceVariant,
                      ),
                ),
              ],
              if (_hasFailed && _errorMessage != null) ...[
                const SizedBox(height: 16),
                Text(
                  _errorMessage!,
                  style: Theme.of(context).textTheme.bodySmall?.copyWith(
                        color: Colors.red,
                      ),
                  textAlign: TextAlign.center,
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}
