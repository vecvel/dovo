// EXTENDED: INT-101 (settings section slots: privacy, library storage, search index; BUILD_PLAN §5)

import 'package:material_ui/material_ui.dart';
import 'package:flutter/rendering.dart' show ScrollDirection;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:danaview_data/danaview_data.dart';
import 'package:danaview_domain/danaview_domain.dart';
import 'package:danaview_ui_kit/danaview_ui_kit.dart';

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
class DanaviewSettingsScreen extends StatelessWidget {
  const DanaviewSettingsScreen({
    super.key,
    required this.onBack,
    required this.onNavigate,
    this.onOpenEditorSettings,
    this.sections = const SettingsSections(),
    this.fromMorePage = false,
    this.initialSection,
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

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: DanaviewColors.background,
      body: DanaviewLibraryFrame(
        topBar: DanaviewLibraryTopBar(title: 'Settings', subtitle: 'Playback, editor and app', onBack: onBack),
        body: LayoutBuilder(
          builder: (context, constraints) {
            final insets = DanaviewSpacing.pageInsets(constraints.maxWidth);
            return ListView(
              padding: insets.copyWith(
                top: danaviewInnerTopInset,
                bottom: MediaQuery.paddingOf(context).bottom + DanaviewSpacing.xxl,
              ),
              children: [
                // On phones the profile lives on the More page (owner 2026-11-22); Settings shows it
                // only where there is no More page (tablet, desktop: the gear opens Settings).
                // On phones the profile and the tools live on the More page (owner 2026-11-22);
                // Settings shows them only where there is no More page (tablet, desktop: the gear
                // opens Settings).
                if (!fromMorePage) ...[
                  ProfileCard(onTap: () => onNavigate(SettingsDestination.profile)),
                  const DanaviewLibrarySectionHeader('Tools', topSpacing: DanaviewSpacing.xl),
                  DanaviewLibraryGroup(
                    children: [
                      _row(
                        SettingsDestination.speedTest,
                        'Speed test',
                        'Internet download, upload and ping',
                        DanaviewIcons.speedTest,
                      ),
                      _row(
                        SettingsDestination.streamCheck,
                        'Stream check',
                        'Test a video link before you play it',
                        DanaviewIcons.network,
                      ),
                      _row(
                        SettingsDestination.dataUsage,
                        'Data usage',
                        'Estimate data used by streaming',
                        DanaviewIcons.dataUsage,
                      ),
                      _row(
                        SettingsDestination.mediaInfo,
                        'Media info',
                        'Details of any video, audio, photo or document',
                        DanaviewIcons.mediaInfo,
                      ),
                      _row(
                        SettingsDestination.storage,
                        'Storage & history',
                        'History, resume points and saved data',
                        DanaviewIcons.storage,
                      ),
                    ],
                  ),
                ],
                // The editors' own settings (video now; photo and document editing join here).
                if (onOpenEditorSettings case final openEditorSettings?) ...[
                  if (fromMorePage)
                    // Its capitals, not its row, sit danaviewInnerTopInset under the bar.
                    const LeadingSpaceTrim.toFirstText(
                      child: DanaviewLibrarySectionHeader(settingsEditorSection, topSpacing: 0),
                    )
                  else
                    const DanaviewLibrarySectionHeader(settingsEditorSection),
                  DanaviewLibraryGroup(
                    children: [
                      SettingsNavRow(
                        key: const ValueKey('settings-video-editor'),
                        icon: DanaviewIcons.editor,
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
                // Desktops have no double-tap: a double-click there toggles fullscreen.
                if (context.isTouchPlatform) ...[
                  const DanaviewLibrarySectionHeader('Playback'),
                  const _DoubleTapSeekSetting(),
                ],
                if (!fromMorePage) ...[
                  const DanaviewLibrarySectionHeader('About'),
                  DanaviewLibraryGroup(
                    children: [
                      SettingsNavRow(
                        leading: const DanaviewLogo(size: 40, semanticLabel: null),
                        title: 'About Danaview',
                        subtitle: 'Version $danaviewAppVersion',
                        onTap: () => onNavigate(SettingsDestination.about),
                      ),
                      _row(
                        SettingsDestination.privacy,
                        'Privacy Policy',
                        null,
                        DanaviewIcons.privacy,
                      ),
                      _row(
                        SettingsDestination.terms,
                        'Terms of Use',
                        null,
                        DanaviewIcons.legal,
                      ),
                    ],
                  ),
                ],
                const SizedBox(height: DanaviewSpacing.xl),
                const Text(
                  'Danaview $danaviewAppVersion ($danaviewBuildNumber)',
                  textAlign: TextAlign.center,
                  style: DanaviewTextStyles.caption,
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
    final profile = ref.watch(profileProvider).valueOrNull ?? UserProfile.empty;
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

    return DanaviewPressable(
      onTap: onTap,
      borderRadius: DanaviewRadius.mediaAll,
      semanticLabel: empty ? 'Set up your profile' : 'Profile: $title. $subtitle',
      child: DanaviewSurface(
        shadow: DanaviewShadow.subtle,
        padding: const EdgeInsetsDirectional.fromSTEB(14, 14, 8, 14),
        child: Row(
          children: [
            ProfileAvatar(initials: profile.initials, size: 52),
            const SizedBox(width: DanaviewSpacing.md),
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
                    style: DanaviewTextStyles.headline,
                  ),
                  const SizedBox(height: 3),
                  Text(
                    subtitle,
                    maxLines: subtitleIsDetail ? 1 : 2,
                    softWrap: !subtitleIsDetail,
                    overflow: TextOverflow.ellipsis,
                    style: DanaviewTextStyles.caption.copyWith(fontSize: 13, height: 1.3),
                  ),
                ],
              ),
            ),
            const SizedBox(width: DanaviewSpacing.xs),
            const SettingsChevron(),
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
    return DanaviewSurface(
      color: DanaviewColors.surface,
      padding: const EdgeInsets.all(DanaviewSpacing.md),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(DanaviewSpacing.xs, DanaviewSpacing.xs, DanaviewSpacing.xs, 0),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const DanaviewIconTile(DanaviewIcons.touch, size: 40),
                const SizedBox(width: DanaviewSpacing.md),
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
                        style: DanaviewTextStyles.headline.copyWith(fontWeight: FontWeight.w500),
                      ),
                      const SizedBox(height: 3),
                      Text(
                        'Double-tap the left or right of the video to jump back or forward by $seconds seconds.',
                        style: DanaviewTextStyles.caption.copyWith(fontSize: 13, height: 1.3),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: DanaviewSpacing.md),
          DanaviewSegmentedControl<int>(
            value: seconds,
            options: [
              for (final option in SessionRepository.doubleTapSeekOptions)
                DanaviewOption(value: option, label: '${option}s'),
            ],
            onChanged: (value) => ref.read(doubleTapSeekProvider.notifier).set(value),
          ),
        ],
      ),
    );
  }
}
