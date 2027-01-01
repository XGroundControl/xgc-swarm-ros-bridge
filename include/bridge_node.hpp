/**
 * @file bridge_node.hpp
 * @author Peixuan Shu (shupeixuan@qq.com)
 * @brief Header file of bridge_node.cpp
 *
 * Note: This program uses libzmq (ZeroMQ C API, libzmq3-dev) with explicit
 *  2-frame 64-bit big-endian length + payload framing wire-compatible with
 *  legacy libzmqpp4 deployments.
 *
 * @version 1.2
 * @date 2023-01-01
 *
 * @license BSD 3-Clause License
 * @copyright (c) 2023, Peixuan Shu
 * All rights reserved.
 */

#ifndef __BRIDGE_NODE__
#define __BRIDGE_NODE__
#include <ros/ros.h>
#include <atomic>
#include <stdio.h>
#include <stdlib.h>
#include <thread>
#include <iostream>
#include <unistd.h>
#include <memory>
#include <string>
#include <vector>
#include "zmq_wire.hpp"
#include "ros_sub_pub.hpp"

struct TopicInfo
{
  std::string name;
  std::string type;
  double max_freq;
  std::string ip;
  int port;
};

//********************* Parse configuration file **************************
std::string ns; // namespace of this node
XmlRpc::XmlRpcValue ip_xml;
std::map<std::string, std::string> ip_map; // map of host name and IP
XmlRpc::XmlRpcValue send_topics_xml;
XmlRpc::XmlRpcValue recv_topics_xml;
int len_send; // length of send topics
int len_recv; // length of receive topics

std::vector<TopicInfo> sendTopics; // send topics info struct vector
std::vector<TopicInfo> recvTopics; // receive topics info struct vector

// ********************* zmq socket initialize ***************************
swarm_ros_bridge::wire::ZmqContext context;
std::vector<std::unique_ptr<swarm_ros_bridge::wire::ZmqSocket>> senders; // index senders

// ******************* ROS subscribe and publish *************************
std::vector<ros::Subscriber> topic_subs;
std::vector<ros::Publisher> topic_pubs;

// ******************* send frequency control ***************************
std::vector<ros::Time> sub_t_last;
std::vector<int> send_num;
bool send_freq_control(int i);

// One event watcher owns all receiving sockets and reconnects.
std::vector<std::unique_ptr<std::atomic<unsigned>>> recv_subscribers;
std::atomic<bool> recv_running{true};
std::atomic<bool> bridge_failed{false};
int recv_wakeup = -1;
void recv_func();

// ***************** stop send/receive ******************************
void stop_send(int i);

#endif
