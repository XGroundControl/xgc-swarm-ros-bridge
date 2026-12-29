# Swarm ROS Bridge

`bridge_node` forwards selected ROS 1 topics over ZeroMQ. Supported message
types are `sensor_msgs/Imu`, `geometry_msgs/Twist`, `std_msgs/String`,
`std_msgs/Float32` and `std_msgs/UInt32`.

## Install and inspect

Use ROS Melodic on Ubuntu 18.04 or ROS Noetic on Ubuntu 20.04.

```sh
sudo apt install "ros-${ROS_DISTRO}-swarm-ros-bridge"
rospack find swarm_ros_bridge
roslaunch --files swarm_ros_bridge test.launch
```

The example in `config/ros_topics.yaml` receives from the local machine.
Configure peer addresses, topic types and ports for your own network.
See [the latency example](scripts/README.md).

## Build

Run `.xgc2/scripts/build_debs_in_docker.sh --ros-distro noetic` with an
empty output directory. Use `melodic` to build for Ubuntu 18.04.

See [NOTICE](NOTICE) for attribution and licensing.
