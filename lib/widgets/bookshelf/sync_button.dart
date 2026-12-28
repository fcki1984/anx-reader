import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/providers/sync.dart';
import 'package:anx_reader/providers/preferences_sync.dart';
import 'package:anx_reader/widgets/bookshelf/sync_status_bottom_sheet.dart';
import 'package:anx_reader/widgets/bookshelf/sync_local_changes.dart';
import 'package:anx_reader/widgets/book_notes/thought_review.dart';
import 'package:anx_reader/service/sync/v2/sync_v2_report.dart';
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
    final local = ref.watch(syncLocalChangesProvider);
    final enabled = prefs.cloudSyncEnabled;
    if (enabled && ref.watch(cloudAuthRevokedProvider)) {
      if (_syncAnimationController.isAnimating) {
        _syncAnimationController.reset();
      }
      return IconButton(
        tooltip: t.cloudAccessLost,
        icon: Icon(Icons.cloud_off_outlined,
            color: Theme.of(context).colorScheme.error),
        onPressed: () => showSyncStatusBottomSheet(context),
      );
    }
    final latest = enabled ? ref.watch(syncV2ReportProvider) : null;
    final reading = enabled ? ref.watch(readingConflictsProvider) : null;
    final thoughts = enabled ? ref.watch(pendingThoughtsProvider) : null;
    final deletion = enabled ? ref.watch(deletionReviewProvider) : null;
    final issues = enabled ? ref.watch(preferenceIssuesProvider) : null;
    final issueCount = issues?.isLoading == false
        ? issues?.asData?.value.where((issue) => !issue.waiting).length ?? 0
        : 0;
    final report = latest?.isLoading == false ? latest?.asData?.value : null;
    final needsDeletionReview =
        deletion?.isLoading == false && deletion?.asData?.value != null;
    final failures = {...?report?.failedModules};
    // A deletion awaiting a decision is already represented by its own card.
    if (needsDeletionReview &&
        report?.errors[SyncV2Module.library] == SyncFailure.conflict) {
      failures.remove(SyncV2Module.library);
    }
    if (issueCount > 0 &&
        (report?.errors[SyncV2Module.settings] == SyncFailure.conflict ||
            issues?.asData?.value.any((issue) => issue.failed) == true)) {
      failures.remove(SyncV2Module.settings);
    }
    final states = [latest, reading, thoughts, deletion, issues];
    final checking = states.any((s) => s?.isLoading == true);
    final pending = failures.length +
        issueCount +
        (reading?.isLoading == false ? reading?.asData?.value.length ?? 0 : 0) +
        (thoughts?.isLoading == false
            ? thoughts?.asData?.value.length ?? 0
            : 0) +
        (needsDeletionReview ? 1 : 0) +
        (states.any((s) => s?.hasError == true) ? 1 : 0) +
        local.keys.where((key) => !failures.contains(key)).length;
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
              : Icon(report == null || checking
                  ? Icons.sync
                  : Icons.cloud_done_outlined),
      onPressed: () {
        showSyncStatusBottomSheet(context);
      },
    );
  }
}
