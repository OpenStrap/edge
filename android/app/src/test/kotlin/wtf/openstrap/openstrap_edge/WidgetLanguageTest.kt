package wtf.openstrap.openstrap_edge

import org.junit.Assert.assertEquals
import org.junit.Test

/** A widget's labels sit beside text Dart already translated, so both sides
 *  must settle on the same language. */
class WidgetLanguageTest {
    @Test
    fun skipsPhoneLanguagesTheAppDoesNotOffer() {
        assertEquals("ru", StrapWidgets.widgetLanguage(null, listOf("uk", "ru")))
        assertEquals("en", StrapWidgets.widgetLanguage(null, listOf("nl")))
    }

    @Test
    fun savedLanguageWinsOnlyWhileTheAppOffersIt() {
        assertEquals("de", StrapWidgets.widgetLanguage("de", listOf("en")))
        assertEquals("fr", StrapWidgets.widgetLanguage("xx", listOf("fr")))
    }
}
