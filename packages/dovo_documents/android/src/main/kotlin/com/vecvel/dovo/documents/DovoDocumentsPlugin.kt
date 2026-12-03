// OWNER: HOM-25
// EXTENDED: HOM-28A (PdfOrganiseHostApi; tool jobs emit progress through the event hub).
// EXTENDED: HOM-29A (PdfAnnotateHostApi: annotate mode of the texture views and the annotate save).
//
// The Android glue of the dovo_documents plugin (ARCH v1.2 V2-25, §8): registers every host API of
// the frozen Pigeon surface (pigeons/pdf_api.dart) and the PDF event stream, routing each API to
// one class:
//
//   PdfDocumentHostApi → glue/PdfDocumentHostApiImpl  (over viewer/PdfDocumentStore; HOM-25)
//   PdfViewHostApi     → viewer/PdfViewHostApiImpl    (texture views; HOM-25)
//   PdfTextHostApi     → text/PdfTextHostApiImpl      (PdfBox text; HOM-25)
//   PdfToolsHostApi    → glue/PdfToolsHostApiImpl     (tools/ HOM-28A, annotate/ HOM-29A,
//                                                      sign/ HOM-30A, compress/ HOM-31A)
//   PdfOrganiseHostApi → glue/PdfToolsHostApiImpl     (tools/ HOM-28A; same jobs and cancel)
//   PdfCompressHostApi → compress/PdfCompressor       (estimate; HOM-31A)
//   PdfAnnotateHostApi → annotate/PdfAnnotateHostApiImpl (preview on the texture views, save jobs;
//                                                      HOM-29A)
//   PdfEventsApi       → glue/PdfEventHub
//
// PdfBox-Android's resources are loaded once at attach (2-4 ms, HOM-27); a few seconds later a
// one-off background warm-up (viewer/PdfWarmUp.kt) runs the PDF code paths on a built-in tiny PDF.
// Detach disposes every texture view, closes every document and stops the plugin's threads.

package com.vecvel.dovo.documents

import android.os.Process
import com.vecvel.dovo.documents.annotate.PdfAnnotateHostApiImpl
import com.vecvel.dovo.documents.compress.PdfCompressor
import com.vecvel.dovo.documents.glue.PdfDocumentHostApiImpl
import com.vecvel.dovo.documents.glue.PdfEventHub
import com.vecvel.dovo.documents.glue.PdfThreads
import com.vecvel.dovo.documents.glue.PdfToolsHostApiImpl
import com.vecvel.dovo.documents.pigeon.PdfAnnotateHostApi
import com.vecvel.dovo.documents.pigeon.PdfCompressHostApi
import com.vecvel.dovo.documents.pigeon.PdfDocumentHostApi
import com.vecvel.dovo.documents.pigeon.PdfEventsStreamHandler
import com.vecvel.dovo.documents.pigeon.PdfOrganiseHostApi
import com.vecvel.dovo.documents.pigeon.PdfTextHostApi
import com.vecvel.dovo.documents.pigeon.PdfToolsHostApi
import com.vecvel.dovo.documents.pigeon.PdfViewHostApi
import com.vecvel.dovo.documents.text.PdfBoxSupport
import com.vecvel.dovo.documents.text.PdfTextHostApiImpl
import com.vecvel.dovo.documents.viewer.PdfDocumentStore
import com.vecvel.dovo.documents.viewer.PdfViewHostApiImpl
import com.vecvel.dovo.documents.viewer.PdfWarmUp
import io.flutter.embedding.engine.plugins.FlutterPlugin
import java.util.concurrent.RejectedExecutionException

/** The dovo_documents plugin entry point. */
class DovoDocumentsPlugin : FlutterPlugin {
    private var threads: PdfThreads? = null
    private var store: PdfDocumentStore? = null
    private var views: PdfViewHostApiImpl? = null
    private var compressor: PdfCompressor? = null

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        PdfBoxSupport.init(binding.applicationContext)
        val t = PdfThreads()
        val s = PdfDocumentStore()
        val v = PdfViewHostApiImpl(s, binding.textureRegistry, t)
        threads = t
        store = s
        views = v
        val messenger = binding.binaryMessenger
        PdfDocumentHostApi.setUp(messenger, PdfDocumentHostApiImpl(s, t))
        PdfViewHostApi.setUp(messenger, v)
        PdfTextHostApi.setUp(messenger, PdfTextHostApiImpl(t))
        val hub = PdfEventHub(t.main)
        val c = PdfCompressor(t.main, hub, binding.applicationContext.cacheDir)
        compressor = c
        val tools = PdfToolsHostApiImpl(t, hub::emit, compressor = c)
        PdfToolsHostApi.setUp(messenger, tools)
        PdfOrganiseHostApi.setUp(messenger, tools)
        PdfCompressHostApi.setUp(messenger, c)
        PdfAnnotateHostApi.setUp(messenger, PdfAnnotateHostApiImpl(v::view, tools))
        PdfEventsStreamHandler.register(messenger, hub)
        // Warm PdfBox's parser and the platform renderer once, after app start has settled.
        val cacheDir = binding.applicationContext.cacheDir
        t.main.postDelayed({
            try {
                t.documents.execute {
                    Process.setThreadPriority(Process.THREAD_PRIORITY_BACKGROUND)
                    try {
                        PdfWarmUp.run(cacheDir)
                    } finally {
                        Process.setThreadPriority(Process.THREAD_PRIORITY_DEFAULT)
                    }
                }
            } catch (_: RejectedExecutionException) {
                // Detached meanwhile.
            }
        }, WARM_UP_DELAY_MS)
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        val messenger = binding.binaryMessenger
        PdfDocumentHostApi.setUp(messenger, null)
        PdfViewHostApi.setUp(messenger, null)
        PdfTextHostApi.setUp(messenger, null)
        PdfToolsHostApi.setUp(messenger, null)
        PdfOrganiseHostApi.setUp(messenger, null)
        PdfCompressHostApi.setUp(messenger, null)
        PdfAnnotateHostApi.setUp(messenger, null)
        compressor?.shutdown()
        compressor = null
        views?.disposeAll()
        val t = threads
        val docs = store?.removeAll().orEmpty()
        if (t != null) {
            t.render.post {
                docs.forEach { it.release() }
                t.shutdown()
            }
        }
        threads = null
        store = null
        views = null
    }

    private companion object {
        /** Delay of the warm-up after attach (viewer/PdfWarmUp.kt). */
        const val WARM_UP_DELAY_MS = 3000L
    }
}
