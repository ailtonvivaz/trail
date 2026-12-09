package app.vivaz.trail.runner

import android.os.Bundle
import java.util.Base64

internal data class RunnerConfiguration(
  val requestedPort: Int,
  val secret: ByteArray,
  val nonce: String,
  val daemonBootID: String,
  val deviceID: String,
  val bootIdentity: String,
  val sessionID: String,
  val generationOrdinal: Long,
  val artifactGeneration: String,
  val buildIdentity: String,
) {
  init {
    require(requestedPort in 1..65535) { "port must be between 1 and 65535" }
    require(secret.size >= RunnerProtocol.MINIMUM_SECRET_BYTES) {
      "secret must contain at least ${RunnerProtocol.MINIMUM_SECRET_BYTES} bytes"
    }
    validateIdentity("nonce", nonce)
    validateIdentity("daemonBootID", daemonBootID)
    validateIdentity("deviceID", deviceID)
    validateIdentity("bootIdentity", bootIdentity)
    validateIdentity("sessionID", sessionID)
    require(generationOrdinal > 0) { "generationOrdinal must be positive" }
    validateIdentity("artifactGeneration", artifactGeneration)
    validateIdentity("buildIdentity", buildIdentity)
    require(buildIdentity == BuildConfig.RUNNER_BUILD_IDENTITY) {
      "buildIdentity does not identify this Runner build"
    }
    require(artifactGeneration == BuildConfig.RUNNER_ARTIFACT_GENERATION) {
      "artifactGeneration does not identify this Runner artifact"
    }
  }

  override fun equals(other: Any?): Boolean =
    other is RunnerConfiguration &&
      requestedPort == other.requestedPort &&
      secret.contentEquals(other.secret) &&
      nonce == other.nonce &&
      daemonBootID == other.daemonBootID &&
      deviceID == other.deviceID &&
      bootIdentity == other.bootIdentity &&
      sessionID == other.sessionID &&
      generationOrdinal == other.generationOrdinal &&
      artifactGeneration == other.artifactGeneration &&
      buildIdentity == other.buildIdentity

  override fun hashCode(): Int {
    var result = requestedPort
    result = 31 * result + secret.contentHashCode()
    result = 31 * result + nonce.hashCode()
    result = 31 * result + daemonBootID.hashCode()
    result = 31 * result + deviceID.hashCode()
    result = 31 * result + bootIdentity.hashCode()
    result = 31 * result + sessionID.hashCode()
    result = 31 * result + generationOrdinal.hashCode()
    result = 31 * result + artifactGeneration.hashCode()
    result = 31 * result + buildIdentity.hashCode()
    return result
  }

  companion object {
    fun from(arguments: Bundle?): RunnerConfiguration {
      requireNotNull(arguments) { "instrumentation arguments are required" }
      val secretText = required(arguments, "secret")
      val secret = try {
        Base64.getDecoder().decode(secretText)
      } catch (_: IllegalArgumentException) {
        throw IllegalArgumentException("secret must be valid base64")
      }
      val requestedPort = arguments.getString("port")?.trim()?.toIntOrNull()
        ?: throw IllegalArgumentException("port must be an integer")
      return RunnerConfiguration(
        requestedPort = requestedPort,
        secret = secret,
        nonce = required(arguments, "nonce"),
        daemonBootID = required(arguments, "daemonBootID"),
        deviceID = required(arguments, "deviceID"),
        bootIdentity = required(arguments, "bootIdentity"),
        sessionID = required(arguments, "sessionID"),
        generationOrdinal = required(arguments, "generationOrdinal").toLongOrNull()
          ?: throw IllegalArgumentException("generationOrdinal must be an integer"),
        artifactGeneration = required(arguments, "artifactGeneration"),
        buildIdentity = required(arguments, "buildIdentity"),
      )
    }

    private fun required(arguments: Bundle, name: String): String =
      arguments.getString(name)?.trim()?.takeIf(String::isNotEmpty)
        ?: throw IllegalArgumentException("missing instrumentation argument: $name")

    private fun validateIdentity(name: String, value: String) {
      val size = value.toByteArray(Charsets.UTF_8).size
      require(size in 1..RunnerProtocol.MAXIMUM_IDENTITY_FIELD_BYTES) {
        "$name exceeds the protocol identity limit"
      }
    }
  }
}
