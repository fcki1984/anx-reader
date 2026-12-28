import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/main.dart';
import 'package:anx_reader/service/sync/cloud/cloud_service_profile.dart';
import 'package:anx_reader/service/tts/base_tts.dart';
import 'package:anx_reader/service/tts/online_tts.dart';
import 'package:anx_reader/service/tts/tts_handler.dart';
import 'package:anx_reader/service/tts/tts_service.dart' as tts_svc;
import 'package:anx_reader/widgets/reading_page/widget_title.dart';
import 'package:anx_reader/page/settings_page/narrate.dart';
import 'package:anx_reader/widgets/reading_page/more_settings/more_settings.dart';
import 'package:anx_reader/widgets/reading_page/reader_panel.dart';
import 'package:flutter/material.dart';
import 'package:iconsx_plus/iconsx_plus.dart';

class TtsWidget extends StatefulWidget {
  const TtsWidget({super.key});

  @override
  State<TtsWidget> createState() => _TtsWidgetState();
}

class _TtsWidgetState extends State<TtsWidget> {
  String _getTtsServiceLabel(BuildContext context) {
    final service = TtsHandler().activeService;
    if (service == tts_svc.TtsService.system) {
      return L10n.of(context).ttsTypeSystem;
    }
    return (TtsHandler().tts as OnlineTts).backend.getLabel(context);
  }

  @override
  Widget build(BuildContext context) {
    final playback = TtsHandler().ttsStateNotifier;
    return ListenableBuilder(
      listenable: Listenable.merge([playback, Prefs(), CloudServiceProfile.changes]),
      builder: (context, child) {
        final ttsState = playback.value;

        Widget volume() {
          return Row(
            children: [
              Text(L10n.of(context).ttsVolume),
              Expanded(
                child: Slider(
                  value: TtsHandler().volume,
                  onChanged: (newVolume) {
                    setState(() {
                      TtsHandler().volume = newVolume;
                    });
                  },
                  min: 0.0,
                  max: 1.0,
                  divisions: 10,
                  label: TtsHandler().volume.toStringAsFixed(1),
                ),
              ),
            ],
          );
        }

        Widget pitch() {
          return Row(
            children: [
              Text(L10n.of(context).ttsPitch),
              Expanded(
                child: Slider(
                  value: TtsHandler().pitch,
                  onChanged: !TtsHandler().supportsPitch
                      ? null
                      : (newPitch) {
                          setState(() {
                            TtsHandler().pitch = newPitch;
                          });
                        },
                  min: 0.5,
                  max: 2.0,
                  divisions: 15,
                  label: TtsHandler().pitch.toStringAsFixed(1),
                ),
              ),
            ],
          );
        }

        Widget rate() {
          return Row(
            children: [
              Text(L10n.of(context).ttsRate),
              Expanded(
                child: Slider(
                  value: TtsHandler().rate,
                  onChanged: !TtsHandler().supportsRate
                      ? null
                      : (newRate) {
                          setState(() {
                            TtsHandler().rate = newRate;
                          });
                        },
                  min: TtsHandler().minimumRate,
                  max: 2.0,
                  divisions: TtsHandler().minimumRate == 0.25
                      ? 35
                      : ((2 - TtsHandler().minimumRate) * 10).round(),
                  label: TtsHandler().rate.toStringAsFixed(2),
                ),
              ),
            ],
          );
        }

        Widget sliders() {
          return Padding(
            padding: const EdgeInsets.fromLTRB(20, 5, 20, 0),
            child: Column(
              children: [
                volume(),
                pitch(),
                rate(),
                Row(
                  children: [
                    Text(L10n.of(context).ttsType),
                    const Spacer(),
                    GestureDetector(
                      onTap: () {
                        showReaderSheet(
                          context: context,
                          sheetAnimationStyle:
                              MediaQuery.disableAnimationsOf(context)
                                  ? AnimationStyle.noAnimation
                                  : null,
                          isScrollControlled: true,
                          builder: (context) {
                            return FractionallySizedBox(
                              heightFactor: 0.7,
                              child: Padding(
                                padding: const EdgeInsets.only(top: 16.0),
                                child: const NarrateSettings(),
                              ),
                            );
                          },
                        ).then((_) {
                          // Refresh state if needed when sheet closes
                          if (mounted) setState(() {});
                        });
                      },
                      child: Row(
                        children: [
                          Text(
                            _getTtsServiceLabel(context),
                            style: TextStyle(
                              color: Theme.of(context).colorScheme.primary,
                              fontWeight: FontWeight.bold,
                            ),
                          ),
                          const SizedBox(width: 4),
                          Icon(
                            Icons.arrow_forward_ios,
                            size: 14,
                            color: Theme.of(context).colorScheme.primary,
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ],
            ),
          );
        }

        Widget buttons() {
          return Row(
            mainAxisAlignment: MainAxisAlignment.spaceAround,
            children: [
              IconButton(
                onPressed: TtsHandler().playPreviousSection,
                icon: const Icon(EvaIcons.arrowhead_left),
              ),
              IconButton(
                onPressed: () {
                  TtsHandler().playPrevious();
                },
                icon: const Icon(EvaIcons.chevron_left),
              ),
              IconButton(
                onPressed: () async {
                  ttsState == TtsStateEnum.playing
                      ? audioHandler.pause()
                      : audioHandler.play();
                },
                icon: ttsState == TtsStateEnum.playing
                    ? const Icon(EvaIcons.pause_circle_outline)
                    : const Icon(EvaIcons.play_circle_outline),
              ),
              IconButton(
                onPressed: () {
                  audioHandler.stop();
                },
                icon: const Icon(EvaIcons.stop_circle_outline),
              ),
              IconButton(
                onPressed: () {
                  TtsHandler().playNext();
                },
                icon: const Icon(EvaIcons.chevron_right),
              ),
              IconButton(
                onPressed: TtsHandler().playNextSection,
                icon: const Icon(EvaIcons.arrowhead_right),
              ),
            ],
          );
        }

        Widget stopTimerWidget() {
          final timer = TtsHandler().timer;
          return ValueListenableBuilder<int>(
            valueListenable: timer,
            builder: (context, minutes, _) => Padding(
              padding: const EdgeInsets.fromLTRB(20, 5, 20, 0),
              child: Row(
                children: [
                  const Icon(EvaIcons.clock_outline),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Slider(
                      value: minutes.toDouble(),
                      onChanged: (value) => timer.setMinutes(value.round()),
                      min: 0,
                      max: 60,
                      divisions: 60,
                      label: L10n.of(context).commonMinutesFull(minutes),
                    ),
                  ),
                  Text(L10n.of(context).ttsStopAfter(minutes)),
                ],
              ),
            ),
          );
        }

        return Container(
          padding: const EdgeInsets.symmetric(horizontal: 16.0),
          child: Column(
            children: [
              widgetTitle(
                L10n.of(context).ttsNarrator,
                ReadingSettings.style,
              ),
              buttons(),
              const Divider(),
              stopTimerWidget(),
              sliders(),
            ],
          ),
        );
      },
    );
  }
}
