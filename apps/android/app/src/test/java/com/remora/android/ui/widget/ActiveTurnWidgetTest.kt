package com.remora.android.ui.widget

import org.junit.Assert.assertEquals
import org.junit.Test

class ActiveTurnWidgetTest {
    @Test
    fun labelReportsOnlyHowManyTurnsAreActive() {
        assertEquals("No active turns", activeTurnLabel(0))
        assertEquals("1 active turn", activeTurnLabel(1))
        assertEquals("12 active turns", activeTurnLabel(12))
    }
}
