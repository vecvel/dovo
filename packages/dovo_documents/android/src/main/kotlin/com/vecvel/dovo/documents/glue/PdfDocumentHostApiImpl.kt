// OWNER: HOM-25
//
// PdfDocumentHostApi on Android over the PdfDocumentStore (viewer/PdfDocumentStore.kt): probe,
// open and unlock run on the documents pool, outline on the text thread; replies arrive on the
// main thread; sources are opened read-only (rule 27). What Android offers (capabilities):
//
//   textureView    true  - PdfRenderer tiles into a Flutter texture (viewer/PdfTextureView.kt)
//   search         true  - platform text from API 35, PdfBox before (text/PageTextSource.kt)
//   selection      false - the texture has no selectable text layer
//   outline        true  - PdfBox outline, every API level
//   passwords      API 35+ only - older PdfRenderer versions can't open encrypted files (file card)
//   textExtraction true  - as search, every API level (with a password too)
//   tools          the tools that have landed: merge, split, reorder, rotate, deletePages (HOM-28A)
//                  and compress (HOM-31A); annotate and sign as they land

package com.vecvel.dovo.documents.glue

import com.vecvel.dovo.documents.annotate.PdfAnnotator
import com.vecvel.dovo.documents.compress.PdfCompressor
import com.vecvel.dovo.documents.pigeon.PdfCapabilitiesMsg
import com.vecvel.dovo.documents.pigeon.PdfDocumentHostApi
import com.vecvel.dovo.documents.pigeon.PdfDocumentInfoMsg
import com.vecvel.dovo.documents.pigeon.PdfOpenRequestMsg
import com.vecvel.dovo.documents.pigeon.PdfOutlineItemMsg
import com.vecvel.dovo.documents.pigeon.PdfPageSizeMsg
import com.vecvel.dovo.documents.pigeon.PdfProbeMsg
import com.vecvel.dovo.documents.sign.PdfSigner
import com.vecvel.dovo.documents.tools.PdfPageTools
import com.vecvel.dovo.documents.viewer.OutlineWalker
import com.vecvel.dovo.documents.viewer.PdfDocumentStore
import com.vecvel.dovo.documents.viewer.PdfSummary
import com.vecvel.dovo.documents.viewer.PlatformPdf
import kotlin.concurrent.withLock

class PdfDocumentHostApiImpl(private val store: PdfDocumentStore, private val threads: PdfThreads) : PdfDocumentHostApi {
    override fun capabilities(): PdfCapabilitiesMsg = capabilitiesMessage()

    override fun probe(path: String, callback: (Result<PdfProbeMsg>) -> Unit) {
        threads.submit(threads.documents, "probe", callback) {
            val p = PdfDocumentStore.probe(path)
            PdfProbeMsg(canOpen = p.canOpen, encrypted = p.encrypted, pageCount = p.pageCount.toLong())
        }
    }

    override fun open(request: PdfOpenRequestMsg, callback: (Result<PdfDocumentInfoMsg>) -> Unit) {
        threads.submit(threads.documents, "open", callback) { message(store.open(request.path, request.password)) }
    }

    override fun unlock(handle: Long, password: String, callback: (Result<PdfDocumentInfoMsg?>) -> Unit) {
        threads.submit(threads.documents, "unlock", callback) { store.unlock(handle, password)?.let(::message) }
    }

    override fun outline(handle: Long, callback: (Result<List<PdfOutlineItemMsg>>) -> Unit) {
        threads.submit(threads.text, "outline", callback) {
            val doc = store.get(handle)
            doc.requirePlatform()
            doc.textLock.withLock {
                val text = doc.text ?: return@withLock emptyList()
                OutlineWalker.read(text).map { PdfOutlineItemMsg(it.title, it.pageIndex.toLong(), it.depth.toLong()) }
            }
        }
    }

    override fun close(handle: Long) {
        val doc = store.remove(handle) ?: return
        // The text pre-warm stops before its next page (text/PdfTextPrewarm.kt).
        threads.prewarm.cancel(handle)
        // The last reference closes the files, off the main thread (a render may hold the renderer).
        threads.render.post { doc.release() }
    }

    companion object {
        fun capabilitiesMessage(): PdfCapabilitiesMsg = PdfCapabilitiesMsg(
            platformView = false,
            textureView = true,
            search = true,
            selection = false,
            outline = true,
            passwords = PlatformPdf.supportsPasswords,
            textExtraction = true,
            tools = PdfPageTools.supported + PdfAnnotator.supported + PdfSigner.supported + PdfCompressor.supported,
        )

        fun message(s: PdfSummary): PdfDocumentInfoMsg = PdfDocumentInfoMsg(
            handle = s.handle,
            pageCount = s.pageCount.toLong(),
            encrypted = s.encrypted,
            locked = s.locked,
            allowsCopying = s.allowsCopying,
            allowsPrinting = s.allowsPrinting,
            pageSizes = s.pages.map { PdfPageSizeMsg(it.width, it.height, it.rotation.toLong()) },
            title = s.title,
        )
    }
}
