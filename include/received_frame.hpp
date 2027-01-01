#pragma once

#include <cstdint>
#include <cstring>
#include <limits>
#include <memory>
#include <stdexcept>
#include <string>

#include <ros/serialization.h>
#include "zmq_wire.hpp"

namespace swarm_ros_bridge {

// Keep the existing two-part wire format and 64-bit big-endian metadata width.
// Validate the complete multipart envelope before allocating or copying payload.
template <typename Consumer>
bool consumeReceivedFrame(const wire::RawFrame& frame, Consumer consume, std::string& error) {
  error.clear();
  try {
    if (frame.parts.size() != 2 || frame.parts[0].size() != sizeof(uint64_t)) {
      error = "expected an 8-byte big-endian length field and one payload part";
      return false;
    }
    const uint64_t data_len_u64 = wire::decode_length_be_u64(frame.parts[0].data());
    if (data_len_u64 != frame.parts[1].size() ||
        data_len_u64 > std::numeric_limits<uint32_t>::max()) {
      error = "declared payload length does not match the ROS-sized payload";
      return false;
    }
    const std::size_t data_len = static_cast<std::size_t>(data_len_u64);
    std::unique_ptr<uint8_t[]> buffer(new uint8_t[data_len]);
    if (data_len != 0) {
      std::memcpy(buffer.get(), frame.parts[1].data(), data_len);
    }
    consume(buffer.get(), static_cast<uint32_t>(data_len));
    return true;
  } catch (const std::exception& exception) {
    error = exception.what();
    return false;
  }
}

// Do not publish partial messages or silently accept trailing serialized bytes.
template <typename T>
T deserializeExact(uint8_t* buffer, uint32_t length) {
  T value;
  ros::serialization::IStream stream(buffer, length);
  ros::serialization::deserialize(stream, value);
  if (stream.getLength() != 0) {
    throw std::runtime_error("trailing bytes in serialized ROS message");
  }
  return value;
}

}  // namespace swarm_ros_bridge
