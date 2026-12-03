// More › Tools › Speaker care: clean the speakers (water, dust, the earpiece) and test the
// speakers, the earpiece, the mics and headphones. Each row opens a sheet that runs it.

import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart';

import '../../../library/home/leading_space_trim.dart';
import '../../../library/library_widgets.dart';
import '../media_tool_widgets.dart';
import 'speaker_care_controller.dart';
import 'speaker_care_port.dart';
import 'speaker_care_programs.dart';
import 'speaker_care_sheets.dart';

/// The keys of the screen's rows, for tests.
abstract final class SpeakerCareKeys {
  static ValueKey<String> program(CareProgramId id) => ValueKey('speaker-care-${id.name}');
  static const micTest = ValueKey('speaker-care-mic-test');
  static const autoCheck = ValueKey('speaker-care-auto-check');
  static const toneGenerator = ValueKey('speaker-care-tone-generator');
  static const summary = ValueKey('speaker-care-summary');
}

const Map<CareProgramId, IconData> _icons = {
  CareProgramId.waterEject: DovoIcons.water,
  CareProgramId.dustRemoval: DovoIcons.dust,
  CareProgramId.deepClean: DovoIcons.deepClean,
  CareProgramId.earpieceClean: DovoIcons.earpiece,
  CareProgramId.speakerTest: DovoIcons.speaker,
  CareProgramId.stereoTest: DovoIcons.stereo,
  CareProgramId.earpieceTest: DovoIcons.earpiece,
  CareProgramId.frequencySweep: DovoIcons.sweep,
  CareProgramId.loudnessTest: DovoIcons.volumeHigh,
  CareProgramId.headphoneTest: DovoIcons.headphones,
};

/// "40 s", "1 min", "3 min".
String careLengthLabel(Duration length) {
  final seconds = length.inSeconds;
  return seconds < 60 ? '$seconds s' : '${(seconds / 60).round()} min';
}

class DovoSpeakerCareScreen extends ConsumerStatefulWidget {
  const DovoSpeakerCareScreen({super.key, required this.onBack});

  final VoidCallback onBack;

  static const String title = 'Speaker care';
  static const String subtitle = 'Clean and test your speakers and mic';

  @override
  ConsumerState<DovoSpeakerCareScreen> createState() => _DovoSpeakerCareScreenState();
}

class _DovoSpeakerCareScreenState extends ConsumerState<DovoSpeakerCareScreen> {
  /// Refreshes the rest countdown on the clean rows.
  Timer? _restTicker;
  bool _earpiece = true;

  @override
  void initState() {
    super.initState();
    final port = ref.read(speakerCarePortProvider);
    port?.route().then((route) {
      if (mounted && !route.earpiece) setState(() => _earpiece = false);
    });
  }

  @override
  void dispose() {
    _restTicker?.cancel();
    super.dispose();
  }

  void _keepTicking(bool resting) {
    if (!resting) {
      _restTicker?.cancel();
      _restTicker = null;
    } else {
      _restTicker ??= Timer.periodic(const Duration(seconds: 1), (_) {
        if (mounted) setState(() {});
      });
    }
  }

  bool _shown(CareProgram program) => _earpiece || program.output != CareOutput.earpiece;

  @override
  Widget build(BuildContext context) {
    ref.watch(speakerCareCooldownProvider);
    final now = ref.watch(speakerCareClockProvider)();
    final rest = ref.read(speakerCareCooldownProvider.notifier).leftAt(now);
    _keepTicking(rest != null);
    final records = ref.watch(speakerCareRecordsProvider).value ?? const CareRecords();
    final tests = careTests.where((p) => p.id != CareProgramId.headphoneTest && _shown(p));
    final headphoneTest = careTests.firstWhere((p) => p.id == CareProgramId.headphoneTest);

    return MediaToolPage(
      title: DovoSpeakerCareScreen.title,
      subtitle: DovoSpeakerCareScreen.subtitle,
      onBack: widget.onBack,
      children: [
        const LeadingSpaceTrim.toFirstText(child: DovoLibrarySectionHeader('Clean', topSpacing: 0)),
        DovoLibraryGroup(
          children: [
            for (final program in careCleans.where(_shown)) _programRow(program, rest: rest),
          ],
        ),
        const MediaToolFootnote('Volume set for cleaning · restored when done'),
        const DovoLibrarySectionHeader('Test'),
        DovoLibraryGroup(
          children: [
            for (final program in tests) _programRow(program),
            _row(
              key: SpeakerCareKeys.micTest,
              icon: DovoIcons.mic,
              title: 'Microphone test',
              description: 'Record and play back each mic',
              onTap: () => showMicTestSheet(context),
            ),
          ],
        ),
        const DovoLibrarySectionHeader('Check'),
        DovoLibraryGroup(
          children: [
            _row(
              key: SpeakerCareKeys.autoCheck,
              icon: DovoIcons.response,
              title: 'Auto check',
              description: 'The mic measures the speaker and scores it',
              onTap: () => showAutoCheckSheet(context),
            ),
            _row(
              key: SpeakerCareKeys.toneGenerator,
              icon: DovoIcons.tone,
              title: 'Tone generator',
              description: 'Any tone from 20 Hz to 20 kHz',
              onTap: () => showToneSheet(context),
            ),
            _programRow(headphoneTest),
          ],
        ),
        MediaToolFootnote(careSummary(records, now), key: SpeakerCareKeys.summary),
      ],
    );
  }

  Widget _programRow(CareProgram program, {Duration? rest}) {
    final resting = program.cleans && rest != null;
    return _row(
      key: SpeakerCareKeys.program(program.id),
      icon: _icons[program.id]!,
      title: program.title,
      description: program.description,
      value: resting ? 'Rest ${formatCareTime(rest)}' : careLengthLabel(program.duration),
      enabled: !resting,
      onTap: () => showCareRunSheet(context, program),
    );
  }

  Widget _row({
    required Key key,
    required IconData icon,
    required String title,
    required String description,
    required VoidCallback onTap,
    String? value,
    bool enabled = true,
  }) =>
      DovoListTile(
        key: key,
        leading: DovoIconTile(icon),
        title: title,
        subtitle: description,
        value: value,
        enabled: enabled,
        borderRadius: BorderRadius.zero,
        semanticLabel: value == null ? '$title, $description' : '$title, $description, $value',
        onTap: onTap,
      );
}
