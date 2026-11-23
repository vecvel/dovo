package com.vecvel.dovo.spike.face

object Registry {
    fun candidates(ctx: android.content.Context): List<Candidate> = listOf(MediaPipeCandidate(ctx))
}
