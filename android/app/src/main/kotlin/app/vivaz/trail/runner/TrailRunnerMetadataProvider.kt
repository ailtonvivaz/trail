package app.vivaz.trail.runner

import android.content.ContentProvider
import android.content.ContentValues
import android.content.Intent
import android.database.Cursor
import android.database.MatrixCursor
import android.graphics.Bitmap
import android.graphics.Canvas
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.ParcelFileDescriptor
import android.util.Log
import java.io.File
import java.io.FileOutputStream
import org.json.JSONArray
import org.json.JSONObject

/**
 * Read-only metadata ADB reads without the private channel: artifact identity, application icons
 * and the launcher names of installed applications.
 */
class TrailRunnerMetadataProvider : ContentProvider() {
  override fun onCreate(): Boolean = true

  override fun call(method: String, arg: String?, extras: Bundle?): Bundle {
    require(method == METHOD_IDENTITY) { "unsupported metadata method" }
    return Bundle().apply {
      putString("product", BuildConfig.APPLICATION_ID)
      putString("artifactGeneration", BuildConfig.RUNNER_ARTIFACT_GENERATION)
      putString("buildIdentity", BuildConfig.RUNNER_BUILD_IDENTITY)
      putInt("protocolMajor", BuildConfig.RUNNER_PROTOCOL_MAJOR)
      putInt("protocolMinor", BuildConfig.RUNNER_PROTOCOL_MINOR)
      putLong("versionCode", BuildConfig.VERSION_CODE.toLong())
      putString("versionName", BuildConfig.VERSION_NAME)
    }
  }

  override fun query(
    uri: Uri,
    projection: Array<out String>?,
    selection: String?,
    selectionArgs: Array<out String>?,
    sortOrder: String?,
  ): Cursor {
    if (uri == IDENTITY_URI) {
      return MatrixCursor(IDENTITY_COLUMNS, 1).apply {
        addRow(
          arrayOf<Any>(
            BuildConfig.APPLICATION_ID,
            BuildConfig.RUNNER_ARTIFACT_GENERATION,
            BuildConfig.RUNNER_BUILD_IDENTITY,
            BuildConfig.RUNNER_PROTOCOL_MAJOR,
            BuildConfig.RUNNER_PROTOCOL_MINOR,
          ),
        )
      }
    }

    val applicationID = requireApplicationIconID(uri)
    val context = requireNotNull(context) { "metadata provider context is unavailable" }
    return try {
      val packageInfo = context.packageManager.getPackageInfo(applicationID, 0)
      val applicationInfo = context.packageManager.getApplicationInfo(applicationID, 0)
      MatrixCursor(APPLICATION_ICON_COLUMNS, 1).apply {
        addRow(
          arrayOf<Any>(
            packageVersionCode(packageInfo),
            packageInfo.lastUpdateTime,
            applicationInfo.icon,
          ),
        )
      }
    } catch (error: Exception) {
      Log.d(TAG, "application icon metadata unavailable for $applicationID", error)
      MatrixCursor(APPLICATION_ICON_COLUMNS, 0)
    }
  }

  override fun getType(uri: Uri): String {
    if (uri == IDENTITY_URI) {
      return "vnd.android.cursor.item/vnd.app.vivaz.trail.runner.identity"
    }
    if (uri == APPLICATION_LABELS_URI) {
      return APPLICATION_LABELS_MEDIA_TYPE
    }
    requireApplicationIconID(uri)
    return APPLICATION_ICON_MEDIA_TYPE
  }

