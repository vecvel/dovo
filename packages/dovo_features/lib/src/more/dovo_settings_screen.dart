// EXTENDED: INT-101 (settings section slots: privacy, library storage, search index; BUILD_PLAN §5)

import 'dart:async';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/rendering.dart' show ScrollDirection;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:dovo_data/dovo_data.dart';
import 'package:dovo_domain/dovo_domain.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart';

import '../controllers/providers.dart';
import '../library/home/leading_space_trim.dart';
import '../library/library_widgets.dart';
import 'app_info.dart';
import 'profile_controller.dart';
import 'settings_destination.dart';
import 'settings_sections/settings_sections.dart';
import 'settings_widgets.dart';

export 'settings_sections/settings_sections.dart';

/// The Settings section that holds the editors' own settings (named like "Privacy settings").
const String settingsEditorSection = 'Editor settings';

/// Settings hub: the profile card, built-in tools, playback preferences (touch screens only) and
/// the about pages. Each row is named like the page it opens.
///
/// Opened from the phone's More page ([fromMorePage]), it shows only settings: the tools and the
/// about pages are rows of the More page there. [initialSection] scrolls to a 1.2.0 section.
class DovoSettingsScreen extends StatelessWidget {
  const DovoSettingsScreen({
    super.key,
    required this.onBack,
    required this.onNavigate,
    this.onOpenEditorSettings,
    this.sections = const SettingsSections(),
    this.fromMorePage = false,
    this.initialSection,
    this.showSpeakerCare = false,
  });

  final VoidCallback onBack;
  final ValueChanged<SettingsDestination> onNavigate;

  /// Opens the video editor's settings (`/settings/editor`). The router passes it only where the
  /// editor is available (ARCH §17.1, D-17); null hides the "Video editor" row. Routes stay
  /// explicit, so [SettingsDestination] has no editor value.
  final VoidCallback? onOpenEditorSettings;

  /// The 1.2.0 sections (privacy, library storage, search index), built by their owners and passed
  /// by the app root (INT-103). Each set builder adds its section after the Tools group; the
  /// default (none) is the 1.1 screen.
  final SettingsSections sections;

  /// Opened from the phone's More page: Speed test, Stream check, Media info, Storage and the
  /// About group are left out (the More page lists them). The top bar's Settings button on tablets
  /// and desktops opens the full screen.
  final bool fromMorePage;

  /// The section shown at the top on open (the More page's Privacy and Saved signatures rows), or
  /// null for the top of the screen.
  final SettingsSectionSlot? initialSection;

