// The preview's texture seam (ARCH §12.7 "Android"): where a host hands the engine the Surfaces it
// composites. dovo_render implements it over Flutter's TextureRegistry SurfaceProducers created with
// `resetInBackground`. The engine draws straight into [PreviewSurfaceProducer.surface]; nothing here
// runs per frame.

package com.vecvel.dovo.engine.render.preview

import android.view.Surface

/**
 * A host's preview texture registry. Producers are reset in the background: the host may destroy a
 * producer's Surface while the app is in the background and hand out a new one when it returns.
 * Main thread only.
 */
interface PreviewSurfaces {
    /** A new producer with its own texture id. */
    fun createSurfaceProducer(): PreviewSurfaceProducer
}

/** One preview texture: its id, current Surface and size. Main thread only. */
interface PreviewSurfaceProducer {
    /** The texture id Dart shows. */
    fun id(): Long

    /** The current width in pixels. */
    val width: Int

    /** The current height in pixels. */
    val height: Int

    /** The current Surface (a new one after a resize or after [PreviewSurfaceCallback.onSurfaceAvailable]). */
    val surface: Surface

    /** Resizes the texture; the next [surface] has the new size. */
    fun setSize(width: Int, height: Int)

    /** Sets (or clears) the lifecycle callback. */
    fun setCallback(callback: PreviewSurfaceCallback?)

    /** Releases the texture. */
    fun release()
}

/** Surface lifecycle of a [PreviewSurfaceProducer]; both calls arrive on the main thread. */
interface PreviewSurfaceCallback {
    /** A new Surface is available (after a background reset). */
    fun onSurfaceAvailable()

    /** The current Surface is about to be destroyed: stop drawing on it before returning. */
    fun onSurfaceCleanup()
}
