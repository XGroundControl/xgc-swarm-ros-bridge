cmake_minimum_required(VERSION 3.0.2)
project(swarm_ros_bridge)

if(NOT CMAKE_CXX_STANDARD)
  if(CMAKE_CXX_COMPILER_ID MATCHES "GNU|Clang" AND CMAKE_CXX_COMPILER_VERSION VERSION_GREATER_EQUAL 9.0)
    set(CMAKE_CXX_STANDARD 17)
  else()
    set(CMAKE_CXX_STANDARD 14)
  endif()
endif()
set(CMAKE_CXX_STANDARD_REQUIRED ON)

find_package(PkgConfig REQUIRED)
pkg_check_modules(ZMQ REQUIRED libzmq)

find_package(catkin REQUIRED COMPONENTS
  roscpp
  std_msgs
  geometry_msgs
  sensor_msgs
)

# This process does not install a C++ SDK. Only the node consumes the local headers.
catkin_package()

include_directories(
  include
  ${catkin_INCLUDE_DIRS}
  ${ZMQ_INCLUDE_DIRS}
)

add_executable(bridge_node src/bridge_node.cpp)

target_link_libraries(bridge_node
  ${catkin_LIBRARIES}
  ${ZMQ_LIBRARIES}
)

if(CATKIN_ENABLE_TESTING)
  catkin_add_gtest(test_zmq_wire test/test_zmq_wire.cpp)
  if(TARGET test_zmq_wire)
    target_link_libraries(test_zmq_wire ${ZMQ_LIBRARIES} pthread)
  endif()

  # The start-order and outage tests use a real ZeroMQ peer from Python.
  execute_process(COMMAND ${PYTHON_EXECUTABLE} -c "import zmq" RESULT_VARIABLE BRIDGE_PYTHON_ZMQ_RESULT
    OUTPUT_QUIET ERROR_QUIET)
  if(NOT BRIDGE_PYTHON_ZMQ_RESULT EQUAL 0)
    message(WARNING "python3-zmq is not installed: the bridge start-order and outage tests are NOT registered")
  else()
    add_test(NAME bridge_start_order
      COMMAND ${PYTHON_EXECUTABLE} ${CMAKE_CURRENT_SOURCE_DIR}/test/bridge_start_order_test.py $<TARGET_FILE:bridge_node>)
    add_test(NAME bridge_peer_down_long
      COMMAND ${PYTHON_EXECUTABLE} ${CMAKE_CURRENT_SOURCE_DIR}/test/bridge_start_order_test.py $<TARGET_FILE:bridge_node> --long)
    add_test(NAME bridge_master_down_long
      COMMAND ${PYTHON_EXECUTABLE} ${CMAKE_CURRENT_SOURCE_DIR}/test/bridge_start_order_test.py $<TARGET_FILE:bridge_node> --master-down-long)
    add_test(NAME bridge_master_wait_stop
      COMMAND ${PYTHON_EXECUTABLE} ${CMAKE_CURRENT_SOURCE_DIR}/test/bridge_start_order_test.py $<TARGET_FILE:bridge_node> --master-wait-stop)
    set_tests_properties(bridge_start_order PROPERTIES TIMEOUT 75)
    set_tests_properties(bridge_peer_down_long PROPERTIES TIMEOUT 160 LABELS long)
    set_tests_properties(bridge_master_down_long PROPERTIES TIMEOUT 160 LABELS long)
    set_tests_properties(bridge_master_wait_stop PROPERTIES TIMEOUT 15)
  endif()

  if(CMAKE_CXX_COMPILER_ID MATCHES "GNU|Clang")
    add_executable(bridge_node_asan_test src/bridge_node.cpp)
    target_compile_options(bridge_node_asan_test PRIVATE -fsanitize=address -fno-omit-frame-pointer)
    set_target_properties(bridge_node_asan_test PROPERTIES LINK_FLAGS "-fsanitize=address")
    target_link_libraries(bridge_node_asan_test
      ${catkin_LIBRARIES}
      ${ZMQ_LIBRARIES}
    )

    add_executable(bridge_received_frame_test test/received_frame_test.cpp)
    target_compile_options(bridge_received_frame_test PRIVATE -fsanitize=address -fno-omit-frame-pointer)
    if(CMAKE_CXX_COMPILER_ID STREQUAL "GNU" AND CMAKE_CXX_COMPILER_VERSION VERSION_LESS 11.0)
      # Avoid Linux 6.x high-entropy mmap_rnd_bits=32 shadow-memory collision in GCC 9 libasan5 on PIE binaries.
      target_compile_options(bridge_node_asan_test PRIVATE -fno-pie)
      set_target_properties(bridge_node_asan_test PROPERTIES LINK_FLAGS "-fsanitize=address -no-pie")
      target_compile_options(bridge_received_frame_test PRIVATE -fno-pie)
      set_target_properties(bridge_received_frame_test PROPERTIES LINK_FLAGS "-fsanitize=address -no-pie")
    else()
      set_target_properties(bridge_received_frame_test PROPERTIES LINK_FLAGS "-fsanitize=address")
    endif()
    target_link_libraries(bridge_received_frame_test ${catkin_LIBRARIES} ${ZMQ_LIBRARIES})
    add_test(NAME bridge_received_frame_asan COMMAND bridge_received_frame_test)
    set_tests_properties(bridge_received_frame_asan PROPERTIES
      TIMEOUT 15
      ENVIRONMENT "ASAN_OPTIONS=detect_leaks=0:abort_on_error=1"
    )

    add_test(
      NAME bridge_lifecycle_asan
      COMMAND ${PYTHON_EXECUTABLE} ${CMAKE_CURRENT_SOURCE_DIR}/test/bridge_lifecycle_test.py $<TARGET_FILE:bridge_node_asan_test>
    )
    set_tests_properties(bridge_lifecycle_asan PROPERTIES
      TIMEOUT 45
      ENVIRONMENT "ASAN_OPTIONS=detect_leaks=0:abort_on_error=1"
    )
  endif()
endif()

install(TARGETS bridge_node
  ARCHIVE DESTINATION ${CATKIN_PACKAGE_LIB_DESTINATION}
  LIBRARY DESTINATION ${CATKIN_PACKAGE_LIB_DESTINATION}
  RUNTIME DESTINATION ${CATKIN_PACKAGE_BIN_DESTINATION}
)

catkin_install_python(PROGRAMS
  scripts/listener.py
  scripts/talker.py
  DESTINATION ${CATKIN_PACKAGE_BIN_DESTINATION}
)

install(DIRECTORY config launch
  DESTINATION ${CATKIN_PACKAGE_SHARE_DESTINATION}
)
