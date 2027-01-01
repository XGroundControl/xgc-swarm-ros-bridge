#include "received_frame.hpp"

#include <geometry_msgs/Twist.h>
#include <sensor_msgs/Imu.h>
#include <std_msgs/Float32.h>
#include <std_msgs/String.h>
#include <std_msgs/UInt32.h>

#include <cstring>
#include <iostream>
#include <limits>
#include <vector>

namespace {

using swarm_ros_bridge::wire::RawFrame;
using swarm_ros_bridge::wire::encode_length_be;

void require(bool condition, const char* message) {
  if (!condition) {
    throw std::runtime_error(message);
  }
}

std::vector<uint8_t> be64_bytes(std::size_t value) {
  const uint64_t net = encode_length_be(value);
  std::vector<uint8_t> out(sizeof(net));
  std::memcpy(out.data(), &net, sizeof(net));
  return out;
}

RawFrame frame(std::size_t declared, const std::vector<uint8_t>& payload) {
  RawFrame result;
  result.parts.push_back(be64_bytes(declared));
  result.parts.push_back(payload);
  return result;
}

template <typename T>
std::vector<uint8_t> serialize(const T& message) {
  std::vector<uint8_t> bytes(ros::serialization::serializationLength(message));
  ros::serialization::OStream stream(bytes.data(), static_cast<uint32_t>(bytes.size()));
  ros::serialization::serialize(stream, message);
  return bytes;
}

void reject(const RawFrame& message, const char* name) {
  bool published = false;
  std::string error;
  const bool accepted = swarm_ros_bridge::consumeReceivedFrame(
      message, [&published](uint8_t* bytes, uint32_t length) {
        (void)swarm_ros_bridge::deserializeExact<std_msgs::String>(bytes, length);
        published = true;
      }, error);
  require(!accepted && !published && !error.empty(), name);
  std::cout << "PASS " << name << '\n';
}

template <typename T>
void roundTrip(const T& input, const char* name) {
  const auto payload = serialize(input);
  const auto message = frame(payload.size(), payload);
  std::string error;
  unsigned published = 0;
  require(swarm_ros_bridge::consumeReceivedFrame(
      message, [&payload, &published](uint8_t* bytes, uint32_t length) {
        const auto output = swarm_ros_bridge::deserializeExact<T>(bytes, length);
        require(serialize(output) == payload, "roundtrip bytes changed");
        ++published;
      }, error), name);
  require(published == 1 && error.empty(), "valid message did not publish exactly once");
  std::cout << "PASS " << name << '\n';
}

}  // namespace

int main() {
  try {
    RawFrame none;
    reject(none, "no parts");
    RawFrame missing;
    missing.parts.push_back(be64_bytes(4));
    reject(missing, "missing payload");
    auto extra = frame(4, {0, 0, 0, 0});
    extra.parts.push_back(be64_bytes(0));
    reject(extra, "extra part");
    RawFrame narrow;
    narrow.parts.push_back({4});
    narrow.parts.push_back({0, 0, 0, 0});
    reject(narrow, "wrong metadata width");
    auto oversized = frame(std::numeric_limits<std::size_t>::max(), {0});
    reject(oversized, "oversized declaration");
    auto shorter = frame(3, {0, 0, 0, 0});
    reject(shorter, "declaration shorter than payload");
    auto longer = frame(5, {0, 0, 0, 0});
    reject(longer, "declaration longer than payload");
    auto empty = frame(0, {});
    reject(empty, "empty ROS string payload");
    auto truncated = frame(4, {100, 0, 0, 0});
    reject(truncated, "truncated ROS string");
    auto trailing = frame(5, {0, 0, 0, 0, 99});
    reject(trailing, "trailing ROS bytes");

    // A bad message must not escape as an exception or prevent the next dispatch.
    std_msgs::String text;
    text.data = "valid-after-malformed";
    roundTrip(text, "String after rejected frames");
    text.data.clear();
    roundTrip(text, "empty String");
    std_msgs::Float32 scalar;
    scalar.data = 1.25f;
    roundTrip(scalar, "Float32");
    std_msgs::UInt32 counter;
    counter.data = 0xfedcba98u;
    roundTrip(counter, "UInt32");
    geometry_msgs::Twist twist;
    twist.linear.x = 0.25;
    twist.angular.z = -0.5;
    roundTrip(twist, "Twist");
    sensor_msgs::Imu imu;
    imu.orientation.w = 1.0;
    imu.linear_acceleration.z = 9.8066;
    roundTrip(imu, "Imu");
    return 0;
  } catch (const std::exception& error) {
    std::cerr << "FAIL: " << error.what() << '\n';
    return 1;
  }
}
