// The phone's More page (owner request 2026-11-22): the tab bar's More opens it in place of
// Settings. A large "More" title over three grouped lists: Tools (Speed test, Media info, Stream
// check, Storage), App (Settings, Privacy, Saved signatures) and About (Help and feedback,
// Licences, About Danaview). Each row opens a screen that already exists; the router supplies the
// navigation. Tablets and desktops have no tab bar and keep the top bar's Settings button.

import 'package:material_ui/material_ui.dart';
import 'package:danaview_ui_kit/danaview_ui_kit.dart';

import '../library/library_widgets.dart';
import 'app_info.dart';
import 'settings_destination.dart';

/// Builds the trailing value of a More row: [row] is the row, given the value (null for none).
typedef MoreRowValueBuilder = Widget Function(BuildContext context, Widget Function(String? value) row);

/// The keys of the More page's rows, for tests and the router.
abstract final class MoreRowKeys {
  static const speedTest = ValueKey('more-speed-test');
  static const mediaInfo = ValueKey('more-media-info');
  static const streamCheck = ValueKey('more-stream-check');
  static const storage = ValueKey('more-storage');
  static const settings = ValueKey('more-settings');
  static const privacy = ValueKey('more-privacy');
  static const savedSignatures = ValueKey('more-saved-signatures');
  static const help = ValueKey('more-help');
  static const licences = ValueKey('more-licences');
  static const about = ValueKey('more-about');
}

/// The More page: Tools, App and About, each row opening its screen.
class DanaviewMoreScreen extends StatelessWidget {
  const DanaviewMoreScreen({
    super.key,
    required this.onNavigate,
    required this.onOpenSettings,
    this.onBack,
    this.onOpenPrivacy,
    this.onOpenSavedSignatures,
    this.savedSignaturesValue,
    this.onOpenHelp,
    this.onOpenLicences,
  });

  /// Opens Speed test, Media info, Stream check, Storage and About Danaview.
  final ValueChanged<SettingsDestination> onNavigate;

  /// Opens Settings.
  final VoidCallback onOpenSettings;

  /// Shows a back button above the title when set.
  final VoidCallback? onBack;

  /// Opens Settings › Privacy; null hides the row.
  final VoidCallback? onOpenPrivacy;

  /// Opens the saved signatures; null hides the row (Files Home off, or no sign tool here).
  final VoidCallback? onOpenSavedSignatures;

  /// Supplies the saved signatures row's count; null shows no value.
  final MoreRowValueBuilder? savedSignaturesValue;

  /// Opens help and feedback; null hides the row.
  final VoidCallback? onOpenHelp;

  /// Opens the open-source licences; null hides the row.
  final VoidCallback? onOpenLicences;

  static const String title = 'More';

  @override
  Widget build(BuildContext context) {
    final openSignatures = onOpenSavedSignatures;
    return Scaffold(
      backgroundColor: DanaviewColors.background,
      body: DanaviewLibraryFrame(
        topBar: onBack == null ? null : _BackBar(onBack: onBack!),
        body: LayoutBuilder(
          builder: (context, constraints) {
            final insets = DanaviewSpacing.pageInsets(constraints.maxWidth);
            return ListView(
              padding: insets.copyWith(
                top: onBack == null ? DanaviewSpacing.lg : DanaviewSpacing.xs,
                bottom: MediaQuery.paddingOf(context).bottom + DanaviewSpacing.xxl,
              ),
              children: [
                Semantics(
                  header: true,
                  child: Text(
                    title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: DanaviewTextStyles.largeTitle,
                  ),
                ),
                const DanaviewLibrarySectionHeader('Tools', topSpacing: DanaviewSpacing.lg),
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
                    if (onOpenPrivacy case final open?)
                      _row(MoreRowKeys.privacy, Icons.privacy_tip_rounded, 'Privacy', open),
                    if (openSignatures != null)
                      switch (savedSignaturesValue) {
                        final builder? => builder(
                            context,
                            (value) => _row(
                              MoreRowKeys.savedSignatures,
                              Icons.history_edu_rounded,
                              'Saved signatures',
                              openSignatures,
                              value: value,
                            ),
                          ),
                        null => _row(
                            MoreRowKeys.savedSignatures, Icons.history_edu_rounded, 'Saved signatures', openSignatures),
                      },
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

class _BackBar extends StatelessWidget {
  const _BackBar({required this.onBack});

  final VoidCallback onBack;

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final insets = DanaviewSpacing.pageInsets(constraints.maxWidth);
        return Padding(
          padding: EdgeInsetsDirectional.only(start: insets.left - 12 < 4 ? 4 : insets.left - 12, top: 6, bottom: 6),
          child: Align(
            alignment: AlignmentDirectional.centerStart,
            child: DanaviewIconButton(
              icon: Icons.arrow_back_ios_new_rounded,
              iconSize: 18,
              tooltip: 'Back',
              onPressed: onBack,
            ),
          ),
        );
      },
    );
  }
}
