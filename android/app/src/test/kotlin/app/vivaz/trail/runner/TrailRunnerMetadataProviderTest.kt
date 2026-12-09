package app.vivaz.trail.runner

import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class TrailRunnerMetadataProviderTest {
  @Test
  fun `application icon IDs accept packages and reject path or URI injection`() {
    assertTrue(TrailRunnerMetadataProvider.isValidApplicationID("com.example.sample_2"))
    assertTrue(TrailRunnerMetadataProvider.isValidApplicationID("android"))
    assertFalse(TrailRunnerMetadataProvider.isValidApplicationID(""))
    assertFalse(TrailRunnerMetadataProvider.isValidApplicationID(".com.example"))
    assertFalse(TrailRunnerMetadataProvider.isValidApplicationID("com..example"))
    assertFalse(TrailRunnerMetadataProvider.isValidApplicationID("com.example/sample"))
    assertFalse(TrailRunnerMetadataProvider.isValidApplicationID("com.example?query=value"))
    assertFalse(TrailRunnerMetadataProvider.isValidApplicationID("a".repeat(256)))
  }
}
