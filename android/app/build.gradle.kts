import java.io.File
import java.nio.ByteBuffer
import java.security.MessageDigest
import java.util.Base64

plugins {
  id("com.android.application")
  id("org.jetbrains.kotlin.android")
}

val runnerPackage = "app.vivaz.trail.runner"
val runnerVersionCode = 1
val runnerVersionName = "1.0.0"
val protocolMajor = 0
val protocolMinor = 1

fun runnerInputFingerprint(root: File, buildInputs: Collection<File>): String {
  val digest = MessageDigest.getInstance("SHA-256")
  buildInputs
    .filter(File::isFile)
    .map { file ->
      val relativePath = root.toPath().relativize(file.toPath()).joinToString("/")
      relativePath to file
    }
    .sortedBy { (relativePath, _) -> relativePath }
    .forEach { (relativePath, file) ->
      val pathBytes = relativePath.toByteArray(Charsets.UTF_8)
      val contents = file.readBytes()
      digest.update(ByteBuffer.allocate(Int.SIZE_BYTES).putInt(pathBytes.size).array())
      digest.update(pathBytes)
      digest.update(ByteBuffer.allocate(Long.SIZE_BYTES).putLong(contents.size.toLong()).array())
      digest.update(contents)
    }
  return digest.digest().joinToString(separator = "") { byte -> "%02x".format(byte) }
}

// Release signing key, from the environment (CI secrets) or a Gradle property of the same name:
//   TRAIL_RUNNER_KEYSTORE_BASE64    the keystore file, base64 (or TRAIL_RUNNER_KEYSTORE_PATH, a file path)
//   TRAIL_RUNNER_KEYSTORE_PASSWORD  its store password
//   TRAIL_RUNNER_KEY_ALIAS          the key alias
//   TRAIL_RUNNER_KEY_PASSWORD       the key password
fun runnerReleaseEnv(name: String): String? =
  (System.getenv(name) ?: providers.gradleProperty(name).orNull)?.takeIf { it.isNotBlank() }

val runnerReleaseKeystore: File? = run {
  val path = runnerReleaseEnv("TRAIL_RUNNER_KEYSTORE_PATH")
  val base64 = runnerReleaseEnv("TRAIL_RUNNER_KEYSTORE_BASE64")
  when {
    path != null -> File(path).also { check(it.isFile) { "TRAIL_RUNNER_KEYSTORE_PATH does not point to a file: $path" } }
    base64 != null -> layout.buildDirectory.file("runner-release-key/runner-release.keystore").get().asFile.also {
      it.parentFile.mkdirs()
      it.writeBytes(Base64.getMimeDecoder().decode(base64))
    }
    else -> null
  }
}

// A build in CI is a release build: it must not fall back to the machine's debug key, because an
// APK signed with it could never upgrade the one signed with the stable key.
val requireRunnerReleaseKey by tasks.registering {
  group = "verification"
  description = "Fails a CI build that lacks the Runner release signing key."
  doLast {
    if (System.getenv("CI") == "true") {
      val missing = listOf(
        "TRAIL_RUNNER_KEY_ALIAS",
        "TRAIL_RUNNER_KEY_PASSWORD",
        "TRAIL_RUNNER_KEYSTORE_PASSWORD",
      ).filter { runnerReleaseEnv(it) == null } +
        (if (runnerReleaseKeystore == null) listOf("TRAIL_RUNNER_KEYSTORE_BASE64") else emptyList())
      check(missing.isEmpty()) {
        "Runner release signing key is incomplete in CI; set: ${missing.joinToString()}"
      }
    }
  }
}

val runnerFingerprintInputs = fileTree("src").files + listOf(
  project.file("build.gradle.kts"),
  rootProject.file("build.gradle.kts"),
  rootProject.file("settings.gradle.kts"),
  rootProject.file("gradle.properties"),
  rootProject.file("gradle/wrapper/gradle-wrapper.properties"),
)
val runnerBuildFingerprint = runnerInputFingerprint(rootProject.projectDir, runnerFingerprintInputs)
val runnerBuildIdentity =
  "$runnerPackage@$runnerVersionName+$runnerVersionCode#$runnerBuildFingerprint"
val runnerArtifactGeneration = "sha256-$runnerBuildFingerprint"

