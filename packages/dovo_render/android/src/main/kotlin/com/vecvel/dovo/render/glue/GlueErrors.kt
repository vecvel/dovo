// OWNER: ENG-08
//
// Engine errors on the Pigeon channel (ARCH §12.5, §12.6): a reply error is
// `EnginePigeonError(code = EngineErrorCode.name, scrubbed message, details = {itemId?,
// mediaFingerprint?, retryable})`, which error_mapper.dart turns into an `EngineFailure`.

package com.vecvel.dovo.render.glue

import com.vecvel.dovo.engine.render.core.EngineErrorCode
import com.vecvel.dovo.engine.render.core.EngineErrors
import com.vecvel.dovo.engine.render.core.EngineException
import com.vecvel.dovo.render.pigeon.EnginePigeonError

/** Pigeon conversions of engine errors. */
object GlueErrors {
    /** [EngineErrors.from], plus a Pigeon error keeping its code (unknown codes → `internal`). */
    fun from(error: Throwable): EngineException =
        if (error is EnginePigeonError) {
            val code = EngineErrorCode.entries.firstOrNull { it.name == error.code } ?: EngineErrorCode.internal
            EngineException(code, error.message ?: error.code, cause = error)
        } else {
            EngineErrors.from(error)
        }

    /** The Pigeon error for [error]: code = `EngineErrorCode.name`, scrubbed message, details map. */
    fun toPigeon(error: Throwable): EnginePigeonError {
        val e = from(error)
        return EnginePigeonError(e.code.name, EngineErrors.scrub(e.message.orEmpty()), EngineErrors.details(e))
    }
}
