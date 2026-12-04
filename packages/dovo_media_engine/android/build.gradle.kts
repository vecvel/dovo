// Android library of Dovo's media engine: the Kotlin render layer (src/main/kotlin/com/vecvel/dovo/
// engine/render/), its GL shaders and assets, resources, manifest (permissions, ExportService, the
// FileProvider) and the JNI shim (src/main/cpp). It has no Flutter dependency: hosts reach it
// through its own values (core/EngineValues.kt) and seams (preview/PreviewSurfaces.kt,
// core/EngineContext.kt's ActivityHost and HostViewProvider, core/EventHub.kt's EngineEventSink).
// The dovo_render plugin is its Flutter host (`implementation(project(":dovo_media_engine"))`);
// every Gradle build that includes dovo_render includes this module too (settings.gradle.kts).
// Spike outcomes from AND-01 (docs/editor/spikes/AND-01.md §6.3, R1 no-go -> AND-16 contingency
// preview engine) applied here:
//
// - minSdk stays 24, the app's floor (ARCH §3.2, D-29). AND-01 §6.3 proposed 29; it stays 24
//   because the app (minSdk = flutter.minSdkVersion = 24) cannot merge a library manifest with a
//   higher minSdk, and the player must keep working on API 24-28. Rendering gates on API 29 +
//   GLES 3 + 2 GB at runtime (core/Capabilities.kt, AND-02); code that needs API 29+ is annotated
//   @RequiresApi(29) and lint's NewApi check (abortOnError) enforces it.
// - Media3 1.11.1 is pinned (R1): common, exoplayer (AND-16 slot decks), effect, transformer
//   (export, GO in AND-01), muxer, inspector (MediaExtractorCompat rule-frame PTS, V-N16) and
//   inspector-frame (FrameExtractor EXACT, AND-17). Upgrading means rerunning the AND-01 spike tests
//   (each R1 reproduction turns red with "rerun AND-01" once Media3 fixes it).
// - lint.xml makes Media3's UnstableApi and ExperimentalApi opt-in-required errors, so every file that
//   touches them starts with `@file:OptIn(UnstableApi::class, ExperimentalApi::class)` using
//   androidx.annotation.OptIn (imported; lint ignores kotlin.OptIn for androidx markers, see lint.xml).
//   Negative check (the build must FAIL):
//     ./gradlew :dovo_media_engine:lintDebug -PdovoLintNegativeFixture=true
//   It compiles src/test/kotlin/.../render/lint/{MissingOptIn,WithOptIn}.kt.txt (without / with the
//   opt-in) into the main source set for that one invocation only (never shipped); every error must
//   be in MissingOptIn.kt. Kotlin's own RequiresOptIn markers are opted into module-wide
//   (kotlin.RequiresOptIn, AND-01 §6.3).
// - AND-16 JNI shim (AND-01 §6.3, §7): HardwareBuffer -> EGLImage -> OES texture import for the
//   slot decks' ImageReader frames (API 29 has no SDK HardwareBuffer -> EGLClientBuffer call). It is
//   built with the Android SDK's CMake 3.22.1 from src/main/cpp/CMakeLists.txt (links EGL, GLESv2,
//   android, nativewindow, log) for every ABI the app ships (arm64-v8a, armeabi-v7a, x86_64:
//   rendering runs on armeabi-v7a too; only Auto captions don't, D-43(b)).
// - JVM and instrumented tests run through the example host
//   (packages/dovo_render/example/android, dovo_test_harness.gradle, ENG-09).

group = "com.vecvel.dovo.engine"
version = "1.1.0"

buildscript {
    val kotlinVersion = "2.3.20"
    repositories {
        google()
        mavenCentral()
    }

    dependencies {
        classpath("com.android.tools.build:gradle:9.0.1")
        classpath("org.jetbrains.kotlin:kotlin-gradle-plugin:$kotlinVersion")
    }
}

allprojects {
    repositories {
        google()
        mavenCentral()
    }
}

plugins {
    id("com.android.library")
}

/** Media3, pinned (ARCH §3.2, R1). */
val media3Version = "1.11.1"

android {
    namespace = "com.vecvel.dovo.engine"

    compileSdk = 36

    // Flutter's flutter.ndkVersion (also dovo_ai's and the AND-01 spike's) for the JNI shim; must be
    // installed, AGP never downloads it here.
    ndkVersion = "28.2.13676358"

    defaultConfig {
        minSdk = 24
        testInstrumentationRunner = "androidx.test.runner.AndroidJUnitRunner"
        externalNativeBuild {
            cmake {
                abiFilters += listOf("arm64-v8a", "armeabi-v7a", "x86_64")
                arguments += listOf(
                    "-DANDROID_STL=c++_static",
                    // The shim uses API 26+/29 NDK symbols (AHardwareBuffer_fromHardwareBuffer,
                    // eglGetNativeClientBufferANDROID, libnativewindow), so it is compiled for the
                    // render gate, not the library's minSdk 24. AND-16 calls System.loadLibrary
                    // only behind the API 29 render gate.
                    "-DANDROID_PLATFORM=android-29",
                    // 16 KB pages (default on NDK r28; explicit for r27 hosts).
                    "-DANDROID_SUPPORT_FLEXIBLE_PAGE_SIZES=ON",
                )
            }
        }
    }

    // AND-16 JNI shim (see the header).
    externalNativeBuild {
        cmake {
            path = file("src/main/cpp/CMakeLists.txt")
            // The Android SDK's CMake 3.22.1 (with its Ninja), as AND-01 and dovo_ai (V-A8).
            version = "3.22.1"
            // Keep AGP's CMake staging tree under build/ (the default .cxx/ is not gitignored).
            buildStagingDirectory = layout.buildDirectory.dir("cxx-staging").get().asFile
        }
    }

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    sourceSets {
        getByName("main") {
            java.srcDirs("src/main/kotlin")
        }
        getByName("test") {
            java.srcDirs("src/test/kotlin")
        }
        getByName("androidTest") {
            java.srcDirs("src/androidTest/kotlin")
        }
    }

    // Media fixtures packed into the androidTest APK (ENG-09 harness) stay uncompressed so tests can
    // open them with AssetFileDescriptor / MediaExtractor.
    androidResources {
        noCompress += listOf("mp4", "mov", "m4a", "mkv", "webm", "wav", "png", "jpg", "json", "dnproj", "cube", "vlut")
    }

    testOptions {
        // JVM tests compile against android.jar stubs; return defaults (Log, Build fields) instead
        // of throwing "Method ... not mocked". Pure-Kotlin logic stays testable without Robolectric.
        unitTests.isReturnDefaultValues = true
    }

    lint {
        lintConfig = file("lint.xml")
        abortOnError = true
        checkDependencies = false
    }
}

