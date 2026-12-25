import 'package:flutter/material.dart';
import 'package:skeletonizer/skeletonizer.dart';

class ChatLoading extends StatelessWidget {
  const ChatLoading({super.key, this.text = false});

  final bool text;

  @override
  Widget build(BuildContext context) {
    if (MediaQuery.disableAnimationsOf(context)) {
      return Center(
          child: Icon(Icons.hourglass_top,
              semanticLabel: MaterialLocalizations.of(context)
                  .refreshIndicatorSemanticLabel));
    }
    return text
        ? Skeletonizer.zone(child: Bone.multiText())
        : const Center(child: CircularProgressIndicator());
  }
}
