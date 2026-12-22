package com.dailightstudio.echomic

/** A [Checkpoints] on an extractor with nothing in it: for fakes that only have to say whether they were asked. */
internal fun unusedCheckpoints(): Checkpoints {
    val none = object : SampleCursor {
        override fun seekTo(us: Long) {}
        override fun timeUs() = -1L
        override fun hash() = 0
        override fun advance() {}
    }
    return Checkpoints(none) { none }
}
