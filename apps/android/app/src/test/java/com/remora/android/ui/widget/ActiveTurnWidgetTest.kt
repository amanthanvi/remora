package com.remora.android.ui.widget

import org.junit.Assert.assertEquals
import org.junit.Test

class ActiveTurnWidgetTest {
    @Test
    fun labelReportsOnlyHowManyTurnsAreActive() {
        assertEquals("No active turns", activeTurnLabel(0))
        assertEquals("1 active turn", activeTurnLabel(1))
        assertEquals("99 active turns", activeTurnLabel(99))
        assertEquals("99+ active turns", activeTurnLabel(100))
        assertEquals("No active turns", activeTurnLabel(-1))
    }
}
