// OWNER: UX-37
//
// The speech-model download consent (ai.md §5.5, §11.3; ux.md §12.2 step 2; ARCH §16.3, §20.2).
// It shows exactly the `ConsentDisclosure` the download will be checked against (file, size incl.
// the voice-detection model, host huggingface.co with its CDN hf.co, SHA-256) and is the ONLY place
// a `UserConsent` is constructed (ARCH §4.2 rule 8, architecture test): tapping Download builds it
// from that disclosure and hands it to [ModelConsentView.onAccept]. Nothing is remembered; every
// download asks again.

import 'package:flutter/widgets.dart';
import 'package:dovo_ai/transcription.dart' show ConsentDisclosure, UserConsent;
import 'package:dovo_ui_kit/dovo_ui_kit.dart';

import '../../../app/strings/captions_strings.dart';

/// Step 2 of 2: "Download the speech model?".
class ModelConsentView extends StatelessWidget {
  /// Creates the view for [disclosure].
  const ModelConsentView({
    super.key,
    required this.disclosure,
    required this.onAccept,
    required this.onDecline,
    this.corrupt = false,
    this.missingSpaceBytes,
    this.onOpenPrivacyPolicy,
    this.clock = DateTime.now,
  });

  /// What will be downloaded (from `ConsentDisclosure.of(spec)`).
  final ConsentDisclosure disclosure;

  /// Receives the user's consent to this one download.
  final ValueChanged<UserConsent> onAccept;

  /// "Not now".
  final VoidCallback onDecline;

  /// The installed model is damaged ("Download again").
  final bool corrupt;

  /// Free space needed when the device lacks it (Download is disabled), else null.
  final int? missingSpaceBytes;

  /// Opens the Privacy Policy; null hides the link.
  final VoidCallback? onOpenPrivacyPolicy;

  /// The time stamped on the consent.
  final DateTime Function() clock;

  void _accept() => onAccept(UserConsent.accepted(disclosure, acceptedAt: clock().toUtc()));

  @override
  Widget build(BuildContext context) {
    final d = disclosure;
    final space = missingSpaceBytes;
    return DovoSheetBody(
      key: const ValueKey('captions-consent'),
      actions: [
        DovoButtonBar(
          children: [
            DovoButton.secondary(key: const ValueKey('captions-consent-decline'), label: CaptionsStrings.notNow, onPressed: onDecline),
            DovoButton.primary(
              key: const ValueKey('captions-consent-accept'),
              label: corrupt ? CaptionsStrings.downloadAgain(d) : CaptionsStrings.download(d),
              icon: DovoIcons.download,
              onPressed: space == null ? _accept : null,
            ),
          ],
        ),
      ],
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const DovoStepIndicator(step: 2, count: 2, semanticLabel: CaptionsStrings.stepConsent),
          const SizedBox(height: DovoSpacing.md),
          const Align(
            alignment: AlignmentDirectional.centerStart,
            child: DovoIconTile(DovoIcons.download, size: 40),
          ),
          const SizedBox(height: DovoSpacing.sm),
          Semantics(
            header: true,
            child: Text(corrupt ? CaptionsStrings.consentTitleCorrupt : CaptionsStrings.consentTitle, style: DovoFlowText.headline),
          ),
          const SizedBox(height: DovoSpacing.sm),
          Text(CaptionsStrings.consentBody(d), style: DovoFlowText.body),
          const SizedBox(height: DovoSpacing.md),
          _Details(disclosure: d),
          if (space != null) ...[
            const SizedBox(height: DovoSpacing.md),
            Row(
              key: const ValueKey('captions-consent-space'),
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const DovoIcon(DovoIcons.warning, size: 18, color: DovoColors.warning),
                const SizedBox(width: DovoSpacing.sm),
                Expanded(child: Text(CaptionsStrings.notEnoughSpace(space), style: DovoFlowText.body)),
              ],
            ),
          ],
          if (onOpenPrivacyPolicy != null) ...[
            const SizedBox(height: DovoSpacing.sm),
            Align(
              alignment: AlignmentDirectional.centerStart,
              child: DovoButton.ghost(
                key: const ValueKey('captions-consent-privacy'),
                label: CaptionsStrings.privacyPolicy,
                icon: DovoIcons.privacy,
                size: DovoButtonSize.sm,
                onPressed: onOpenPrivacyPolicy,
              ),
            ),
          ],
        ],
      ),
    );
  }
}

class _Details extends StatelessWidget {
  const _Details({required this.disclosure});

  final ConsentDisclosure disclosure;

  @override
  Widget build(BuildContext context) {
    final d = disclosure;
    return Container(
      key: const ValueKey('captions-consent-details'),
      padding: const EdgeInsets.all(DovoSpacing.md),
      decoration: const BoxDecoration(
        color: DovoColors.surfaceElevatedHigher,
        borderRadius: DovoRadius.controlAll,
        border: DovoBorders.all,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(CaptionsStrings.details, style: DovoFlowText.section),
          const SizedBox(height: DovoSpacing.xs),
          _Row(label: CaptionsStrings.fileLabel, value: CaptionsStrings.fileValue(d)),
          _Row(label: CaptionsStrings.sizeLabel, value: CaptionsStrings.sizeValue(d), spoken: '${d.totalBytes} bytes'),
          _Row(label: CaptionsStrings.hostLabel, value: CaptionsStrings.hostValue(d)),
          _Row(label: CaptionsStrings.checksumLabel, value: d.sha256, mono: true),
        ],
      ),
    );
  }
}

class _Row extends StatelessWidget {
  const _Row({required this.label, required this.value, this.spoken, this.mono = false});

  final String label;
  final String value;
  final String? spoken;
  final bool mono;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.only(top: DovoSpacing.xs),
        child: Semantics(
          label: '$label: ${spoken ?? value}',
          excludeSemantics: true,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(label, style: DovoFlowText.caption),
              Text(value, style: mono ? DovoFlowText.body.copyWith(fontSize: 12, letterSpacing: 0.2) : DovoFlowText.body),
            ],
          ),
        ),
      );
}
