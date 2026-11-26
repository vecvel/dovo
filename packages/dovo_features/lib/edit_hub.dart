/// The Edit hub: the phone's Edit tab root, one place to start any edit (video projects, photo
/// tools, PDF tools). Entry point: `package:dovo_features/edit_hub.dart`.
///
/// The app wires what lives outside dovo_features (the PDF engine's tools, the document viewer,
/// the device pickers, the editor's projects) by overriding [editHubDocumentToolsProvider],
/// [editHubSignatureStoreProvider] and [editHubActionsProvider], and through the screen's
/// callbacks.
library;

export 'src/edit_hub/edit_hub_model.dart';
export 'src/edit_hub/edit_hub_providers.dart';
export 'src/edit_hub/edit_hub_screen.dart'
    show
        EditHubActionGrid,
        EditHubActionTile,
        EditHubKeys,
        EditHubScreen,
        editHubRecentFor,
        editHubTabLabel,
        editHubTabs;
export 'src/edit_hub/saved_signatures_page.dart' show openEditHubSavedSignatures;