  /// Lists Speaker Care with the tools (iOS builds with the tool).
  final bool showSpeakerCare;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: DovoColors.background,
      body: DovoLibraryFrame(
        topBar: DovoLibraryTopBar(title: 'Settings', subtitle: 'Media, editors and app', onBack: onBack),
        body: LayoutBuilder(
          builder: (context, constraints) {
            final insets = DovoSpacing.pageInsets(constraints.maxWidth);
            return DovoFrameScrollView(
              padding: insets.copyWith(
                top: dovoInnerTopInset,
                bottom: MediaQuery.paddingOf(context).bottom + DovoSpacing.xxl,
              ),
              children: [
                // On phones the profile lives on the More page (owner 2026-11-22); Settings shows it
                // only where there is no More page (tablet, desktop: the gear opens Settings).
                // On phones the profile and the tools live on the More page (owner 2026-11-22);
                // Settings shows them only where there is no More page (tablet, desktop: the gear
                // opens Settings).
                if (!fromMorePage) ...[
                  ProfileCard(onTap: () => onNavigate(SettingsDestination.profile)),
                  const DovoLibrarySectionHeader('Tools', topSpacing: DovoSpacing.section),
                  DovoLibraryGroup(
                    children: [
                      _row(
                        SettingsDestination.speedTest,
                        'Speed test',
                        'Internet download, upload and ping',
                        DovoIcons.speedTest,
                      ),
                      _row(
                        SettingsDestination.streamCheck,
                        'Stream check',
                        'Test a video link before you play it',
                        DovoIcons.network,
                      ),
                      _row(
                        SettingsDestination.dataUsage,
                        'Data usage',
                        'Estimate data used by streaming',
                        DovoIcons.dataUsage,
                      ),
                      _row(
                        SettingsDestination.mediaInfo,
                        'Media info',
                        'Details of any video, audio, photo or document',
                        DovoIcons.mediaInfo,
                      ),
                      _row(
                        SettingsDestination.storage,
                        'Storage & history',
                        'History, resume points and saved data',
                        DovoIcons.storage,
                      ),
                      if (showSpeakerCare)
                        _row(
                          SettingsDestination.speakerCare,
                          'Speaker Care',
                          'Clean and test your speakers and mic',
                          DovoIcons.speaker,
                        ),
                    ],
                  ),
                ],
                // Media (owner 2026-11-25): one row per kind of media, each opening its own page;
                // Video holds playback today, and Audio, Photo and Document join here. Desktops have
                // no double-tap (a double-click toggles fullscreen), so there is nothing to show yet.
                if (context.isTouchPlatform) ...[
                  if (fromMorePage)
                    const LeadingSpaceTrim.toFirstText(child: DovoLibrarySectionHeader('Media', topSpacing: 0))
                  else
                    const DovoLibrarySectionHeader('Media'),
                  DovoLibraryGroup(
                    children: [
                      SettingsNavRow(
                        key: const ValueKey('settings-media-video'),
                        icon: DovoIcons.videos,
                        title: 'Video',
                        subtitle: 'Playback and gestures',
                        onTap: () => unawaited(Navigator.of(context).push(
                          MaterialPageRoute<void>(builder: (_) => const _VideoSettingsPage()),
                        )),
                      ),
                    ],
                  ),
                ],
                // The editors' own settings (video now; photo and document editing join here).
                if (onOpenEditorSettings case final openEditorSettings?) ...[
                  // First on the page only when Media isn't shown above it.
                  if (fromMorePage && !context.isTouchPlatform)
                    // Its capitals, not its row, sit dovoInnerTopInset under the bar.
                    const LeadingSpaceTrim.toFirstText(
                      child: DovoLibrarySectionHeader(settingsEditorSection, topSpacing: 0),
                    )
                  else
                    const DovoLibrarySectionHeader(settingsEditorSection),
                  DovoLibraryGroup(
                    children: [
                      SettingsNavRow(
                        key: const ValueKey('settings-video-editor'),
                        icon: DovoIcons.editVideo,
                        title: 'Video editor',
                        subtitle: 'Proxy media, preview quality and new projects',
                        onTap: openEditorSettings,
                      ),
                    ],
                  ),
                ],
                for (final (slot, build) in sections.ordered)
                  KeyedSubtree(
                    key: ValueKey('settings-section-${slot.name}'),
                    child:
                        slot == initialSection ? _ShowOnOpen(child: Builder(builder: build)) : Builder(builder: build),
                  ),
                if (!fromMorePage) ...[
                  const DovoLibrarySectionHeader('About'),
                  DovoLibraryGroup(
                    children: [
                      SettingsNavRow(
                        leading: const DovoLogo(size: 40, semanticLabel: null),
                        title: 'About Dovo',
                        subtitle: 'Version $dovoAppVersion',
                        onTap: () => onNavigate(SettingsDestination.about),
                      ),
                      _row(
                        SettingsDestination.privacy,
                        'Privacy Policy',
                        null,
                        DovoIcons.privacy,
                      ),
                      _row(
                        SettingsDestination.terms,
                        'Terms of Use',
                        null,
                        DovoIcons.legal,
                      ),
                    ],
                  ),
                ],
                const SizedBox(height: DovoSpacing.xl),
                const Text(
                  'Dovo $dovoAppVersion ($dovoBuildNumber)',
                  textAlign: TextAlign.center,
                  style: DovoTextStyles.caption,
                ),
              ],
            );
          },
        ),
      ),
    );
  }

  Widget _row(SettingsDestination destination, String title, String? subtitle, IconData icon) {
    return SettingsNavRow(
      icon: icon,
      title: title,
      subtitle: subtitle,
      onTap: () => onNavigate(destination),
    );
  }
}

/// Scrolls its child to the top of the screen after the first frame, and again over the next few
/// frames while sections finish loading (their height can still change), unless the user drags
/// the list first.
class _ShowOnOpen extends StatefulWidget {
  const _ShowOnOpen({required this.child});

  final Widget child;

  @override
  State<_ShowOnOpen> createState() => _ShowOnOpenState();
}

class _ShowOnOpenState extends State<_ShowOnOpen> {
  static const int _frames = 10;
  int _left = _frames;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback(_show);
  }

  void _show(Duration _) {
    if (!mounted || _left <= 0) return;
    // The user is dragging the list: leave it where they put it.
    if (Scrollable.maybeOf(context)?.position.userScrollDirection != ScrollDirection.idle) return;
    _left--;
    Scrollable.ensureVisible(context);
    WidgetsBinding.instance.addPostFrameCallback(_show);
    WidgetsBinding.instance.scheduleFrame();
  }

  @override
  Widget build(BuildContext context) => widget.child;
}

