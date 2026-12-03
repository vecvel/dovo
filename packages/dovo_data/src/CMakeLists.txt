cmake_minimum_required(VERSION 3.14)
project(dovo_sqlite C)

add_library(dovo_sqlite SHARED
  "${CMAKE_CURRENT_LIST_DIR}/sqlite3.c"
)

target_include_directories(dovo_sqlite PUBLIC
  "${CMAKE_CURRENT_LIST_DIR}"
)

target_compile_definitions(dovo_sqlite PRIVATE
  SQLITE_ENABLE_FTS5
  SQLITE_ENABLE_FTS3
  SQLITE_ENABLE_FTS3_PARENTHESIS
  SQLITE_ENABLE_RTREE
  SQLITE_THREADSAFE=1
  SQLITE_DQS=0
  SQLITE_DEFAULT_MEMSTATUS=0
  NDEBUG
)

target_compile_options(dovo_sqlite PRIVATE
  -O3
  -fvisibility=default
  -ffunction-sections
  -fdata-sections
)

target_link_options(dovo_sqlite PRIVATE
  -Wl,-z,max-page-size=16384
  -Wl,--gc-sections
)
