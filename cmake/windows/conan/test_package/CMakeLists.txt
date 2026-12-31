cmake_minimum_required(VERSION 3.19)
project(couchbase_conan_test_package LANGUAGES CXX)

find_package(couchbase_cxx_client CONFIG REQUIRED)

add_executable(consumer_smoke src/main.cxx)
target_compile_features(consumer_smoke PRIVATE cxx_std_17)
if(MSVC)
  target_compile_options(consumer_smoke PRIVATE /W4 /WX)
endif()
target_link_libraries(consumer_smoke PRIVATE couchbase_cxx_client::couchbase_cxx_client)
