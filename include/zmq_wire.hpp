/**
 * @file zmq_wire.hpp
 * @brief Direct libzmq3-dev (ZeroMQ C API) transport and 64-bit big-endian
 *        2-frame wire codec compatible with legacy libzmqpp4 bridge_node.
 *
 * Wire format (identical on amd64 and arm64 across Bionic/Focal/Noble):
 *   Frame 0: 8-byte big-endian uint64_t payload length (ZMQ_SNDMORE)
 *   Frame 1: raw ROS ros::serialization::OStream payload bytes
 *
 * @license BSD 3-Clause License
 * @copyright (c) 2023, Peixuan Shu
 */

#ifndef SWARM_ROS_BRIDGE_ZMQ_WIRE_HPP
#define SWARM_ROS_BRIDGE_ZMQ_WIRE_HPP

#include <zmq.h>

#include <cerrno>
#include <cstddef>
#include <cstdint>
#include <cstring>
#include <limits>
#include <memory>
#include <stdexcept>
#include <string>
#include <vector>

namespace swarm_ros_bridge {
namespace wire {

struct RawFrame {
  std::vector<std::vector<uint8_t>> parts;

  bool empty() const { return parts.empty(); }
  std::size_t part_count() const { return parts.size(); }
  void clear() { parts.clear(); }
};

inline uint64_t encode_length_be(std::size_t len) {
  const uint64_t v = static_cast<uint64_t>(len);
  uint8_t b[8] = {
      static_cast<uint8_t>((v >> 56) & 0xFFu),
      static_cast<uint8_t>((v >> 48) & 0xFFu),
      static_cast<uint8_t>((v >> 40) & 0xFFu),
      static_cast<uint8_t>((v >> 32) & 0xFFu),
      static_cast<uint8_t>((v >> 24) & 0xFFu),
      static_cast<uint8_t>((v >> 16) & 0xFFu),
      static_cast<uint8_t>((v >> 8) & 0xFFu),
      static_cast<uint8_t>(v & 0xFFu),
  };
  uint64_t out = 0;
  std::memcpy(&out, b, sizeof(out));
  return out;
}

inline uint64_t decode_length_be_u64(const uint8_t* bytes) {
  return (static_cast<uint64_t>(bytes[0]) << 56) |
         (static_cast<uint64_t>(bytes[1]) << 48) |
         (static_cast<uint64_t>(bytes[2]) << 40) |
         (static_cast<uint64_t>(bytes[3]) << 32) |
         (static_cast<uint64_t>(bytes[4]) << 24) |
         (static_cast<uint64_t>(bytes[5]) << 16) |
         (static_cast<uint64_t>(bytes[6]) << 8) |
         static_cast<uint64_t>(bytes[7]);
}

inline std::size_t decode_length_be(uint64_t net_len) {
  uint8_t b[8];
  std::memcpy(b, &net_len, sizeof(b));
  return static_cast<std::size_t>(decode_length_be_u64(b));
}

inline void drain_more_frames(void* socket, int flags) {
  int more = 0;
  std::size_t more_size = sizeof(more);
  while (zmq_getsockopt(socket, ZMQ_RCVMORE, &more, &more_size) == 0 && more != 0) {
    zmq_msg_t discard;
    if (zmq_msg_init(&discard) != 0) {
      break;
    }
    int rc = -1;
    do {
      rc = zmq_msg_recv(&discard, socket, flags);
    } while (rc < 0 && errno == EINTR && ((flags & ZMQ_DONTWAIT) == 0));
    zmq_msg_close(&discard);
    if (rc < 0) {
      break;
    }
    more_size = sizeof(more);
  }
}

inline bool send_framed(void* socket, const uint8_t* data, std::size_t data_len,
                        bool dont_block = false) {
  if (socket == nullptr || (data_len > 0 && data == nullptr)) {
    return false;
  }

  const int base_flags = dont_block ? ZMQ_DONTWAIT : 0;
  const uint64_t net_len = encode_length_be(data_len);

  zmq_msg_t len_msg;
  if (zmq_msg_init_size(&len_msg, sizeof(net_len)) != 0) {
    return false;
  }
  std::memcpy(zmq_msg_data(&len_msg), &net_len, sizeof(net_len));

  int rc = -1;
  do {
    rc = zmq_msg_send(&len_msg, socket, base_flags | ZMQ_SNDMORE);
  } while (rc < 0 && errno == EINTR && !dont_block);
  if (rc < 0) {
    zmq_msg_close(&len_msg);
    return false;
  }

  zmq_msg_t payload_msg;
  if (zmq_msg_init_size(&payload_msg, data_len) != 0) {
    return false;
  }
  if (data_len > 0) {
    std::memcpy(zmq_msg_data(&payload_msg), data, data_len);
  }

  do {
    rc = zmq_msg_send(&payload_msg, socket, base_flags);
  } while (rc < 0 && errno == EINTR && !dont_block);
  if (rc < 0) {
    zmq_msg_close(&payload_msg);
    return false;
  }

  return true;
}

inline bool recv_raw_multipart(void* socket, RawFrame& out, bool dont_block = false) {
  out.clear();
  if (socket == nullptr) {
    return false;
  }

  const int flags = dont_block ? ZMQ_DONTWAIT : 0;
  for (;;) {
    zmq_msg_t part;
    if (zmq_msg_init(&part) != 0) {
      out.clear();
      return false;
    }
    int rc = -1;
    do {
      rc = zmq_msg_recv(&part, socket, out.parts.empty() ? flags : 0);
    } while (rc < 0 && errno == EINTR && (!dont_block || !out.parts.empty()));
    if (rc < 0) {
      zmq_msg_close(&part);
      out.clear();
      return false;
    }
    const std::size_t sz = zmq_msg_size(&part);
    const uint8_t* ptr = static_cast<const uint8_t*>(zmq_msg_data(&part));
    std::vector<uint8_t> bytes(sz);
    if (sz > 0) {
      std::memcpy(bytes.data(), ptr, sz);
    }
    const bool more = (zmq_msg_more(&part) != 0);
    zmq_msg_close(&part);
    out.parts.emplace_back(std::move(bytes));
    if (!more) {
      return true;
    }
  }
}

// Strict 2-part framed receive: rejects missing parts, >2 extra parts,
// wrong length header width, length mismatch, or > UINT32_MAX ROS payload.
inline bool recv_framed(void* socket, std::unique_ptr<uint8_t[]>& out_buffer,
                        std::size_t& out_len, bool dont_block = false) {
  out_buffer.reset();
  out_len = 0;

  RawFrame raw;
  if (!recv_raw_multipart(socket, raw, dont_block)) {
    return false;
  }

  if (raw.parts.size() != 2 || raw.parts[0].size() != sizeof(uint64_t)) {
    return false;
  }

  const uint64_t expected_len_u64 = decode_length_be_u64(raw.parts[0].data());
  if (expected_len_u64 > std::numeric_limits<uint32_t>::max() ||
      expected_len_u64 != raw.parts[1].size()) {
    return false;
  }

  const std::size_t expected_len = static_cast<std::size_t>(expected_len_u64);
  std::unique_ptr<uint8_t[]> buf(new uint8_t[expected_len]);
  if (expected_len > 0) {
    std::memcpy(buf.get(), raw.parts[1].data(), expected_len);
  }
  out_buffer = std::move(buf);
  out_len = expected_len;
  return true;
}

// Non-blocking drain of a 2-part libzmq monitor message on a ZMQ_PAIR socket:
// Frame 0: uint16_t event + int32_t value (6 bytes, host byte order)
// Frame 1: endpoint address string (must always be drained)
inline bool recv_monitor_event(void* monitor_socket, uint16_t& event_id,
                               int32_t& event_value) {
  event_id = 0;
  event_value = 0;
  if (monitor_socket == nullptr) {
    return false;
  }
  zmq_msg_t frame0;
  if (zmq_msg_init(&frame0) != 0) {
    return false;
  }
  const int rc = zmq_msg_recv(&frame0, monitor_socket, ZMQ_DONTWAIT);
  if (rc < 0) {
    zmq_msg_close(&frame0);
    return false;
  }
  const bool more = (zmq_msg_more(&frame0) != 0);
  bool ok = false;
  if (zmq_msg_size(&frame0) >= sizeof(uint16_t) + sizeof(int32_t)) {
    const uint8_t* raw = static_cast<const uint8_t*>(zmq_msg_data(&frame0));
    std::memcpy(&event_id, raw, sizeof(uint16_t));
    std::memcpy(&event_value, raw + sizeof(uint16_t), sizeof(int32_t));
    ok = true;
  }
  zmq_msg_close(&frame0);
  if (more) {
    drain_more_frames(monitor_socket, 0);
  }
  return ok;
}

class ZmqContext {
 public:
  ZmqContext() : ctx_(zmq_ctx_new()) {
    if (ctx_ == nullptr) {
      throw std::runtime_error(std::string("zmq_ctx_new failed: ") + zmq_strerror(errno));
    }
  }

