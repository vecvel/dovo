// OWNER: INT-07
//
// dovo-io stays responsive while a pick copy hangs (M-16): the glue's isRecording, freeBytes and
// probe answer during a copy, which is then cancelled when the engine detaches (GlueRegistrar.detach
// through PickMaterializer.cancelAll). The copy itself is tested in the engine's PickCopierTest.

package com.vecvel.dovo.render.glue

import com.vecvel.dovo.engine.render.core.Cancellable
import com.vecvel.dovo.engine.render.core.Completion
import com.vecvel.dovo.engine.render.core.EngineThreads
import com.vecvel.dovo.engine.render.core.Lane
import com.vecvel.dovo.engine.render.core.LaneSpec
import com.vecvel.dovo.engine.render.core.MainScheduler
import com.vecvel.dovo.engine.render.core.Paths
import com.vecvel.dovo.engine.render.core.succeed
import com.vecvel.dovo.engine.render.platform.PickCopier
import com.vecvel.dovo.engine.render.platform.PickSource
import com.vecvel.dovo.render.pigeon.EnginePigeonError
import com.vecvel.dovo.render.pigeon.ProbeMsg
import com.vecvel.dovo.render.pigeon.ResolvedMediaMsg
import java.io.File
import java.io.IOException
import java.io.InputStream
import java.lang.reflect.Proxy
import java.nio.file.Files
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.TimeUnit
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertTrue
import org.junit.Test

class PickCopyWhileBusyTest {
    private val root: File = Files.createTempDirectory("pickcopier").toFile()

    @After
    fun cleanUp() {
        root.deleteRecursively()
    }

    /** A stream that sends [prefix] and then blocks until closed (a hung cloud provider). */
    private class HangingStream(private val prefix: ByteArray = ByteArray(0)) : InputStream() {
        private var pos = 0
        private val closed = CountDownLatch(1)
        val reading = CountDownLatch(1)

        override fun read(): Int = throw UnsupportedOperationException()

        override fun read(b: ByteArray, off: Int, len: Int): Int {
            if (pos < prefix.size) {
                val n = minOf(len, prefix.size - pos)
                System.arraycopy(prefix, pos, b, off, n)
                pos += n
                return n
            }
            reading.countDown()
            closed.await()
            throw IOException("Stream closed")
        }

        override fun close() = closed.countDown()
    }

    private fun bytes(n: Int) = ByteArray(n) { (it * 31 + 7).toByte() }

    private fun awaitGone(dirs: () -> List<File>, timeoutMs: Long = 5_000) {
        val end = System.nanoTime() + timeoutMs * 1_000_000
        while (dirs().isNotEmpty() && System.nanoTime() < end) Thread.sleep(20)
        assertEquals("partial copies left behind", emptyList<File>(), dirs())
    }

    /** A real thread per lane and for main (the glue's threading, without a Looper). */
    private class ThreadLane(override val spec: LaneSpec) : Lane {
        private val pool = Executors.newSingleThreadExecutor { r -> Thread(r, spec.threadName).apply { isDaemon = true } }
        override val looper = null
        override val handler = null
        override fun execute(command: Runnable) = pool.execute(command)
        override fun isCurrentThread() = Thread.currentThread().name == spec.threadName
        override fun quit() {
            pool.shutdownNow()
        }
    }

    private class ThreadMain : MainScheduler {
        private val pool = Executors.newSingleThreadScheduledExecutor { r -> Thread(r, "test-main").apply { isDaemon = true } }
        override fun execute(command: Runnable) = pool.execute(command)
        override fun postDelayed(task: Runnable, delayMs: Long): Cancellable {
            val f = pool.schedule(task, delayMs, TimeUnit.MILLISECONDS)
            return Cancellable { f.cancel(false) }
        }
        override fun nowMs() = System.nanoTime() / 1_000_000
        override fun isCurrentThread() = Thread.currentThread().name == "test-main"
    }

