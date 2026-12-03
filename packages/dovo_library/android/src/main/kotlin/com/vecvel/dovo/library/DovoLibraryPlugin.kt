// OWNER: HOM-02A
//
// The Android glue of dovo_library (ARCH v1.2 V2-25, §8), the package's one plugin class: registers
// every host API of the frozen Pigeon surface (pigeons/library_api.dart) and the library event
// stream, routing each API to one class in its own package:
//
//   PhotoLibraryHostApi → glue/PhotoLibraryHostApiImpl over photolibrary/ (HOM-02A)
//   PickerHostApi       → pickers/PickerHostApiImpl         (HOM-20A)
//   ThumbnailHostApi    → thumbnails/ThumbnailHostApiImpl   (HOM-04A)
//   ExportOutHostApi    → exportout/ExportOutHostApiImpl    (HOM-22A)
//   ShareHostApi        → share/ShareHostApiImpl            (HOM-22A)
//   OpenInHostApi       → openin/OpenInHostApiImpl          (HOM-22A)
//   IncomingHostApi     → incoming/IncomingHostApiImpl      (HOM-21A)
//   QuickLookHostApi, InboxHostApi, BackupFlagHostApi → glue/AppleOnlyHostApis (Apple only:
//                         notSupportedOnDevice permanently; Android's backup rules are XML, D-3)
//
// Beside the Pigeon surface, the link downloads answer on their own channels
// (downloads/LinkDownloadsChannel, LNK-02). Classes of later tickets start as placeholders
// answering `notSupportedOnDevice`. The plugin is ActivityAware: permission requests and (later)
// pickers and save-as dialogs need the Activity.

package com.vecvel.dovo.library

import com.vecvel.dovo.library.downloads.LinkDownloadsChannel
import com.vecvel.dovo.library.exportout.ExportOutHostApiImpl
import com.vecvel.dovo.library.glue.BackupFlagHostApiImpl
import com.vecvel.dovo.library.glue.InboxHostApiImpl
import com.vecvel.dovo.library.glue.LibraryEventHub
import com.vecvel.dovo.library.glue.LibraryPluginContext
import com.vecvel.dovo.library.glue.PhotoLibraryHostApiImpl
import com.vecvel.dovo.library.glue.QuickLookHostApiImpl
import com.vecvel.dovo.library.incoming.IncomingHostApiImpl
import com.vecvel.dovo.library.openin.OpenInHostApiImpl
import com.vecvel.dovo.library.pickers.PickerHostApiImpl
import com.vecvel.dovo.library.pigeon.BackupFlagHostApi
import com.vecvel.dovo.library.pigeon.ExportOutHostApi
import com.vecvel.dovo.library.pigeon.InboxHostApi
import com.vecvel.dovo.library.pigeon.IncomingHostApi
import com.vecvel.dovo.library.pigeon.LibraryEventsStreamHandler
import com.vecvel.dovo.library.pigeon.OpenInHostApi
import com.vecvel.dovo.library.pigeon.PhotoLibraryHostApi
import com.vecvel.dovo.library.pigeon.PickerHostApi
import com.vecvel.dovo.library.pigeon.QuickLookHostApi
import com.vecvel.dovo.library.pigeon.ShareHostApi
import com.vecvel.dovo.library.pigeon.ThumbnailHostApi
import com.vecvel.dovo.library.share.ShareHostApiImpl
import com.vecvel.dovo.library.thumbnails.ThumbnailHostApiImpl
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.embedding.engine.plugins.activity.ActivityAware
import io.flutter.embedding.engine.plugins.activity.ActivityPluginBinding
import io.flutter.plugin.common.BinaryMessenger

/** The dovo_library plugin entry point. */
class DovoLibraryPlugin : FlutterPlugin, ActivityAware {
    private var context: LibraryPluginContext? = null
    private var photoLibrary: PhotoLibraryHostApiImpl? = null
    private var thumbnails: ThumbnailHostApiImpl? = null
    private var pickers: PickerHostApiImpl? = null
    private var exportOut: ExportOutHostApiImpl? = null
    private var share: ShareHostApiImpl? = null
    private var openIn: OpenInHostApiImpl? = null
    private var incoming: IncomingHostApiImpl? = null
    private var downloads: LinkDownloadsChannel? = null

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        val ctx = LibraryPluginContext(binding.applicationContext, binding.binaryMessenger, LibraryEventHub())
        val photos = PhotoLibraryHostApiImpl(ctx)
        context = ctx
        photoLibrary = photos
        setUpChannels(ctx.messenger, ctx, photos)
        LibraryEventsStreamHandler.register(ctx.messenger, ctx.events)
        downloads = LinkDownloadsChannel(binding.applicationContext, binding.binaryMessenger)
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        photoLibrary?.dispose()
        thumbnails?.dispose()
        pickers?.dispose()
        exportOut?.dispose()
        share?.dispose()
        openIn?.dispose()
        incoming?.dispose()
        downloads?.dispose()
        setUpChannels(binding.binaryMessenger, null, null)
        context = null
        photoLibrary = null
        thumbnails = null
        pickers = null
        exportOut = null
        share = null
        openIn = null
        incoming = null
        downloads = null
    }

    /** Sets up every host API on [messenger]; null [ctx] tears them down. */
    private fun setUpChannels(messenger: BinaryMessenger, ctx: LibraryPluginContext?, photos: PhotoLibraryHostApiImpl?) {
        PhotoLibraryHostApi.setUp(messenger, photos)
        pickers = ctx?.let { PickerHostApiImpl(it) }
        PickerHostApi.setUp(messenger, pickers)
        thumbnails = ctx?.let { ThumbnailHostApiImpl(it) }
        ThumbnailHostApi.setUp(messenger, thumbnails)
        exportOut = ctx?.let { ExportOutHostApiImpl(it) }
        share = ctx?.let { ShareHostApiImpl(it) }
        openIn = ctx?.let { OpenInHostApiImpl(it) }
        ExportOutHostApi.setUp(messenger, exportOut)
        ShareHostApi.setUp(messenger, share)
        OpenInHostApi.setUp(messenger, openIn)
        incoming = ctx?.let { IncomingHostApiImpl(it) }
        IncomingHostApi.setUp(messenger, incoming)
        QuickLookHostApi.setUp(messenger, ctx?.let { QuickLookHostApiImpl() })
        InboxHostApi.setUp(messenger, ctx?.let { InboxHostApiImpl() })
        BackupFlagHostApi.setUp(messenger, ctx?.let { BackupFlagHostApiImpl() })
    }

    // ActivityAware

    override fun onAttachedToActivity(binding: ActivityPluginBinding) {
        context?.attach(binding)
    }

    override fun onDetachedFromActivityForConfigChanges() {
        context?.detach()
    }

    override fun onReattachedToActivityForConfigChanges(binding: ActivityPluginBinding) {
        context?.attach(binding)
    }

    override fun onDetachedFromActivity() {
        context?.detach()
    }
}