  ~ZmqContext() {
    if (ctx_ != nullptr) {
      zmq_ctx_term(ctx_);
      ctx_ = nullptr;
    }
  }

  ZmqContext(const ZmqContext&) = delete;
  ZmqContext& operator=(const ZmqContext&) = delete;

  void shutdown() {
    if (ctx_ != nullptr) {
      zmq_ctx_shutdown(ctx_);
    }
  }

  void* get() const { return ctx_; }

 private:
  void* ctx_;
};

class ZmqSocket {
 public:
  ZmqSocket(ZmqContext& ctx, int type) : sock_(zmq_socket(ctx.get(), type)) {
    if (sock_ == nullptr) {
      throw std::runtime_error(std::string("zmq_socket failed: ") + zmq_strerror(errno));
    }
    set_int_opt(ZMQ_LINGER, 0);
  }

  ~ZmqSocket() { close(); }

  ZmqSocket(const ZmqSocket&) = delete;
  ZmqSocket& operator=(const ZmqSocket&) = delete;

  void set_int_opt(int option, int value) {
    if (zmq_setsockopt(sock_, option, &value, sizeof(value)) != 0) {
      throw std::runtime_error(std::string("zmq_setsockopt failed: ") + zmq_strerror(errno));
    }
  }

  void bind(const std::string& endpoint) {
    if (zmq_bind(sock_, endpoint.c_str()) != 0) {
      throw std::runtime_error("zmq_bind(" + endpoint + ") failed: " + zmq_strerror(errno));
    }
  }

