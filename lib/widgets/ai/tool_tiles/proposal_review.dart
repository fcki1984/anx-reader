import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/service/ai/tools/tool_proposal.dart';
import 'package:anx_reader/utils/toast/common.dart';
import 'package:flutter/material.dart';

String? proposalStatus(L10n l, ToolProposal? proposal, String? sessionId) {
  if (proposal == null) return null;
  if (proposal.applied) return l.toolApplied;
  if (proposal.pendingHere(sessionId)) return l.toolPending;
  return proposal.canReview(sessionId) ? l.toolReviewHere : l.toolStale;
}

class ProposalReviewButton extends StatelessWidget {
  const ProposalReviewButton(
      {super.key,
      required this.proposal,
      required this.sessionId,
      required this.onReviewed});

  final ToolProposal proposal;
  final String? sessionId;
  final VoidCallback onReviewed;

  @override
  Widget build(BuildContext context) {
    final l = L10n.of(context);
    final id = sessionId;
    if (id == null || !proposal.canReview(id) || proposal.pendingHere(id)) {
      return const SizedBox.shrink();
    }
    return TextButton.icon(
        label: Text(l.toolRecheck),
        icon: const Icon(Icons.preview_outlined),
        onPressed: () async {
          try {
            final preview = await proposal.review(id);
            if (!context.mounted) return;
            final ok = await showDialog<bool>(
                context: context,
                builder: (ctx) => AlertDialog(
                      title: Text(l.toolRecheck),
                      scrollable: true,
                      content: Text([
                        l.toolReviewTargets,
                        ...preview.targets,
                        if (proposal.name == 'create_book_note') ...[
                          if (preview.note == null)
                            l.toolReviewNewNote
                          else ...[
                            l.toolReviewCurrentNote,
                            preview.note!,
                          ],
                          '↓',
                          proposal.plan['readerNote'].toString(),
                        ],
                      ].join('\n')),
                      actions: [
                        TextButton(
                            onPressed: () => Navigator.pop(ctx),
                            child: Text(l.commonCancel)),
                        FilledButton(
                            onPressed: () => Navigator.pop(ctx, true),
                            child: Text(l.toolReviewAccept)),
                      ],
                    ));
            if (!context.mounted || ok != true) return;
            await proposal.confirmReview(id, preview);
            if (context.mounted) onReviewed();
          } catch (_) {
            if (context.mounted) AnxToast.show(l.toolStale);
          }
        });
  }
}
