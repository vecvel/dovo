// The phone's More page (owner request 2026-11-22), the tab bar's More tab root: a large "More"
// title (no back button) over four grouped lists: Profile, Tools (Speed test, Media info, Stream
// check, Storage), App (Settings) and About (Help and feedback, Licences, About Danaview). Each row
// opens a screen that already exists; the router supplies the navigation. Privacy and the saved
// signatures are reached through Settings. Tablets and desktops have no tab bar and keep the top
// bar's Settings button.

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:danaview_domain/danaview_domain.dart';
import 'package:material_ui/material_ui.dart';
import 'package:danaview_ui_kit/danaview_ui_kit.dart';

import '../library/library_widgets.dart';
import '../shell/danaview_tab_shell.dart';
import 'app_info.dart';
import 'profile_controller.dart';
import 'settings_destination.dart';
import 'settings_widgets.dart';

/// The keys of the More page's rows, for tests and the router.
abstract final class MoreRowKeys {
  static const profile = ValueKey('more-profile');
  static const speedTest = ValueKey('more-speed-test');
  static const mediaInfo = ValueKey('more-media-info');
  static const streamCheck = ValueKey('more-stream-check');
  static const storage = ValueKey('more-storage');
  static const settings = ValueKey('more-settings');
  static const help = ValueKey('more-help');
  static const licences = ValueKey('more-licences');
  static const about = ValueKey('more-about');
}

/// The More page: Profile, Tools, App and About, each row opening its screen.
class DanaviewMoreScreen extends StatelessWidget {
  const DanaviewMoreScreen({
    super.key,
    required this.onNavigate,
    required this.onOpenSettings,
    this.onBack,
    this.onOpenHelp,
    this.onOpenLicences,
  });

  /// Opens Profile, Speed test, Media info, Stream check, Storage and About Danaview.
  final ValueChanged<SettingsDestination> onNavigate;

  /// Opens Settings.
  final VoidCallback onOpenSettings;

  /// Shows a back button before the title when set (the page shown where there is no tab bar);
  /// the phone's More tab has none.
  final VoidCallback? onBack;

  /// Opens help and feedback; null hides the row.
  final VoidCallback? onOpenHelp;

  /// Opens the open-source licences; null hides the row.
  final VoidCallback? onOpenLicences;

  static const String title = 'More';

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: DanaviewColors.background,
      body: DanaviewLibraryFrame(
        topBar: DanaviewRootTitleBar(key: const ValueKey('more-title-bar'), title: title, onBack: onBack),
        body: LayoutBuilder(
          builder: (context, constraints) {
            final insets = DanaviewSpacing.pageInsets(constraints.maxWidth);
            return ListView(
              key: const PageStorageKey('more-list'),
              padding: insets.copyWith(
                top: DanaviewSpacing.lg,
                bottom: MediaQuery.paddingOf(context).bottom + DanaviewSpacing.xxl,
              ),
              children: [
                DanaviewGroupedList(
                  key: const ValueKey('more-group-profile'),
                  children: [_ProfileRow(onTap: () => onNavigate(SettingsDestination.profile))],
                ),
                const DanaviewLibrarySectionHeader('Tools'),
                DanaviewGroupedList(
                  key: const ValueKey('more-group-tools'),
                  children: [
                    _row(MoreRowKeys.speedTest, Icons.speed_rounded, 'Speed test',
                        () => onNavigate(SettingsDestination.speedTest)),
                    _row(MoreRowKeys.mediaInfo, Icons.movie_filter_rounded, 'Media info',
                        () => onNavigate(SettingsDestination.mediaInfo)),
                    _row(MoreRowKeys.streamCheck, Icons.network_check_rounded, 'Stream check',
                        () => onNavigate(SettingsDestination.streamCheck)),
                    _row(MoreRowKeys.storage, Icons.storage_rounded, 'Storage',
                        () => onNavigate(SettingsDestination.storage)),
                  ],
                ),
                const DanaviewLibrarySectionHeader('App'),
                DanaviewGroupedList(
                  key: const ValueKey('more-group-app'),
                  children: [
                    _row(MoreRowKeys.settings, Icons.settings_rounded, 'Settings', onOpenSettings),
                  ],
                ),
                const DanaviewLibrarySectionHeader('About'),
                DanaviewGroupedList(
                  key: const ValueKey('more-group-about'),
                  children: [
                    if (onOpenHelp case final open?)
                      _row(MoreRowKeys.help, Icons.help_outline_rounded, 'Help and feedback', open),
                    if (onOpenLicences case final open?)
                      _row(MoreRowKeys.licences, Icons.description_rounded, 'Licences', open),
                    _row(
                      MoreRowKeys.about,
                      Icons.info_outline_rounded,
                      'About Danaview',
                      () => onNavigate(SettingsDestination.about),
                      value: danaviewAppVersion,
                    ),
                  ],
                ),
              ],
            );
          },
        ),
      ),
    );
  }

  Widget _row(Key key, IconData icon, String title, VoidCallback onTap, {String? value}) => DanaviewListTile(
        key: key,
        leading: DanaviewIconTile(icon),
        title: title,
        value: value,
        showChevron: true,
        borderRadius: BorderRadius.zero,
        semanticLabel: value == null ? title : '$title, $value',
        onTap: onTap,
      );
}

/// The Profile row, as iOS puts the account first: the avatar with the saved name (or "Profile"
/// with a prompt to set it up), opening the profile screen.
class _ProfileRow extends ConsumerWidget {
  const _ProfileRow({required this.onTap});

  final VoidCallback onTap;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final profile = ref.watch(profileProvider).valueOrNull ?? UserProfile.empty;
    final detail = profile.email.isNotEmpty ? profile.email : (profile.phone.isNotEmpty ? profile.phone : null);
    final name = profile.name.isNotEmpty ? profile.name : null;
    final title = name ?? detail ?? 'Profile';
    final subtitle = profile.isEmpty
        ? 'Add your name and contact details'
        : name != null && detail != null
            ? detail
            : 'View and edit your profile';
    return DanaviewListTile(
      key: MoreRowKeys.profile,
      leading: ProfileAvatar(initials: profile.initials, size: 40),
      title: title,
      subtitle: subtitle,
      showChevron: true,
      borderRadius: BorderRadius.zero,
      semanticLabel: 'Profile: $title. $subtitle',
      onTap: onTap,
    );
  }
}