/// The profile card: "Set up your profile" until a name or contact is saved, then the avatar
/// with the name and detail. On the phone's More page, and in Settings on tablet and desktop.
class ProfileCard extends ConsumerWidget {
  const ProfileCard({super.key, required this.onTap});

  final VoidCallback onTap;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final profile = ref.watch(profileProvider).value ?? UserProfile.empty;
    final empty = profile.isEmpty;
    final name = profile.name.isNotEmpty ? profile.name : null;
    final detail = profile.email.isNotEmpty ? profile.email : (profile.phone.isNotEmpty ? profile.phone : null);
    final title = empty ? 'Set up your profile' : name ?? detail ?? 'Your profile';
    final subtitle = empty
        ? 'Add your name and contact details. They stay on this device.'
        : name != null && detail != null
            ? detail
            : 'View and edit your profile';
    // An email or phone number has nowhere to wrap, so it gets one line and an ellipsis.
    final titleIsDetail = !empty && name == null && detail != null;
    final subtitleIsDetail = !empty && name != null && detail != null;

    return DovoPressable(
      onTap: onTap,
      borderRadius: DovoRadius.mediaAll,
      semanticLabel: empty ? 'Set up your profile' : 'Profile: $title. $subtitle',
      child: DovoSurface(
        shadow: DovoShadow.subtle,
        padding: const EdgeInsets.all(DovoRowMetrics.inset),
        child: Row(
          children: [
            ProfileAvatar(initials: profile.initials, size: 52),
            const SizedBox(width: DovoSpacing.md),
            Expanded(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    title,
                    maxLines: titleIsDetail ? 1 : 2,
                    softWrap: !titleIsDetail,
                    overflow: TextOverflow.ellipsis,
                    style: DovoTextStyles.headline,
                  ),
                  const SizedBox(height: 3),
                  Text(
                    subtitle,
                    maxLines: subtitleIsDetail ? 1 : 2,
                    softWrap: !subtitleIsDetail,
                    overflow: TextOverflow.ellipsis,
                    style: DovoTextStyles.caption.copyWith(fontSize: 13, height: 1.3),
                  ),
                ],
              ),
            ),
            const SizedBox(width: DovoRowMetrics.trailingGap),
            const DovoRowChevron(),
          ],
        ),
      ),
    );
  }
}

class _DoubleTapSeekSetting extends ConsumerWidget {
  const _DoubleTapSeekSetting();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final seconds = ref.watch(doubleTapSeekProvider);
    return DovoSurface(
      color: DovoColors.surface,
      padding: const EdgeInsets.all(DovoSpacing.md),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const DovoIconTile(DovoIcons.touch, size: 40),
              const SizedBox(width: DovoSpacing.md),
              Expanded(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const SizedBox(height: 1),
                    Text(
                      'Double-tap to seek',
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: DovoTextStyles.headline.copyWith(fontWeight: FontWeight.w500),
                    ),
                    const SizedBox(height: 3),
                    Text(
                      'Double-tap the left or right of the video to jump back or forward by $seconds seconds.',
                      style: DovoTextStyles.caption.copyWith(fontSize: 13, height: 1.3),
                    ),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: DovoSpacing.md),
          DovoSegmentedControl<int>(
            value: seconds,
            options: [
              for (final option in SessionRepository.doubleTapSeekOptions)
                DovoOption(value: option, label: '${option}s'),
            ],
            onChanged: (value) => ref.read(doubleTapSeekProvider.notifier).set(value),
          ),
        ],
      ),
    );
  }
}


/// Settings › Media › Video: playback settings for videos.
class _VideoSettingsPage extends StatelessWidget {
  const _VideoSettingsPage();

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: DovoColors.background,
      body: DovoLibraryFrame(
        topBar: DovoLibraryTopBar(
          title: 'Video',
          subtitle: 'Playback and gestures',
          onBack: () => Navigator.of(context).maybePop(),
        ),
        body: LayoutBuilder(
          builder: (context, constraints) {
            final insets = DovoSpacing.pageInsets(constraints.maxWidth);
            return DovoFrameScrollView(
              padding: insets.copyWith(
                top: dovoInnerTopInset,
                bottom: MediaQuery.paddingOf(context).bottom + DovoSpacing.xxl,
              ),
              children: const [
                LeadingSpaceTrim.toFirstText(child: DovoLibrarySectionHeader('Playback', topSpacing: 0)),
                _DoubleTapSeekSetting(),
              ],
            );
          },
        ),
      ),
    );
  }
}
