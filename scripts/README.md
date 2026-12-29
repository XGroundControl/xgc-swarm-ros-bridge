# Latency example

Set `neighbor` in `config/latency_test.yaml` to the peer address on each
machine. Use loopback for a single-machine test. Run each command in a
separate ROS terminal with the same master.

```sh
roslaunch swarm_ros_bridge latency_test.launch
rosrun swarm_ros_bridge talker.py
rosrun swarm_ros_bridge listener.py
```

The talker publishes timestamps on `/chatter`. The listener reads
`/chatter_recv`. Synchronize the host clocks before comparing times
across machines.
