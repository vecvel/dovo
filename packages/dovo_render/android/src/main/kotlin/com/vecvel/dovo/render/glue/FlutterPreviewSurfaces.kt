// OWNER: ENG-08
//
// The engine's preview texture seam (PreviewSurfaces) over one Flutter engine's TextureRegistry
// (ARCH §12.7 "Android"): every producer is a Flutter SurfaceProducer created with
// `resetInBackground`, so Flutter may destroy its Surface in the background and hand out a new one
// on resume. The engine draws straight into the producer's Surface; these wrappers are only touched
// when a session opens, resizes, resets or closes, never per frame.

package com.vecvel.dovo.render.glue

import android.view.Surface
import com.vecvel.dovo.engine.render.preview.PreviewSurfaceCallback
import com.vecvel.dovo.engine.render.preview.PreviewSurfaceProducer
import com.vecvel.dovo.engine.render.preview.PreviewSurfaces
import io.flutter.view.TextureRegistry

/** [PreviewSurfaces] of one Flutter engine. Keep one instance per engine: sessions are released by it. */
class FlutterPreviewSurfaces(private val textures: TextureRegistry) : PreviewSurfaces {
    override fun createSurfaceProducer(): PreviewSurfaceProducer =
        FlutterSurfaceProducer(textures.createSurfaceProducer(TextureRegistry.SurfaceLifecycle.resetInBackground))
}

private class FlutterSurfaceProducer(private val producer: TextureRegistry.SurfaceProducer) : PreviewSurfaceProducer {
    override fun id(): Long = producer.id()

    override val width: Int get() = producer.width

    override val height: Int get() = producer.height

    override val surface: Surface get() = producer.surface

    override fun setSize(width: Int, height: Int) = producer.setSize(width, height)

    override fun setCallback(callback: PreviewSurfaceCallback?) {
        producer.setCallback(
            callback?.let { engine ->
                object : TextureRegistry.SurfaceProducer.Callback {
                    override fun onSurfaceAvailable() = engine.onSurfaceAvailable()

                    override fun onSurfaceCleanup() = engine.onSurfaceCleanup()
                }
            },
        )
    }

    override fun release() = producer.release()
}
