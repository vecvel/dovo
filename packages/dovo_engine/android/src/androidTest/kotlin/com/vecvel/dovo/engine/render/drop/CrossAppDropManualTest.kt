// OWNER: AND-15
//
// Manual checklist helper (BUILD_PLAN AND-15, repeated in QA-02): a cross-app drag from Files on a
// tablet. Not part of a normal connected run: it is skipped unless `-e dovoManualDrop true` is
// passed. It shows a host view (standing in for the plugin's FlutterView) in androidx.test's
// EmptyActivity with the drop target enabled through the ActivityHost, then waits up to `dovoManualDropSeconds` (default 120)
// for a person (or `adb shell input draganddrop`) to drag a file from the Files app onto it, with
// both apps in split screen (Overview > Split). Entering split screen resizes and recreates the
// activity; like the plugin (onReattachedToActivityForConfigChanges), the test then rebuilds the
// host view and re-attaches the activity, and DropTarget moves its listener to the new view on resume.
// It logs only counts, extensions and the logical position under DovoDropManual, and asserts
// that the dropped items were copied into work/drops/ (a cross-app content:// URI is readable only
// while the drag permissions are held).

package com.vecvel.dovo.engine.render.drop

import android.app.Activity
import android.app.Application
import android.content.Intent
import android.os.Bundle
import android.util.Log
import android.view.ViewGroup
import android.widget.FrameLayout
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import com.vecvel.dovo.engine.render.core.EngineContext
import com.vecvel.dovo.engine.render.core.EngineThreads
import com.vecvel.dovo.engine.render.core.HostViewProvider
import com.vecvel.dovo.engine.render.core.Paths
import com.vecvel.dovo.engine.render.core.MediaDrop
import com.vecvel.dovo.engine.render.platform.DropTarget
import org.junit.Assert.assertTrue
import org.junit.Assume.assumeTrue
import org.junit.Test
import org.junit.runner.RunWith
import java.io.File
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit

@RunWith(AndroidJUnit4::class)
class CrossAppDropManualTest {
    @Test
    fun dragFromFilesOntoTheEditorView() {
        val args = InstrumentationRegistry.getArguments()
        assumeTrue("manual: run with -e dovoManualDrop true", args.getString("dovoManualDrop") == "true")
        val seconds = args.getString("dovoManualDropSeconds")?.toLongOrNull() ?: 120L
        val instrumentation = InstrumentationRegistry.getInstrumentation()
        val app = instrumentation.targetContext.applicationContext
        val ctx = EngineContext(app, EngineThreads.android())
        ctx.installRoots(Paths.fromDart(File(app.cacheDir, "dovo/editor").absolutePath, File(app.filesDir, "dovo/editor").absolutePath))
        val intent = Intent(Intent.ACTION_MAIN)
            .setClassName(app.packageName, EMPTY_ACTIVITY)
            .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        val target = DropTarget(ctx)
        val latch = CountDownLatch(1)
        var dropped: MediaDrop? = null
        target.onDropHandled = {
            dropped = it
            if (it != null) latch.countDown()
        }
        var current: Activity? = null
        var hostView: FrameLayout? = null
        ctx.activityHost.hostViews = HostViewProvider { if (it === current) hostView else null }
        fun install(activity: Activity) {
            if (current === activity) return
            current = activity
            val view = FrameLayout(activity)
            activity.findViewById<ViewGroup>(android.R.id.content).addView(
                view,
                FrameLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT),
            )
            hostView = view
            ctx.activityHost.attach(activity)
        }
        val recreation = object : Application.ActivityLifecycleCallbacks {
            override fun onActivityStarted(activity: Activity) {
                if (activity.javaClass.name == EMPTY_ACTIVITY && current != null) install(activity)
            }

            override fun onActivityDestroyed(activity: Activity) {
                if (activity === current && activity.isChangingConfigurations) ctx.activityHost.detach(cancelPending = false)
            }

            override fun onActivityCreated(activity: Activity, savedInstanceState: Bundle?) = Unit
            override fun onActivityResumed(activity: Activity) = Unit
            override fun onActivityPaused(activity: Activity) = Unit
            override fun onActivityStopped(activity: Activity) = Unit
            override fun onActivitySaveInstanceState(activity: Activity, outState: Bundle) = Unit
        }
        val application = app as Application
        application.registerActivityLifecycleCallbacks(recreation)
        val first = instrumentation.startActivitySync(intent)
        instrumentation.runOnMainSync {
            install(first)
            target.setEnabled(true) {}
        }
        Log.i(TAG, "drop target ready for $seconds s")
        try {
            assertTrue("no drop within $seconds s", latch.await(seconds, TimeUnit.SECONDS))
            val msg = dropped!!
            val families = msg.items.map { it.displayName.substringAfterLast('.', "?").lowercase() }
            Log.i(TAG, "cross-app drop: ${msg.items.size} item(s) copied, extensions=$families, x=${msg.x} y=${msg.y} (logical px)")
            val root = ctx.requirePaths().workDrops.canonicalPath
            msg.items.forEach { assertTrue(File(it.uri).canonicalPath.startsWith("$root/") && File(it.uri).length() > 0) }
        } finally {
            application.unregisterActivityLifecycleCallbacks(recreation)
            instrumentation.runOnMainSync {
                target.setEnabled(false) {}
                ctx.activityHost.detach()
                current?.finish()
            }
            ctx.threads.shutdown()
        }
    }

    companion object {
        private const val TAG = "DovoDropManual"
        private const val EMPTY_ACTIVITY = "androidx.test.core.app.InstrumentationActivityInvoker\$EmptyActivity"
    }
}
