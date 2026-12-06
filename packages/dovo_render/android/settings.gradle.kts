rootProject.name = "dovo_render"

// Dovo's media engine, the library this plugin depends on.
include(":dovo_engine")
project(":dovo_engine").projectDir = file("../../dovo_engine/android")
