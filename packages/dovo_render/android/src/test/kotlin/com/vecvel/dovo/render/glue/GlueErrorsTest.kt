// OWNER: ENG-08
//
// Channel errors (ARCH §12.5, §12.6): every failure leaves as an EnginePigeonError with
// code = EngineErrorCode.name, the scrubbed message and the details map, and a Pigeon error that
// comes back in keeps its code (an unknown code becomes `internal`).

package com.vecvel.dovo.render.glue

import com.vecvel.dovo.engine.render.core.EngineErrorCode
import com.vecvel.dovo.engine.render.core.EngineException
import com.vecvel.dovo.render.pigeon.EnginePigeonError
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

class GlueErrorsTest {
    @Test
    fun pigeonErrorsKeepTheirEngineCode() {
        assertEquals(EngineErrorCode.encoderUnavailable, GlueErrors.from(EnginePigeonError("encoderUnavailable", "m")).code)
        assertEquals(EngineErrorCode.internal, GlueErrors.from(EnginePigeonError("someUnknownCode", "m")).code)
        assertEquals(EngineErrorCode.cancelled, GlueErrors.from(java.util.concurrent.CancellationException()).code)
    }

    @Test
    fun pigeonErrorsCarryCodeScrubbedMessageAndDetails() {
        val error = GlueErrors.toPigeon(
            EngineException(EngineErrorCode.mediaOffline, "missing file:///x/y.mp4", itemId = "item-1", mediaFingerprint = "fp", retryable = true),
        )
        assertEquals("mediaOffline", error.code)
        assertEquals("missing <path>", error.message)
        val details = error.details as Map<*, *>
        assertEquals("item-1", details["itemId"])
        assertEquals("fp", details["mediaFingerprint"])
        assertEquals(true, details["retryable"])

        val plain = GlueErrors.toPigeon(RuntimeException("boom"))
        assertEquals("internal", plain.code)
        val plainDetails = plain.details as Map<*, *>
        assertNull(plainDetails["itemId"])
        assertEquals(false, plainDetails["retryable"])

        val again = GlueErrors.toPigeon(error)
        assertEquals("mediaOffline", again.code)
        assertEquals("missing <path>", again.message)
    }
}