kotlin {
    compilerOptions {
        jvmTarget = org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_17
        // Kotlin-level opt-in markers (AND-01 §6.3). Media3's androidx markers are NOT covered by
        // this: they stay file-level androidx.annotation.OptIn, enforced by lint.xml.
        optIn.add("kotlin.RequiresOptIn")
    }
}

// Lint negative fixture (see the header). Only active with -PdovoLintNegativeFixture=true.
if (project.hasProperty("dovoLintNegativeFixture")) {
    val fixtureRoot = layout.buildDirectory.dir("generated/dovoLintNegativeFixture/kotlin").get().asFile
    // MissingOptIn (negative, must be flagged) and WithOptIn (positive control, must stay clean).
    for (name in listOf("MissingOptIn", "WithOptIn")) {
        val source = file("src/test/kotlin/com/vecvel/dovo/engine/render/lint/$name.kt.txt")
        val target = File(fixtureRoot, "com/vecvel/dovo/engine/render/lintfixture/$name.kt")
        target.parentFile.mkdirs()
        source.copyTo(target, overwrite = true)
    }
    android.sourceSets.getByName("main").java.srcDir(fixtureRoot)
    // The copy lives under build/, which lint treats as generated sources and skips by default.
    android.lint.checkGeneratedSources = true
}

// M-12 (lead-approved 2026-10-17): the androidTest lint tasks (lintAnalyzeDebugAndroidTest,
// generateDebugAndroidTestLintModel, and their other-variant twins) read the androidTest assets, which
// include the fixture tree the example host's ENG-09 harness generates (syncDovoTestFixtures).
// Without this ordering, `lintDebug` and `connectedDebugAndroidTest` in one Gradle invocation fail
// task validation. The task only exists when the harness is applied, so the dependency matches by
// name and is empty otherwise.
tasks.configureEach {
    if (name.contains("AndroidTest") && (name.startsWith("lint") || name.contains("LintModel"))) {
        dependsOn(tasks.matching { it.name == "syncDovoTestFixtures" })
    }
}

dependencies {
    // Media3 (ARCH §3.2, §13.3, §14.3, §15; AND-01 §6.3).
    implementation("androidx.media3:media3-common:$media3Version")
    implementation("androidx.media3:media3-exoplayer:$media3Version") // AND-16 slot players, AND-10
    implementation("androidx.media3:media3-effect:$media3Version") // AND-09 GL effects
    implementation("androidx.media3:media3-transformer:$media3Version") // AND-05/07/11
    implementation("androidx.media3:media3-muxer:$media3Version") // AND-07 reverse audio, AND-11
    implementation("androidx.media3:media3-inspector:$media3Version") // MediaExtractorCompat, MetadataRetriever (AND-02/04/07)
    implementation("androidx.media3:media3-inspector-frame:$media3Version") // FrameExtractor (AND-03/06/17)

    // V-N14: checked against AGP 9.0.1 + Kotlin 2.3.20 + compileSdk 36 (ENG-08 commit body).
    implementation("androidx.concurrent:concurrent-futures:1.2.0") // CallbackToFutureAdapter (Media3 ListenableFuture glue)
    implementation("androidx.activity:activity:1.10.1") // PickVisualMedia / OpenMultipleDocuments contracts (AND-14)
    implementation("androidx.core:core:1.13.1") // FileProvider, NotificationCompat, ServiceCompat, ContextCompat (AND-12/13/14)

    // JVM unit tests (src/test). org.json replaces the android.jar stubs (AND-08 plan decoding).
    testImplementation("junit:junit:4.13.2")
    testImplementation("org.json:json:20240303")

    // Instrumented tests (src/androidTest).
    androidTestImplementation("junit:junit:4.13.2")
    androidTestImplementation("androidx.test:core:1.6.1")
    androidTestImplementation("androidx.test:runner:1.6.2")
    androidTestImplementation("androidx.test:rules:1.6.1") // GrantPermissionRule (AND-13, AND-14)
    androidTestImplementation("androidx.test.ext:junit:1.2.1")
    androidTestImplementation("androidx.test.uiautomator:uiautomator:2.3.0") // AND-12 swipe-from-recents, AND-14 picker
}
