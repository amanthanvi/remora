package com.remora.android.ui.discovery

import com.remora.android.state.SshSessionAdmissionCoordinator
import com.remora.android.state.SshSessionMappings
import java.io.File
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.async
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertSame
import org.junit.Assert.assertTrue
import org.junit.Test

class BridgeStatePathTest {
    @Test
    fun `persistence failure cleans the new connection before surfacing`() = runBlocking {
        val failure = IllegalStateException("save failed")
        val steps = mutableListOf<String>()

        val surfaced = runCatching {
            persistConnectionAdmissionOrCleanup(
                persistAndAdmit = { _ ->
                    steps += "persist"
                    throw failure
                },
                cleanup = { steps += "cleanup" },
            )
        }.exceptionOrNull()

        assertSame(failure, surfaced)
        assertEquals(listOf("persist", "cleanup"), steps)
    }

    @Test
    fun `cancellation after admission does not clean the durable connection`() = runBlocking {
        val cancellation = kotlinx.coroutines.CancellationException("cancelled after admission")
        val steps = mutableListOf<String>()

        val surfaced = runCatching {
            persistConnectionAdmissionOrCleanup(
                persistAndAdmit = { markAdmissionComplete ->
                    steps += "persist"
                    markAdmissionComplete()
                    steps += "admit"
                    throw cancellation
                },
                cleanup = { steps += "cleanup" },
            )
        }.exceptionOrNull()

        assertSame(cancellation, surfaced)
        assertEquals(listOf("persist", "admit"), steps)
    }

    @Test
    fun `failed reconnect admission leaves the displaced SSH session open`() = runBlocking {
        val failure = IllegalStateException("admission failed")
        val steps = mutableListOf<String>()

        val surfaced = runCatching {
            completeConnectionAdmission(
                allowReconnect = {
                    steps += "allow"
                    throw failure
                },
                markAdmissionComplete = { steps += "admit" },
                displacedSessionId = "previous",
                currentSessionId = "replacement",
                closeSession = { steps += "close:$it" },
            )
        }.exceptionOrNull()

        assertSame(failure, surfaced)
        assertEquals(listOf("allow"), steps)
    }

    @Test
    fun `overlapping SSH admissions serialize rollback and successor displacement`() = runBlocking {
        for (successorFails in listOf(false, true)) {
            val coordinator = SshSessionAdmissionCoordinator()
            val mappings = SshSessionMappings().apply { record("server", "original") }
            val liveSessions = mutableSetOf("original", "first", "successor")
            val steps = mutableListOf<String>()
            val firstAdmissionEntered = CompletableDeferred<Unit>()
            val releaseFirstAdmission = CompletableDeferred<Unit>()
            val successorRecorded = CompletableDeferred<Unit>()

            suspend fun admit(sessionId: String, fails: Boolean): Result<Unit> = runCatching {
                coordinator.withAdmission("server") {
                    var displacedSessionId = mappings.activeSessionId("server")
                    var sessionRecordChanged = false
                    persistConnectionAdmissionOrCleanup(
                        persistAndAdmit = { markAdmissionComplete ->
                            displacedSessionId = mappings.record("server", sessionId)
                            sessionRecordChanged = true
                            steps += "record:$sessionId"
                            if (sessionId == "first") {
                                firstAdmissionEntered.complete(Unit)
                                releaseFirstAdmission.await()
                            } else {
                                successorRecorded.complete(Unit)
                            }
                            completeConnectionAdmission(
                                allowReconnect = {
                                    steps += "allow:$sessionId"
                                    if (fails) error("admission failed: $sessionId")
                                },
                                markAdmissionComplete = { steps += "admit:$sessionId" },
                                displacedSessionId = displacedSessionId,
                                currentSessionId = sessionId,
                                closeSession = { displaced ->
                                    check(liveSessions.remove(displaced)) { "unknown SSH session: $displaced" }
                                    steps += "close:$displaced"
                                },
                            )
                        },
                        cleanup = {
                            if (sessionRecordChanged) {
                                mappings.rollbackRecord("server", sessionId, displacedSessionId)
                                steps += "rollback:$sessionId"
                            }
                            if (displacedSessionId != sessionId) {
                                check(liveSessions.remove(sessionId)) { "unknown SSH session: $sessionId" }
                                steps += "close:$sessionId"
                            }
                        },
                    )
                }
            }

            val first = async(start = CoroutineStart.UNDISPATCHED) { admit("first", fails = true) }
            firstAdmissionEntered.await()
            val successor = async(start = CoroutineStart.UNDISPATCHED) {
                admit("successor", fails = successorFails)
            }

            assertFalse(successorRecorded.isCompleted)
            releaseFirstAdmission.complete(Unit)
            assertTrue(first.await().isFailure)
            val successorResult = successor.await()

            assertTrue(steps.indexOf("close:first") < steps.indexOf("record:successor"))
            if (successorFails) {
                assertTrue(successorResult.isFailure)
                assertEquals("original", mappings.activeSessionId("server"))
                assertEquals(setOf("original"), liveSessions)
            } else {
                assertTrue(successorResult.isSuccess)
                assertEquals("successor", mappings.activeSessionId("server"))
                assertEquals(setOf("successor"), liveSessions)
            }
        }
    }

    @Test
    fun `state directory uses neutral root and Rust-compatible host encoding`() {
        val filesDir = File("/data/user/0/com.remora.android/files")

        assertEquals(
            File(filesDir, "remora-bridges/host%2Elocal%3A22"),
            sshBridgeStateDirectory(filesDir, "host.local:22"),
        )
    }

    @Test
    fun `host encoding percent encodes UTF-8 bytes and punctuation`() {
        assertEquals("host%5Fname%2D1", encodeBridgeStateHost("host_name-1"))
        assertEquals("caf%C3%A9", encodeBridgeStateHost("café"))
    }
}
