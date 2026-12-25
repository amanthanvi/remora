package com.remora.android.state

import java.io.IOException
import java.util.Base64
import kotlinx.coroutines.runBlocking
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test

class ChatGPTOAuthRefreshTest {
    private val original = login(account = "acct_a", user = "user_1", refreshToken = "refresh_old")
    private var stored: ChatGPTOAuthTokenBundle? = original

    @Test
    fun refreshReplacesTheStoredLogin() {
        val response = login(account = "acct_a", user = "user_1", refreshToken = "refresh_new")

        assertEquals(response, loadOrRefresh { response })
        assertEquals(response, stored)
    }

    @Test
    fun refreshKeepsTheStoredRefreshTokenWhenTheServerSendsNone() {
        val response = login(account = "acct_a", user = "user_1", refreshToken = null)

        assertEquals(response.copy(refreshToken = "refresh_old"), loadOrRefresh { response })
        assertEquals(response.copy(refreshToken = "refresh_old"), stored)
    }

    @Test
    fun refreshForAnotherAccountOrUserIsReportedAndNotSaved() {
        for (response in listOf(
            login(account = "acct_b", user = "user_1", refreshToken = "refresh_new"),
            login(account = "acct_a", user = "user_2", refreshToken = "refresh_new"),
        )) {
            assertThrows(ChatGPTOAuthAccountMismatchException::class.java) { loadOrRefresh { response } }
            assertEquals(original, stored)
        }
    }

    @Test
    fun loginStoredDuringTheRefreshWins() {
        val response = login(account = "acct_a", user = "user_1", refreshToken = "refresh_new")
        for (newer in listOf(
            login(account = "acct_b", user = "user_2", refreshToken = "refresh_b"),
            login(account = "acct_a", user = "user_2", refreshToken = "refresh_other_user"),
            login(account = "acct_a", user = "user_1", refreshToken = "refresh_newer"),
        )) {
            stored = original
            assertEquals(newer, loadOrRefresh { stored = newer; response })
            assertEquals(newer, stored)
        }
    }

    @Test
    fun signOutDuringTheRefreshIsNotUndone() {
        assertNull(loadOrRefresh { stored = null; original.copy(refreshToken = "refresh_new") })
        assertNull(stored)
        stored = original
        assertNull(loadOrRefresh { stored = null; throw IOException("offline") })
    }

    @Test
    fun failedRefreshFallsBackToTheStoredLogin() {
        assertEquals(original, loadOrRefresh { throw IOException("offline") })
        assertEquals(original, stored)
    }

    @Test
    fun restoreSignsInWithTheLoginStoredAfterTheRefresh() {
        val newer = login(account = "acct_b", user = "user_2", refreshToken = "refresh_b")
        val attempts = mutableListOf<ChatGPTOAuthTokenBundle>()

        assertTrue(restore(attempts) { stored = newer; throw IOException("offline") })
        assertEquals(listOf(newer), attempts)
    }

    @Test
    fun restoreDoesNotSignInAfterASignOut() {
        val attempts = mutableListOf<ChatGPTOAuthTokenBundle>()

        assertFalse(restore(attempts) { stored = null })
        assertEquals(emptyList<ChatGPTOAuthTokenBundle>(), attempts)
    }

    @Test
    fun tokenResponseWithoutAccountOrRefreshTokenIsHandled() {
        val idToken = idToken(account = "acct_a", user = "user_1")
        val payload = JSONObject()
            .put("access_token", "access")
            .put("id_token", idToken)
            .put("refresh_token", JSONObject.NULL)
        val tokens = ChatGPTOAuth.tokenBundleFromPayload(payload)

        assertEquals("acct_a", tokens.accountId)
        assertNull(tokens.refreshToken)
        assertThrows(ChatGPTOAuthException::class.java) {
            ChatGPTOAuth.tokenBundleFromPayload(payload.put("id_token", idToken(account = null, user = "user_1")))
        }
    }

    private fun loadOrRefresh(exchange: () -> ChatGPTOAuthTokenBundle): ChatGPTOAuthTokenBundle? = runBlocking {
        ChatGPTOAuth.loadStoredOrRefreshedTokens(
            load = { stored },
            exchange = { refreshToken ->
                assertEquals("refresh_old", refreshToken)
                exchange()
            },
            save = { stored = it },
        )
    }

    private fun restore(
        attempts: MutableList<ChatGPTOAuthTokenBundle>,
        refresh: () -> Unit,
    ): Boolean = runBlocking {
        ChatGPTOAuth.restoreStoredLogin(
            load = { stored },
            refresh = { refresh() },
            login = { attempts.add(it) },
            retryDelayMs = 0,
        )
    }

    private fun login(account: String, user: String, refreshToken: String?) = ChatGPTOAuthTokenBundle(
        accessToken = "access",
        idToken = idToken(account, user),
        refreshToken = refreshToken,
        accountId = account,
        planType = null,
    )

    private fun idToken(account: String?, user: String): String {
        val claims = JSONObject().put("chatgpt_account_id", account ?: JSONObject.NULL).put("chatgpt_user_id", user)
        val payload = JSONObject().put("https://api.openai.com/auth", claims).toString().toByteArray()
        return "header.${Base64.getUrlEncoder().withoutPadding().encodeToString(payload)}.signature"
    }
}
