// Android build of the dovo_render plugin (ARCH §3.2, §4.4, §12.6; ENGINE_TODO §7.2 step 7): the
// Flutter host of Dovo's media engine. It holds only the plugin class, the Pigeon glue and host APIs
// (src/main/kotlin/com/vecvel/dovo/render/: pigeon/ and glue/, including the message conversions
// and Flutter's texture registry and activity binding). The engine itself (render code, shaders,
// resources, manifest, JNI shim, Media3) is the library module `:dovo_media_engine`
// (packages/dovo_media_engine/android), which every including build declares next to this module
// (settings.gradle.kts). minSdk stays 24, the app's floor (ARCH §3.2, D-29).
//
// JVM tests run through the example host (packages/dovo_render/example/android, ENG-09):
//   ./gradlew :dovo_render:testDebugUnitTest

group = "com.vecvel.dovo.render"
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

android {
    namespace = "com.vecvel.dovo.render"

    compileSdk = 36

    defaultConfig {
        minSdk = 24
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
    }

    testOptions {
        // JVM tests compile against android.jar stubs; return defaults (Log, Build fields) instead
        // of throwing "Method ... not mocked".
        unitTests.isReturnDefaultValues = true
    }

    lint {
        abortOnError = true
        checkDependencies = false
    }
}

kotlin {
    compilerOptions {
        jvmTarget = org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_17
        optIn.add("kotlin.RequiresOptIn")
    }
}

dependencies {
    implementation(project(":dovo_media_engine"))

    // JVM unit tests (src/test). org.json replaces the android.jar stubs for the engine code the
    // glue tests run (export records, plan decoding).
    testImplementation("junit:junit:4.13.2")
    testImplementation("org.json:json:20240303")
}
