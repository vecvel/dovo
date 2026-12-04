// OWNER: ENG-08 (then ENG-06 [INTEGRATION], frozen; D-42)
//
// The render engine plugin (ARCH §4.4, §12.6). On attach it installs the Pigeon host APIs and the
// event stream (glue/GlueRegistrar) over the process-scoped EngineContext of dovo_media_engine; as
// an ActivityAware plugin it hands the activity and Flutter's activity-result and permission-result
// callbacks to EngineContext.activityHost (pickers, SAF, share, runtime permissions: AND-12..AND-15),
// and tells the drop target to use the FlutterView as its host view.

package com.vecvel.dovo.render

import android.view.View
import android.view.ViewGroup
import com.vecvel.dovo.engine.render.core.EngineContext
import com.vecvel.dovo.engine.render.core.HostViewProvider
import com.vecvel.dovo.render.glue.GlueRegistrar
import io.flutter.embedding.android.FlutterView
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.embedding.engine.plugins.activity.ActivityAware
import io.flutter.embedding.engine.plugins.activity.ActivityPluginBinding
import io.flutter.plugin.common.PluginRegistry

/** Flutter plugin entry point of the render engine. */
class DovoRenderPlugin : FlutterPlugin, ActivityAware {
    private var ctx: EngineContext? = null
    private var glue: GlueRegistrar? = null
    private var activityBinding: ActivityPluginBinding? = null

    private val resultListener = PluginRegistry.ActivityResultListener { requestCode, resultCode, data ->
        ctx?.activityHost?.onActivityResult(requestCode, resultCode, data) ?: false
    }

    private val permissionListener = PluginRegistry.RequestPermissionsResultListener { requestCode, permissions, grantResults ->
        ctx?.activityHost?.onRequestPermissionsResult(requestCode, permissions, grantResults) ?: false
    }

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        val context = EngineContext.obtain(binding.applicationContext)
        ctx = context
        glue = GlueRegistrar.attach(context, binding.binaryMessenger, binding.textureRegistry)
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        glue?.detach()
        glue = null
        ctx = null
    }

    override fun onAttachedToActivity(binding: ActivityPluginBinding) = attachActivity(binding)

    override fun onReattachedToActivityForConfigChanges(binding: ActivityPluginBinding) = attachActivity(binding)

    /** A configuration change keeps pending activity requests; the new activity delivers their results. */
    override fun onDetachedFromActivityForConfigChanges() = detachActivity(cancelPending = false)

    override fun onDetachedFromActivity() = detachActivity(cancelPending = true)

    private fun attachActivity(binding: ActivityPluginBinding) {
        val host = ctx?.activityHost ?: return
        activityBinding = binding
        host.hostViews = FLUTTER_VIEWS
        host.attach(binding.activity)
        binding.addActivityResultListener(resultListener)
        binding.addRequestPermissionsResultListener(permissionListener)
    }

    private fun detachActivity(cancelPending: Boolean) {
        activityBinding?.let { binding ->
            binding.removeActivityResultListener(resultListener)
            binding.removeRequestPermissionsResultListener(permissionListener)
        }
        activityBinding = null
        ctx?.activityHost?.detach(cancelPending)
    }

    private companion object {
        /** The drop target's host view: the activity's FlutterView (exact class), searched from the decor view. */
        val FLUTTER_VIEWS = HostViewProvider { activity -> findFlutterView(activity.window?.decorView) }

        fun findFlutterView(root: View?): View? {
            if (root == null) return null
            if (root.javaClass == FlutterView::class.java) return root
            if (root is ViewGroup) {
                for (i in 0 until root.childCount) findFlutterView(root.getChildAt(i))?.let { return it }
            }
            return null
        }
    }
}
