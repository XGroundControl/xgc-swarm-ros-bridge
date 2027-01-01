#include "zmq_wire.hpp"

#include <gtest/gtest.h>

#include <chrono>
#include <cstdint>
#include <cstring>
#include <limits>
#include <memory>
#include <string>
#include <thread>
#include <vector>

namespace {

using namespace swarm_ros_bridge::wire;

std::string get_last_endpoint(void* sock) {
  char buf[256] = {0};
  std::size_t sz = sizeof(buf);
  EXPECT_EQ(0, zmq_getsockopt(sock, ZMQ_LAST_ENDPOINT, buf, &sz));
  return std::string(buf);
}

}  // namespace

TEST(ZmqWireTest, BigEndianLengthRoundTrip) {
  const std::vector<std::size_t> cases = {0, 1, 42, 255, 256, 65535, 1048576, 0x0102030405060708ULL};
  for (std::size_t len : cases) {
    const uint64_t encoded = encode_length_be(len);
    EXPECT_EQ(len, decode_length_be(encoded));
  }
  const uint64_t encoded = encode_length_be(0x0102030405060708ULL);
  const uint8_t* raw = reinterpret_cast<const uint8_t*>(&encoded);
  const uint8_t expected[8] = {0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08};
  EXPECT_EQ(0, std::memcmp(raw, expected, 8));
}

TEST(ZmqWireTest, SendFramedMatchesLegacyZmqppWireBytes) {
  ZmqContext ctx;
  ZmqSocket tx(ctx, ZMQ_PAIR);
  ZmqSocket rx(ctx, ZMQ_PAIR);
  tx.bind("inproc://wire_raw_tx");
  rx.connect("inproc://wire_raw_tx");

  const std::vector<uint8_t> payload = {0xDE, 0xAD, 0xBE, 0xEF, 0x01, 0x02, 0x03};
  ASSERT_TRUE(send_framed(tx.get(), payload.data(), payload.size(), false));

  RawFrame raw;
  ASSERT_TRUE(recv_raw_multipart(rx.get(), raw, false));
  ASSERT_EQ(2U, raw.parts.size());
  ASSERT_EQ(8U, raw.parts[0].size());
  const uint8_t expected_hdr[8] = {0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x07};
  EXPECT_EQ(0, std::memcmp(raw.parts[0].data(), expected_hdr, 8));
  EXPECT_EQ(payload, raw.parts[1]);
}

TEST(ZmqWireTest, RecvFramedDecodesFocalZmqppWireBytes) {
  ZmqContext ctx;
  ZmqSocket tx(ctx, ZMQ_PAIR);
  ZmqSocket rx(ctx, ZMQ_PAIR);
  tx.bind("inproc://wire_raw_rx");
  rx.connect("inproc://wire_raw_rx");

  const std::vector<uint8_t> payload = {0x10, 0x20, 0x00, 0x30, 0xFF};
  const uint8_t zmqpp_hdr[8] = {0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x05};

  ASSERT_EQ(8, zmq_send(tx.get(), zmqpp_hdr, sizeof(zmqpp_hdr), ZMQ_SNDMORE));
  ASSERT_EQ(static_cast<int>(payload.size()),
            zmq_send(tx.get(), payload.data(), payload.size(), 0));

  std::unique_ptr<uint8_t[]> out_buf;
  std::size_t out_len = 0;
  ASSERT_TRUE(recv_framed(rx.get(), out_buf, out_len, false));
  ASSERT_EQ(payload.size(), out_len);
  EXPECT_EQ(0, std::memcmp(payload.data(), out_buf.get(), out_len));
}

TEST(ZmqWireTest, RoundTripEmptyPayload) {
  ZmqContext ctx;
  ZmqSocket tx(ctx, ZMQ_PAIR);
  ZmqSocket rx(ctx, ZMQ_PAIR);
  tx.bind("inproc://wire_empty");
  rx.connect("inproc://wire_empty");

  ASSERT_TRUE(send_framed(tx.get(), nullptr, 0, false));
  std::unique_ptr<uint8_t[]> out_buf;
  std::size_t out_len = 12345;
  ASSERT_TRUE(recv_framed(rx.get(), out_buf, out_len, false));
  EXPECT_EQ(0U, out_len);
}

