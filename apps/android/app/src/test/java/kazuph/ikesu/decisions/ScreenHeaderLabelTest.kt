package kazuph.ikesu.decisions

import org.junit.Assert.assertEquals
import org.junit.Test

class ScreenHeaderLabelTest {
    @Test
    fun showsDropdownTriangleOnlyWhenMultipleSourcesExist() {
        assertEquals("Mac mini", formatScreenHeaderLabel("Mac mini", 0))
        assertEquals("Mac mini", formatScreenHeaderLabel("Mac mini", 1))
        assertEquals("Mac mini ▾", formatScreenHeaderLabel("Mac mini", 2))
        assertEquals("Mac mini の画面 ▾", formatScreenHeaderLabel("Mac mini の画面", 3))
        assertEquals("Mac mini（閲覧のみ） ▾", formatScreenHeaderLabel("Mac mini（閲覧のみ）", 2))
    }
}