    private inline fun <reified T> unused(): T =
        Proxy.newProxyInstance(T::class.java.classLoader, arrayOf(T::class.java)) { _, m, _ -> throw AssertionError("unexpected ${m.name}") } as T

    private fun <T> callAndWait(block: (callback: (Result<T>) -> Unit) -> Unit, main: MainScheduler, timeoutMs: Long = 3_000): Result<T> {
        val q = LinkedBlockingQueue<Result<T>>()
        main.execute { block { q.add(it) } }
        return q.poll(timeoutMs, TimeUnit.MILLISECONDS) ?: throw AssertionError("no reply within $timeoutMs ms")
    }

    @Test
    fun dovoIoAnswersRecorderProbeAndFreeBytesWhileACopyHangs() {
        val main = ThreadMain()
        val threads = EngineThreads(main, ::ThreadLane)
        val cache = File(root, "cache/dovo/editor")
        val roots = Paths.fromDart(cache.absolutePath, File(root, "support/dovo/editor").absolutePath)
        val stream = HangingStream(bytes(64 * 1024))
        val copier = PickCopier(stallTimeoutMs = 60_000)
        val handles = mutableListOf<Cancellable>()
        val ioThreadsSeen = LinkedBlockingQueue<String>()
        val platformPort = object : PlatformPort by unused<PlatformPort>() {
            override fun materializePick(uri: String, intoDir: File, done: Completion<String>) {
                ioThreadsSeen.add(Thread.currentThread().name)
                handles += copier.start(intoDir, { PickSource("clip.mp4", null) { stream } }, done)
            }
        }
        val recorderPort = object : RecorderPort by unused<RecorderPort>() {
            override fun isRecording(done: Completion<Boolean>) = done.succeed(true)
        }
        val rootPort = object : EngineRootPort by unused<EngineRootPort>() {
            override val paths: Paths? get() = roots
            override fun freeBytes(path: String, done: Completion<Long>) = done.succeed(42L)
            override fun probe(media: ResolvedMediaMsg, done: Completion<ProbeMsg>) = done(Result.failure(IllegalStateException("probed")))
        }
        val platform = PlatformHostApiImpl(threads, platformPort, { roots })
        val recorder = RecorderHostApiImpl(threads, recorderPort, { roots })
        val engine = EngineHostApiImpl(threads, rootPort)
        try {
            val pick = LinkedBlockingQueue<Result<String>>()
            main.execute { platform.materializePick("content://media/external/video/1", File(roots.work, "picks").absolutePath) { pick.add(it) } }
            assertTrue("copy started", stream.reading.await(10, TimeUnit.SECONDS))
            assertEquals(LaneSpec.IO.threadName, ioThreadsSeen.poll(1, TimeUnit.SECONDS))

            assertEquals(true, callAndWait<Boolean>({ recorder.isRecording(it) }, main).getOrThrow())
            assertEquals(42L, callAndWait<Long>({ engine.freeBytes(cache.absolutePath, it) }, main).getOrThrow())
            val media = ResolvedMediaMsg(uri = "content://media/external/video/2", fingerprint = "fp1", isProxy = false)
            val probed = callAndWait<ProbeMsg>({ engine.probe(media, it) }, main)
            assertTrue(probed.isFailure) // answered (by the fake), not stuck behind the copy
            assertNotNull(probed.exceptionOrNull() as? EnginePigeonError)

            assertTrue("the copy is still running", pick.isEmpty())
            handles.forEach { it.cancel() } // what GlueRegistrar.detach does through PickMaterializer.cancelAll
            val r = pick.poll(5, TimeUnit.SECONDS) ?: throw AssertionError("no materializePick reply")
            assertEquals("cancelled", (r.exceptionOrNull() as EnginePigeonError).code)
            awaitGone({ File(roots.work, "picks").listFiles()?.toList() ?: emptyList() })
        } finally {
            threads.shutdown()
        }
    }
}
