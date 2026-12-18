import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/providers/sync.dart';
import 'package:anx_reader/widgets/bookshelf/sync_status_bottom_sheet.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

class SyncButton extends ConsumerStatefulWidget {
  const SyncButton({super.key});

  @override
  ConsumerState createState() => _SyncButtonState();
}

class _SyncButtonState extends ConsumerState<SyncButton>
    with SingleTickerProviderStateMixin {
  late final AnimationController _syncAnimationController;
  late final Animation<double> _animation;

  @override
  void initState() {
    super.initState();
    _syncAnimationController = AnimationController(
      vsync: this,
      duration: const Duration(seconds: 1),
    );

    _animation = Tween(begin: 1.0, end: 0.0).animate(_syncAnimationController);
  }

  @override
  void dispose() {
    _syncAnimationController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final isSyncing = ref.watch(syncProvider.select((s) => s.isSyncing));
    final prefs = Prefs();
    final t = L10n.of(context);
    final report = prefs.syncV2Enabled && prefs.webdavStatus
        ? ref.watch(syncV2ReportProvider).valueOrNull
        : null;
    final reviews = prefs.syncV2Enabled && prefs.webdavStatus
        ? ref.watch(readingConflictsProvider).valueOrNull?.length ?? 0
        : 0;
    final pending = (report?.failedModules.length ?? 0) + reviews;
    final rotate = isSyncing &&
        !prefs.eInkMode &&
        !MediaQuery.disableAnimationsOf(context);
    if (rotate != _syncAnimationController.isAnimating) {
      if (rotate) {
        _syncAnimationController.repeat();
      } else {
        _syncAnimationController.reset();
      }
    }
    return IconButton(
      tooltip: isSyncing
          ? t.webdavSyncing
          : pending > 0
              ? t.syncV2Pending(pending)
              : t.syncV2ResultDetails,
      icon: isSyncing
          ? RepaintBoundary(
              child: RotationTransition(
                turns: _animation,
                child: const Icon(Icons.sync),
              ),
            )
          : pending > 0
              ? Badge.count(
                  count: pending,
                  child: const Icon(Icons.sync_problem_outlined))
              : Icon(report == null ? Icons.sync : Icons.cloud_done_outlined),
      onPressed: () {
        showSyncStatusBottomSheet(context);
      },
    );
  }
}