android {
  namespace = runnerPackage
  compileSdk = 36

  defaultConfig {
    applicationId = runnerPackage
    minSdk = 26
    targetSdk = 36
    versionCode = runnerVersionCode
    versionName = runnerVersionName
    testInstrumentationRunner = "$runnerPackage.TrailRunnerInstrumentation"

    buildConfigField("int", "RUNNER_PROTOCOL_MAJOR", protocolMajor.toString())
    buildConfigField("int", "RUNNER_PROTOCOL_MINOR", protocolMinor.toString())
    buildConfigField("String", "RUNNER_BUILD_IDENTITY", "\"$runnerBuildIdentity\"")
    buildConfigField("String", "RUNNER_ARTIFACT_GENERATION", "\"$runnerArtifactGeneration\"")
  }

  compileOptions {
    sourceCompatibility = JavaVersion.VERSION_17
    targetCompatibility = JavaVersion.VERSION_17
  }

  buildFeatures {
    buildConfig = true
  }

  signingConfigs {
    // The stable Runner key exists only where a release is built (CI secrets). Without it, builds
    // sign with Android Gradle Plugin's own debug key, which it creates once per machine under the
    // user's Android home (`~/.android/debug.keystore`, alias `androiddebugkey`, password `android`;
    // public development values, not secrets). One key per machine keeps `adb install` upgrading
    // in place across builds; a key per build would force an uninstall each time.
    if (runnerReleaseKeystore != null) {
      create("trailRunner") {
        storeFile = runnerReleaseKeystore
        storePassword = runnerReleaseEnv("TRAIL_RUNNER_KEYSTORE_PASSWORD")
        keyAlias = runnerReleaseEnv("TRAIL_RUNNER_KEY_ALIAS")
        keyPassword = runnerReleaseEnv("TRAIL_RUNNER_KEY_PASSWORD")
      }
    }
  }

  // The Runner APK Trail ships is the debug variant (see packageRunnerArtifact), so both variants
  // share the signing choice.
  val runnerSigning = signingConfigs.findByName("trailRunner") ?: signingConfigs.getByName("debug")

  buildTypes {
    debug {
      signingConfig = runnerSigning
      applicationIdSuffix = ""
    }
    release {
      signingConfig = runnerSigning
      isMinifyEnabled = false
    }
  }

  testOptions {
    unitTests.isReturnDefaultValues = true
  }
}

kotlin {
  jvmToolchain(17)
}

dependencies {
  // Mock mode of the Play Services fused provider, which Google Maps reads (S-A2d).
  implementation("com.google.android.gms:play-services-location:21.3.0")
  testImplementation("junit:junit:4.13.2")
  testImplementation("org.json:json:20250107")
  // Real AccessibilityNodeInfo trees for the vendored TalkBack port (JVM stubs cannot hold nodes).
  testImplementation("org.robolectric:robolectric:4.16")
}

fun ByteArray.hexString(): String = joinToString(separator = "") { byte -> "%02x".format(byte) }

val packageRunnerArtifact by tasks.registering {
  group = "build"
  description = "Assembles the installable Runner APK and its verified artifact manifest."
  dependsOn(requireRunnerReleaseKey, "assembleDebug")

  val sourceAPK = layout.buildDirectory.file("outputs/apk/debug/app-debug.apk")
  val artifactDirectory = layout.buildDirectory.dir("trail-artifacts")
  inputs.file(sourceAPK)
  outputs.dir(artifactDirectory)

  doLast {
    val apk = sourceAPK.get().asFile
    check(apk.isFile) { "Runner APK was not produced: ${apk.absolutePath}" }

    val outputDirectory = artifactDirectory.get().asFile
    outputDirectory.mkdirs()
    val outputAPK = outputDirectory.resolve("trail-runner-android.apk")
    apk.copyTo(outputAPK, overwrite = true)

    val sha256 = MessageDigest.getInstance("SHA-256").digest(outputAPK.readBytes()).hexString()
    val escapedPath = outputAPK.name.replace("\\", "\\\\").replace("\"", "\\\"")
    outputDirectory.resolve("trail-runner-android.manifest.json").writeText(
      """
      {
        "formatVersion": 1,
        "apk": "$escapedPath",
        "apkSHA256": "$sha256",
        "artifactGeneration": "$runnerArtifactGeneration",
        "buildIdentity": "$runnerBuildIdentity",
        "applicationID": "$runnerPackage",
        "instrumentationRunner": "$runnerPackage.TrailRunnerInstrumentation",
        "metadataProviderAuthority": "$runnerPackage.metadata",
        "protocolMajor": $protocolMajor,
        "protocolMinor": $protocolMinor,
        "versionCode": $runnerVersionCode,
        "versionName": "$runnerVersionName"
      }
      """.trimIndent() + "\n",
      Charsets.UTF_8,
    )
  }
}

// Every APK build checks the key first, so a CI build can never fall back to the machine's debug key.
tasks.matching { it.name == "assembleDebug" || it.name == "assembleRelease" }.configureEach {
  dependsOn(requireRunnerReleaseKey)
}
