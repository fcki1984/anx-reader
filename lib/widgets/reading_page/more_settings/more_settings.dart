import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/main.dart';
import 'package:anx_reader/page/reading_page.dart';
import 'package:anx_reader/widgets/reading_page/more_settings/other_settings.dart';
import 'package:anx_reader/widgets/reading_page/more_settings/reading_settings.dart';
import 'package:anx_reader/widgets/reading_page/more_settings/style_settings.dart';
import 'package:anx_reader/widgets/reading_page/reader_tabs.dart';
import 'package:flutter/material.dart';
import 'package:pointer_interceptor/pointer_interceptor.dart';

enum ReadingSettings { theme, style }

void showMoreSettings(ReadingSettings settings) {
  final context = navigatorKey.currentContext!;
  readingPageKey.currentState?.hideBottomBar();
  showDialog<void>(
    context: context,
    animationStyle: MediaQuery.disableAnimationsOf(context)
        ? AnimationStyle.noAnimation
        : null,
    builder: (context) {
      final l = L10n.of(context);
      final size = MediaQuery.sizeOf(context);
      return Dialog(
        child: PointerInterceptor(
          child: ConstrainedBox(
            constraints:
                BoxConstraints(maxWidth: (size.width * .8).clamp(0, 600)),
            child: ReaderTabs(
              initialIndex: settings == ReadingSettings.theme ? 0 : 1,
              maxPageHeight: size.height * .5,
              tabs: [
                Tab(text: l.readingPageReading),
                Tab(text: l.readingPageStyle),
                Tab(text: l.readingPageOther),
              ],
              children: const [
                ReadingMoreSettings(),
                StyleSettings(),
                OtherSettings()
              ],
            ),
          ),
        ),
      );
    },
  );
}
