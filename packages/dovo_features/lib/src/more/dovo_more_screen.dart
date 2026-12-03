// The phone's More page (owner request 2026-11-22), the tab bar's More tab root: a large "More"
// title (no back button) over four grouped lists: Profile, Tools (Speed test, Media info, Stream
// check, Storage, Speaker Care), App (Settings) and About (Help and feedback, Licences, About Dovo). Each row
// opens a screen that already exists; the router supplies the navigation. Privacy and the saved
// signatures are reached through Settings. Tablets and desktops have no tab bar and keep the top
// bar's Settings button.

import 'package:material_ui/material_ui.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart';

import '../library/library_widgets.dart';
import '../shell/dovo_tab_shell.dart';
import 'app_info.dart';
import 'dovo_settings_screen.dart' show ProfileCard;
import 'settings_destination.dart';

/// The keys of the More page's rows, for tests and the router.
abstract final class MoreRowKeys {
  static const profile = ValueKey('more-profile');
  static const speedTest = ValueKey('more-speed-test');
  static const mediaInfo = ValueKey('more-media-info');
  static const streamCheck = ValueKey('more-stream-check');
  static const dataUsage = ValueKey('more-data-usage');
  static const storage = ValueKey('more-storage');
  static const speakerCare = ValueKey('more-speaker-care');
  static const settings = ValueKey('more-settings');
  static const help = ValueKey('more-help');
  static const licences = ValueKey('more-licences');
  static const about = ValueKey('more-about');
}

/// The More page: Profile, Tools, App and About, each row opening its screen.
class DovoMoreScreen extends StatelessWidget {
  const DovoMoreScreen({
    super.key,
    required this.onNavigate,
    required this.onOpenSettings,
    this.onBack,
    this.onOpenHelp,
    this.onOpenLicences,
    this.showSpeakerCare = false,
  });

  /// Opens Profile, Speed test, Stream check, Data usage, Media info, Storage and About Dovo.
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

  /// Shows Speaker Care under Tools (iOS builds with the tool).
  final bool showSpeakerCare;

  static const String title = 'More';

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: DovoColors.background,
      body: DovoLibraryFrame(
        separatorAtRest: false,
        topBar: DovoRootTitleBar(key: const ValueKey('more-title-bar'), title: title, onBack: onBack),
        body: LayoutBuilder(
          builder: (context, constraints) {
            final insets = DovoSpacing.pageInsets(constraints.maxWidth);
            return DovoFrameScrollView(
              key: const PageStorageKey('more-list'),
              padding: insets.copyWith(
                top: DovoSpacing.sm,
                bottom: MediaQuery.paddingOf(context).bottom + DovoSpacing.xxl,
              ),
              children: [
                KeyedSubtree(
                  key: const ValueKey('more-group-profile'),
                  child: ProfileCard(key: MoreRowKeys.profile, onTap: () => onNavigate(SettingsDestination.profile)),
                ),
                const DovoLibrarySectionHeader('Tools'),
                DovoGroupedList(
                  key: const ValueKey('more-group-tools'),
                  children: [
                    _row(MoreRowKeys.speedTest, DovoIcons.speedTest, 'Speed test',
                        () => onNavigate(SettingsDestination.speedTest)),
                    _row(MoreRowKeys.streamCheck, DovoIcons.network, 'Stream check',
                        () => onNavigate(SettingsDestination.streamCheck)),
                    // A calculator, not a setting (owner 2026-11-22): it sits with the network tools.
                    _row(MoreRowKeys.dataUsage, DovoIcons.dataUsage, 'Data usage',
                        () => onNavigate(SettingsDestination.dataUsage)),
                    _row(MoreRowKeys.mediaInfo, DovoIcons.mediaInfo, 'Media info',
                        () => onNavigate(SettingsDestination.mediaInfo)),
                    _row(MoreRowKeys.storage, DovoIcons.storage, 'Storage',
                        () => onNavigate(SettingsDestination.storage)),
                    if (showSpeakerCare)
                      _row(MoreRowKeys.speakerCare, DovoIcons.speaker, 'Speaker Care',
                          () => onNavigate(SettingsDestination.speakerCare)),
                  ],
                ),
                const DovoLibrarySectionHeader('App'),
                DovoGroupedList(
                  key: const ValueKey('more-group-app'),
                  children: [
                    _row(MoreRowKeys.settings, DovoIcons.settings, 'Settings', onOpenSettings),
                  ],
                ),
                const DovoLibrarySectionHeader('About'),
                DovoGroupedList(
                  key: const ValueKey('more-group-about'),
                  children: [
                    if (onOpenHelp case final open?)
                      _row(MoreRowKeys.help, DovoIcons.help, 'Help and feedback', open),
                    if (onOpenLicences case final open?)
                      _row(MoreRowKeys.licences, DovoIcons.licences, 'Licences', open),
                    _row(
                      MoreRowKeys.about,
                      DovoIcons.info,
                      'About Dovo',
                      () => onNavigate(SettingsDestination.about),
                      value: dovoAppVersion,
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

  Widget _row(Key key, IconData icon, String title, VoidCallback onTap, {String? value}) => DovoListTile(
        key: key,
        leading: DovoIconTile(icon),
        title: title,
        value: value,
        showChevron: true,
        borderRadius: BorderRadius.zero,
        semanticLabel: value == null ? title : '$title, $value',
        onTap: onTap,
      );
}

