// OWNER: ENG-09
//
// Root build of the editor engine example host. Besides the Flutter template it applies the
// native test harness (dovo_test_harness.gradle) to the plugin module `:dovo_render`, so
// the plugin's JVM tests (src/test) and instrumented tests (src/androidTest) run from here:
//
//   ./gradlew :dovo_render:testDebugUnitTest               (scripts/ci/editor/android_unit.sh)
//   ./gradlew :dovo_render:connectedDebugAndroidTest       (scripts/ci/editor/android_emulator.sh)

allprojects {
    repositories {
        google()
        mavenCentral()
    }
}

val newBuildDir: Directory =
    rootProject.layout.buildDirectory
        .dir("../../build")
        .get()
rootProject.layout.buildDirectory.value(newBuildDir)

subprojects {
    val newSubprojectBuildDir: Directory = newBuildDir.dir(project.name)
    project.layout.buildDirectory.value(newSubprojectBuildDir)
}
subprojects {
    project.evaluationDependsOn(":app")
}
subprojects {
    if (name == "dovo_render") {
        pluginManager.withPlugin("com.android.library") {
            apply(from = rootProject.file("dovo_test_harness.gradle"))
        }
    }
}

tasks.register<Delete>("clean") {
    delete(rootProject.layout.buildDirectory)
}