  void connect(const std::string& endpoint) {
    if (zmq_connect(sock_, endpoint.c_str()) != 0) {
      throw std::runtime_error("zmq_connect(" + endpoint + ") failed: " + zmq_strerror(errno));
    }
  }

  void subscribe(const std::string& prefix) {
    if (zmq_setsockopt(sock_, ZMQ_SUBSCRIBE, prefix.data(), prefix.size()) != 0) {
      throw std::runtime_error(std::string("zmq_setsockopt(ZMQ_SUBSCRIBE) failed: ") +
                               zmq_strerror(errno));
    }
  }

  void monitor(const std::string& endpoint, int events) {
    if (zmq_socket_monitor(sock_, endpoint.c_str(), events) != 0) {
      throw std::runtime_error("zmq_socket_monitor(" + endpoint + ") failed: " +
                               zmq_strerror(errno));
    }
    monitored_ = true;
  }

  void close() {
    if (sock_ != nullptr) {
      if (monitored_) {
        zmq_socket_monitor(sock_, nullptr, 0);
        monitored_ = false;
      }
      zmq_close(sock_);
      sock_ = nullptr;
    }
  }

  void* get() const { return sock_; }

 private:
  void* sock_;
  bool monitored_ = false;
};

}  // namespace wire
}  // namespace swarm_ros_bridge

#endif  // SWARM_ROS_BRIDGE_ZMQ_WIRE_HPP
