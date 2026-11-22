// The phone's More page (owner request 2026-11-22), the tab bar's More tab root: a large "More"
// title (no back button) over four grouped lists: Profile, Tools (Speed test, Media info, Stream
// check, Storage), App (Settings) and About (Help and feedback, Licences, About Danaview). Each row
// opens a screen that already exists; the router supplies the navigation. Privacy and the saved
// signatures are reached through Settings. Tablets and desktops have no tab bar and keep the top
// bar's Settings button.

import 'package:material_ui/material_ui.dart';
import 'package:danaview_ui_kit/danaview_ui_kit.dart';

import '../library/library_widgets.dart';
import '../shell/danaview_tab_shell.dart';
import 'app_info.dart';
import 'danaview_settings_screen.dart' show ProfileCard;
import 'settings_destination.dart';

/// The keys of the More page's rows, for tests and the router.
abstract final class MoreRowKeys {
  static const profile = ValueKey('more-profile');
  static const speedTest = ValueKey('more-speed-test');
  static const mediaInfo = ValueKey('more-media-info');
  static const streamCheck = ValueKey('more-stream-check');
  static const dataUsage = ValueKey('more-data-usage');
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

  /// Opens Profile, Speed test, Stream check, Data usage, Media info, Storage and About Danaview.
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
        separatorAtRest: false,
        topBar: DanaviewRootTitleBar(key: const ValueKey('more-title-bar'), title: title, onBack: onBack),
        body: LayoutBuilder(
          builder: (context, constraints) {
            final insets = DanaviewSpacing.pageInsets(constraints.maxWidth);
            return ListView(
              key: const PageStorageKey('more-list'),
              padding: insets.copyWith(
                top: DanaviewSpacing.sm,
                bottom: MediaQuery.paddingOf(context).bottom + DanaviewSpacing.xxl,
              ),
              children: [
                KeyedSubtree(
                  key: const ValueKey('more-group-profile'),
                  child: ProfileCard(key: MoreRowKeys.profile, onTap: () => onNavigate(SettingsDestination.profile)),
                ),
                const DanaviewLibrarySectionHeader('Tools'),
                DanaviewGroupedList(
                  key: const ValueKey('more-group-tools'),
                  children: [
                    _row(MoreRowKeys.speedTest, DanaviewIcons.speedTest, 'Speed test',
                        () => onNavigate(SettingsDestination.speedTest)),
                    _row(MoreRowKeys.streamCheck, DanaviewIcons.network, 'Stream check',
                        () => onNavigate(SettingsDestination.streamCheck)),
                    // A calculator, not a setting (owner 2026-11-22): it sits with the network tools.
                    _row(MoreRowKeys.dataUsage, DanaviewIcons.dataUsage, 'Data usage',
                        () => onNavigate(SettingsDestination.dataUsage)),
                    _row(MoreRowKeys.mediaInfo, DanaviewIcons.mediaInfo, 'Media info',
                        () => onNavigate(SettingsDestination.mediaInfo)),
                    _row(MoreRowKeys.storage, DanaviewIcons.storage, 'Storage',
                        () => onNavigate(SettingsDestination.storage)),
                  ],
                ),
                const DanaviewLibrarySectionHeader('App'),
                DanaviewGroupedList(
                  key: const ValueKey('more-group-app'),
                  children: [
                    _row(MoreRowKeys.settings, DanaviewIcons.settings, 'Settings', onOpenSettings),
                  ],
                ),
                const DanaviewLibrarySectionHeader('About'),
                DanaviewGroupedList(
                  key: const ValueKey('more-group-about'),
                  children: [
                    if (onOpenHelp case final open?)
                      _row(MoreRowKeys.help, DanaviewIcons.help, 'Help and feedback', open),
                    if (onOpenLicences case final open?)
                      _row(MoreRowKeys.licences, DanaviewIcons.licences, 'Licences', open),
                    _row(
                      MoreRowKeys.about,
                      DanaviewIcons.info,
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

