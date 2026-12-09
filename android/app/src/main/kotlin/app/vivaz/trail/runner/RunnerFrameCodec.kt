package app.vivaz.trail.runner

import java.io.DataInputStream
import java.io.DataOutputStream
import java.io.EOFException
import java.io.InputStream
import java.io.OutputStream
import org.json.JSONObject

internal object RunnerFrameCodec {
  /** [maximumBytes] lets a caller that talks to an unauthenticated peer refuse large frames early. */
  fun read(input: InputStream, maximumBytes: Int = RunnerProtocol.MAXIMUM_TOOL_BYTES): ByteArray {
    val stream = DataInputStream(input)
    val byteCount = try {
      stream.readInt()
    } catch (error: EOFException) {
      throw RunnerProtocolException("connection closed before a frame header", error)
    }
    if (byteCount !in 1..maximumBytes) {
      throw RunnerProtocolException("inbound frame length is outside the protocol limit")
    }
    return ByteArray(byteCount).also { payload ->
      try {
        stream.readFully(payload)
      } catch (error: EOFException) {
        throw RunnerProtocolException("connection closed during a control frame", error)
      }
    }
  }

  fun write(
    output: OutputStream,
    value: JSONObject,
    maximumBytes: Int = RunnerProtocol.MAXIMUM_CONTROL_BYTES,
  ) {
    require(maximumBytes in RunnerProtocol.MAXIMUM_CONTROL_BYTES..RunnerProtocol.MAXIMUM_PERCEPTION_BYTES) {
      "outbound frame limit is unsupported"
    }
    val payload = value.toString().toByteArray(Charsets.UTF_8)
    if (payload.size !in 1..maximumBytes) {
      throw RunnerProtocolException("encoded frame exceeds the protocol limit")
    }
    DataOutputStream(output).apply {
      writeInt(payload.size)
      write(payload)
      flush()
    }
  }
}
