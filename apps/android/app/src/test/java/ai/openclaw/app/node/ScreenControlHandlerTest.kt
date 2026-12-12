package ai.openclaw.app.node

import ai.openclaw.app.gateway.InvokeResult
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.test.UnconfinedTestDispatcher
import kotlinx.coroutines.test.resetMain
import kotlinx.coroutines.test.setMain
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test

@OptIn(ExperimentalCoroutinesApi::class)
class ScreenControlHandlerTest : NodeHandlerRobolectricTest() {

  @Before
  fun useUnconfinedMainDispatcher() {
    // handleCapture hops through Dispatchers.Main; Robolectric's paused looper
    // would never run that block, so drive Main inline for these tests.
    Dispatchers.setMain(UnconfinedTestDispatcher())
  }

  @After
  fun resetMainDispatcher() {
    Dispatchers.resetMain()
  }

  private val handler = ScreenControlHandler()

  @Test
  fun handleTap_validCoordinates_reachesServiceCheck() = runBlocking {
    // No accessibility service is bound under Robolectric, so the parse
    // succeeded path must surface ACCESSIBILITY_UNAVAILABLE, not a crash.
    val result = handler.handleTap("""{"x": 540, "y": 1200}""")
    assertFalse(result.ok)
    assertEquals("ACCESSIBILITY_UNAVAILABLE", result.error?.code)
  }

  @Test
  fun handleTap_stringEncodedCoordinates_rejected() = runBlocking {
    // Strict typing: what the approval prompt shows is what executes, so
    // string-encoded coordinates are refused instead of coerced.
    val result = handler.handleTap("""{"x": "540", "y": "1200"}""")
    assertFalse(result.ok)
    assertEquals("INVALID_REQUEST", result.error?.code)
  }

  @Test
  fun handleTap_negativeAndInfiniteCoordinates_rejected() = runBlocking {
    assertEquals("INVALID_REQUEST", handler.handleTap("""{"x": -1, "y": 10}""").error?.code)
    assertEquals("INVALID_REQUEST", handler.handleTap("""{"x": 1e999, "y": 10}""").error?.code)
  }

  @Test
  fun handleTap_nonStringExpectedPackage_rejected() = runBlocking {
    val result = handler.handleTap("""{"x": 1, "y": 2, "expectedPackage": 42}""")
    assertEquals("INVALID_REQUEST", result.error?.code)
  }

  @Test
  fun handleTap_missingCoordinates_rejected() = runBlocking {
    val result = handler.handleTap("""{"x": 540}""")
    assertFalse(result.ok)
    assertEquals("INVALID_REQUEST", result.error?.code)
  }

  @Test
  fun handleTap_nullParams_rejected() = runBlocking {
    val result = handler.handleTap(null)
    assertFalse(result.ok)
    assertEquals("INVALID_REQUEST", result.error?.code)
  }

  @Test
  fun handleSwipe_validCoordinates_reachesServiceCheck() = runBlocking {
    val result = handler.handleSwipe("""{"x1": 100, "y1": 100, "x2": 900, "y2": 2000}""")
    assertFalse(result.ok)
    assertEquals("ACCESSIBILITY_UNAVAILABLE", result.error?.code)
  }

  @Test
  fun handleSwipe_missingCoordinates_rejected() = runBlocking {
    val result = handler.handleSwipe("""{"x1": 100, "y1": 100}""")
    assertFalse(result.ok)
    assertEquals("INVALID_REQUEST", result.error?.code)
  }

  @Test
  fun handleSetText_validText_reachesServiceCheck() = runBlocking {
    val result = handler.handleSetText("""{"text": "hello"}""")
    assertFalse(result.ok)
    assertEquals("ACCESSIBILITY_UNAVAILABLE", result.error?.code)
  }

  @Test
  fun handleSetText_emptyText_clearsField_reachesServiceCheck() = runBlocking {
    val result = handler.handleSetText("""{"text": ""}""")
    assertFalse(result.ok)
    assertEquals("ACCESSIBILITY_UNAVAILABLE", result.error?.code)
  }

  @Test
  fun handleSetText_numericText_rejected() = runBlocking {
    val result = handler.handleSetText("""{"text": 123}""")
    assertEquals("INVALID_REQUEST", result.error?.code)
  }

  @Test
  fun handleSetText_oversizedText_rejected() = runBlocking {
    val result = handler.handleSetText("""{"text": "${"a".repeat(10_001)}"}""")
    assertEquals("INVALID_REQUEST", result.error?.code)
  }

  @Test
  fun handleClickText_validText_reachesServiceCheck() = runBlocking {
    val result = handler.handleClickText("""{"text": "发送"}""")
    assertFalse(result.ok)
    assertEquals("ACCESSIBILITY_UNAVAILABLE", result.error?.code)
  }

  @Test
  fun handleClickText_blankText_rejected() = runBlocking {
    assertEquals("INVALID_REQUEST", handler.handleClickText("""{"text": "  "}""").error?.code)
    assertEquals("INVALID_REQUEST", handler.handleClickText("""{"text": 7}""").error?.code)
  }

  @Test
  fun handleBackAndHome_reachServiceCheck() = runBlocking {
    assertEquals("ACCESSIBILITY_UNAVAILABLE", handler.handleBack(null).error?.code)
    assertEquals("ACCESSIBILITY_UNAVAILABLE", handler.handleHome(null).error?.code)
  }

  @Test
  fun handleCapture_withoutService_reportsUnavailable() = runBlocking {
    val result = handler.handleCapture(null)
    assertFalse(result.ok)
    assertEquals("SCREENSHOT_UNAVAILABLE", result.error?.code)
  }

  @Test
  fun isReady_falseWhenServiceNotBound() {
    assertFalse(handler.isReady())
  }

  @Test
  fun captureScaledSize_downscalesPreservingAspect() {
    assertEquals(1080 to 2400, captureScaledSize(1080, 2400, 1080))
    assertEquals(1080 to 2340, captureScaledSize(1440, 3120, 1080))
    assertEquals(720 to 1600, captureScaledSize(1080, 2400, 720))
  }

  @Test
  fun captureScaledSize_neverUpscales() {
    assertEquals(720 to 1600, captureScaledSize(720, 1600, 1080))
  }
}
