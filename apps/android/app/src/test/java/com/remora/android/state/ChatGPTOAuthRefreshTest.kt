package com.remora.android.state

import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertThrows
import org.junit.Test

class ChatGPTOAuthRefreshTest {
    private val original = login(account = "acct_a", refreshToken = "refresh_old")
    private var stored: ChatGPTOAuthTokenBundle? = original

    @Test
    fun refreshReplacesTheStoredLoginForTheSameAccount() {
        val response = login(account = "acct_a", refreshToken = "refresh_new")

        assertEquals(response, refresh(response))
        assertEquals(response, stored)
    }

    @Test
    fun refreshKeepsTheStoredRefreshTokenWhenTheServerSendsNone() {
        val response = login(account = "acct_a", refreshToken = null)

        assertEquals(response.copy(refreshToken = "refresh_old"), refresh(response))
        assertEquals(response.copy(refreshToken = "refresh_old"), stored)
    }

    @Test
    fun refreshForAnotherAccountIsNotSaved() {
        val response = login(account = "acct_b", refreshToken = "refresh_new")

        assertThrows(ChatGPTOAuthAccountMismatchException::class.java) { refresh(response) }
        assertEquals(original, stored)
    }

    @Test
    fun refreshDoesNotUndoASignOutOrAccountSwitch() {
        val response = login(account = "acct_a", refreshToken = "refresh_new")

        for (storedAfterwards in listOf(null, login(account = "acct_b", refreshToken = "refresh_b"))) {
            stored = original
            assertThrows(ChatGPTOAuthAccountMismatchException::class.java) {
                refresh(response) { stored = storedAfterwards }
            }
            assertEquals(storedAfterwards, stored)
        }
    }

    private fun refresh(
        response: ChatGPTOAuthTokenBundle,
        duringExchange: () -> Unit = {},
    ): ChatGPTOAuthTokenBundle = runBlocking {
        ChatGPTOAuth.refreshTokens(
            load = { stored },
            exchange = { refreshToken ->
                assertEquals("refresh_old", refreshToken)
                duringExchange()
                response
            },
            save = { stored = it },
        )
    }

    private fun login(account: String, refreshToken: String?) = ChatGPTOAuthTokenBundle(
        accessToken = "access_$account",
        idToken = "id_$account",
        refreshToken = refreshToken,
        accountId = account,
        planType = null,
    )
}