TEST(ZmqWireTest, RoundTripPubSubTcpLoopback) {
  ZmqContext ctx;
  ZmqSocket pub(ctx, ZMQ_PUB);
  ZmqSocket sub(ctx, ZMQ_SUB);

  pub.bind("tcp://127.0.0.1:0");
  const std::string endpoint = get_last_endpoint(pub.get());
  sub.subscribe("");
  sub.connect(endpoint);
  sub.set_int_opt(ZMQ_RCVTIMEO, 100);

  std::vector<uint8_t> payload(65536);
  for (std::size_t idx = 0; idx < payload.size(); ++idx) {
    payload[idx] = static_cast<uint8_t>((idx * 131 + 17) & 0xFF);
  }

  std::unique_ptr<uint8_t[]> out_buf;
  std::size_t out_len = 0;
  bool received = false;
  for (int attempt = 0; attempt < 30 && !received; ++attempt) {
    ASSERT_TRUE(send_framed(pub.get(), payload.data(), payload.size(), false));
    received = recv_framed(sub.get(), out_buf, out_len, false);
    if (!received) {
      std::this_thread::sleep_for(std::chrono::milliseconds(20));
    }
  }
  ASSERT_TRUE(received);
  ASSERT_EQ(payload.size(), out_len);
  EXPECT_EQ(0, std::memcmp(payload.data(), out_buf.get(), out_len));
}

TEST(ZmqWireTest, StrictlyRejectsMalformedAndExtraFramesAndResynchronizes) {
  ZmqContext ctx;
  ZmqSocket tx(ctx, ZMQ_PAIR);
  ZmqSocket rx(ctx, ZMQ_PAIR);
  tx.bind("inproc://wire_malformed");
  rx.connect("inproc://wire_malformed");

  std::unique_ptr<uint8_t[]> out_buf;
  std::size_t out_len = 0;

  // 1. Single-frame message (missing payload frame).
  const uint8_t bad_single[8] = {0};
  ASSERT_EQ(8, zmq_send(tx.get(), bad_single, sizeof(bad_single), 0));
  EXPECT_FALSE(recv_framed(rx.get(), out_buf, out_len, false));

  // 2. Wrong header size (4 bytes instead of 8).
  const uint8_t bad_hdr[4] = {0, 0, 0, 2};
  const uint8_t body[2] = {0xAA, 0xBB};
  ASSERT_EQ(4, zmq_send(tx.get(), bad_hdr, sizeof(bad_hdr), ZMQ_SNDMORE));
  ASSERT_EQ(2, zmq_send(tx.get(), body, sizeof(body), 0));
  EXPECT_FALSE(recv_framed(rx.get(), out_buf, out_len, false));

  // 3. Length header disagrees with actual payload frame size.
  const uint64_t wrong_len = encode_length_be(99);
  ASSERT_EQ(8, zmq_send(tx.get(), &wrong_len, sizeof(wrong_len), ZMQ_SNDMORE));
  ASSERT_EQ(2, zmq_send(tx.get(), body, sizeof(body), 0));
  EXPECT_FALSE(recv_framed(rx.get(), out_buf, out_len, false));

  // 4. Three-part multipart frame MUST be rejected (strict 2-part invariant).
  const uint64_t len2 = encode_length_be(2);
  ASSERT_EQ(8, zmq_send(tx.get(), &len2, sizeof(len2), ZMQ_SNDMORE));
  ASSERT_EQ(2, zmq_send(tx.get(), body, sizeof(body), ZMQ_SNDMORE));
  ASSERT_EQ(2, zmq_send(tx.get(), body, sizeof(body), 0));
  EXPECT_FALSE(recv_framed(rx.get(), out_buf, out_len, false));

  // 5. Declared length > UINT32_MAX MUST be rejected.
  const uint64_t huge_len = encode_length_be(static_cast<std::size_t>(std::numeric_limits<uint32_t>::max()) + 1ULL);
  ASSERT_EQ(8, zmq_send(tx.get(), &huge_len, sizeof(huge_len), ZMQ_SNDMORE));
  ASSERT_EQ(2, zmq_send(tx.get(), body, sizeof(body), 0));
  EXPECT_FALSE(recv_framed(rx.get(), out_buf, out_len, false));

  // 6. Subsequent valid message still decodes cleanly.
  const std::vector<uint8_t> good = {0xCA, 0xFE, 0xBA, 0xBE};
  ASSERT_TRUE(send_framed(tx.get(), good.data(), good.size(), false));
  ASSERT_TRUE(recv_framed(rx.get(), out_buf, out_len, false));
  ASSERT_EQ(good.size(), out_len);
  EXPECT_EQ(0, std::memcmp(good.data(), out_buf.get(), out_len));
}

int main(int argc, char** argv) {
  ::testing::InitGoogleTest(&argc, argv);
  return RUN_ALL_TESTS();
}
