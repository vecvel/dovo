rootProject.name = "dovo_render"

// Dovo's media engine, the library this plugin depends on.
include(":dovo_media_engine")
project(":dovo_media_engine").projectDir = file("../../dovo_media_engine/android")
