package app.vivaz.trail.runner

import java.util.Base64
import org.json.JSONObject

/** The host side of the Runner handshake, for tests that need an authenticated connection. */
internal object RunnerTestHandshake {
  val secret: ByteArray = ByteArray(32) { it.toByte() }

  /** `runner.accepted` carrying the proof for [handshake], computed from the secret like the host does. */
  fun accepted(
    handshake: JSONObject,
    secret: ByteArray = this.secret,
    nonce: String,
  ): JSONObject {
    val claims = handshake.getJSONObject("payload").getJSONObject("claims")
    val proof = RunnerMessages.acceptedProof(
      secret = secret,
      runnerChallenge = claims.getString("runnerChallenge"),
      runnerInstanceID = claims.getString("runnerInstanceID"),
      nonce = nonce,
    )
    return JSONObject()
      .put("version", RunnerProtocol.versionJson())
      .put("type", RunnerProtocol.ACCEPTED)
      .put("payload", JSONObject().put("proof", Base64.getEncoder().encodeToString(proof)))
  }
}
