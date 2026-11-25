/// Shared screen chrome that `dovo_editor` (Projects screen, settings rows) reuses so it looks
/// like the rest of the library screens. Entry point: `package:dovo_features/chrome.dart`.
///
/// `dovo_features` never imports editor packages; this file only re-exports widgets that
/// already live here.
library dovo_features_chrome;

export 'src/library/library_widgets.dart'
    show
        DovoInlineEmpty,
        DovoFrameScrollView,
        DovoFrameTopInsetSliver,
        DovoLibraryFrame,
        DovoLibraryFrameScope,
        DovoLibraryGroup,
        DovoLibrarySectionHeader,
        DovoLibraryTopBar,
        DovoRefreshOnReturn,
        dovoInnerTopInset,
        dovoLibraryInsets;
export 'src/library/home/leading_space_trim.dart' show LeadingSpaceTrim;
export 'src/shell/dovo_tab_shell.dart' show DovoRootTitleBar;