  override fun openFile(uri: Uri, mode: String): ParcelFileDescriptor? {
    require(mode == "r") { "application icons are read-only" }
    if (uri == APPLICATION_LABELS_URI) {
      return openApplicationLabels()
    }
    val applicationID = requireApplicationIconID(uri)
    val context = requireNotNull(context) { "metadata provider context is unavailable" }
    return try {
      val drawable = context.packageManager.getApplicationIcon(applicationID)
      val bitmap = Bitmap.createBitmap(ICON_SIZE, ICON_SIZE, Bitmap.Config.ARGB_8888)
      try {
        val canvas = Canvas(bitmap)
        drawable.setBounds(0, 0, ICON_SIZE, ICON_SIZE)
        drawable.draw(canvas)
        val output = File(
          context.cacheDir,
          "application-icon-${applicationID.replace('.', '_')}.png",
        )
        FileOutputStream(output, false).use { stream ->
          check(bitmap.compress(Bitmap.CompressFormat.PNG, 100, stream)) {
            "application icon PNG compression failed"
          }
          stream.flush()
        }
        check(output.length() in 1..MAXIMUM_ICON_BYTES) {
          "application icon PNG is empty or exceeds its byte limit"
        }
        ParcelFileDescriptor.open(output, ParcelFileDescriptor.MODE_READ_ONLY)
      } finally {
        bitmap.recycle()
      }
    } catch (error: Exception) {
      Log.d(TAG, "application icon rendering unavailable for $applicationID", error)
      null
    }
  }
  /**
   * The user-visible name of every launchable application, as the launcher shows it
   * (`PackageManager.getApplicationLabel`). JSON through `openFile` keeps labels with commas or
   * line breaks intact, which the `content query` row text cannot.
   */
  private fun openApplicationLabels(): ParcelFileDescriptor? {
    val context = requireNotNull(context) { "metadata provider context is unavailable" }
    return try {
      val packageManager = context.packageManager
      val launcher = Intent(Intent.ACTION_MAIN).addCategory(Intent.CATEGORY_LAUNCHER)
      val applications = JSONArray()
      packageManager.queryIntentActivities(launcher, 0)
        .map { it.activityInfo.applicationInfo }
        .distinctBy { it.packageName }
        .forEach { applicationInfo ->
          val label = packageManager.getApplicationLabel(applicationInfo).toString().trim()
          if (label.isNotEmpty()) {
            applications.put(
              JSONObject()
                .put("applicationID", applicationInfo.packageName)
                .put("label", label),
            )
          }
        }
      val output = File(context.cacheDir, "application-labels.json")
      FileOutputStream(output, false).use { stream ->
        stream.write(JSONObject().put("applications", applications).toString().toByteArray(Charsets.UTF_8))
        stream.flush()
      }
      check(output.length() in 1..MAXIMUM_LABELS_BYTES) {
        "application labels are empty or exceed their byte limit"
      }
      ParcelFileDescriptor.open(output, ParcelFileDescriptor.MODE_READ_ONLY)
    } catch (error: Exception) {
      Log.d(TAG, "application labels unavailable", error)
      null
    }
  }

  override fun insert(uri: Uri, values: ContentValues?): Uri? = null
  override fun delete(uri: Uri, selection: String?, selectionArgs: Array<out String>?): Int = 0
  override fun update(
    uri: Uri,
    values: ContentValues?,
    selection: String?,
    selectionArgs: Array<out String>?,
  ): Int = 0

  companion object {
    private const val AUTHORITY = "app.vivaz.trail.runner.metadata"
    private const val APPLICATION_ICON_PATH = "application-icons"
    private const val APPLICATION_ICON_MEDIA_TYPE = "image/png"
    private const val APPLICATION_LABELS_PATH = "application-labels"
    private const val APPLICATION_LABELS_MEDIA_TYPE = "application/json"
    private const val MAXIMUM_LABELS_BYTES = 4L * 1_024L * 1_024L
    private const val ICON_SIZE = 256
    private const val MAXIMUM_ICON_BYTES = 4L * 1_024L * 1_024L
    private const val MAXIMUM_APPLICATION_ID_BYTES = 255
    private const val TAG = "TrailRunnerMetadata"
    private val IDENTITY_URI = Uri.parse("content://$AUTHORITY/identity")
    private val APPLICATION_LABELS_URI = Uri.parse("content://$AUTHORITY/$APPLICATION_LABELS_PATH")
    private val IDENTITY_COLUMNS = arrayOf(
      "applicationID",
      "artifactGeneration",
      "buildIdentity",
      "protocolMajor",
      "protocolMinor",
    )
    private val APPLICATION_ICON_COLUMNS = arrayOf(
      "versionCode",
      "lastUpdateTime",
      "iconResourceID",
    )
    const val METHOD_IDENTITY = "identity"

    @Suppress("DEPRECATION")
    private fun packageVersionCode(packageInfo: android.content.pm.PackageInfo): Long =
      if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
        packageInfo.longVersionCode
      } else {
        packageInfo.versionCode.toLong()
      }

    internal fun isValidApplicationID(value: String): Boolean =
      value.isNotEmpty() &&
        value.toByteArray(Charsets.UTF_8).size <= MAXIMUM_APPLICATION_ID_BYTES &&
        !value.startsWith('.') &&
        !value.endsWith('.') &&
        !value.contains("..") &&
        value.all { character ->
          character.isLetterOrDigit() || character == '_' || character == '.'
        }

    private fun requireApplicationIconID(uri: Uri): String {
      require(uri.authority == AUTHORITY) { "unsupported metadata authority" }
      val segments = uri.pathSegments
      require(segments.size == 2 && segments[0] == APPLICATION_ICON_PATH) {
        "unsupported metadata URI"
      }
      return segments[1].also {
        require(isValidApplicationID(it)) { "invalid application identifier" }
      }
    }
  }
}
