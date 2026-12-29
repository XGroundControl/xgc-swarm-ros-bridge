#!/usr/bin/env bash
# shellcheck disable=SC1090
set -euo pipefail

ROS_DISTRO="${ROS_DISTRO:-melodic}"
PREFIX="/opt/ros/${ROS_DISTRO}"
PACKAGE="ros-${ROS_DISTRO}-swarm-ros-bridge"
ROS_PACKAGE="swarm_ros_bridge"

case "${ROS_DISTRO}" in
  melodic|noetic) ;;
  *)
    echo "unsupported ROS distro: ${ROS_DISTRO}" >&2
    exit 1
    ;;
esac

dpkg -s "${PACKAGE}" >/dev/null
verification="$(dpkg -V "${PACKAGE}")"
if [[ -n "${verification}" ]]; then
  echo "dpkg verification failed for ${PACKAGE}:" >&2
  printf '%s\n' "${verification}" >&2
  exit 1
fi

set +u
source "${PREFIX}/setup.bash"
set -u

test "$(rospack find "${ROS_PACKAGE}")" = "${PREFIX}/share/${ROS_PACKAGE}"
test -f "${PREFIX}/share/${ROS_PACKAGE}/package.xml"
test -f "${PREFIX}/share/${ROS_PACKAGE}/config/ros_topics.yaml"
test -f "${PREFIX}/share/${ROS_PACKAGE}/launch/test.launch"
test -x "${PREFIX}/lib/${ROS_PACKAGE}/bridge_node"
test -x "${PREFIX}/lib/${ROS_PACKAGE}/listener.py"
test -x "${PREFIX}/lib/${ROS_PACKAGE}/talker.py"
test ! -e "${PREFIX}/lib/lib${ROS_PACKAGE}_protocol_v2.so"
test ! -e "${PREFIX}/include/${ROS_PACKAGE}/v2/protocol.hpp"

legacy_ldd="$(ldd "${PREFIX}/lib/${ROS_PACKAGE}/bridge_node")"
if grep -Fq 'not found' <<<"${legacy_ldd}"; then
  echo "bridge_node has unresolved dynamic dependencies" >&2
  printf '%s\n' "${legacy_ldd}" >&2
  exit 1
fi
grep -Fq "libzmq.so.5" <<<"${legacy_ldd}"
grep -Fq "libzmqpp.so.4" <<<"${legacy_ldd}"
depends="$(dpkg-query -W -f='${Depends}' "${PACKAGE}")"
for required in libzmq5 libzmqpp4 "ros-${ROS_DISTRO}-rospy"; do
  grep -Fqx "$required" < <(tr , '\n' <<<"$depends" | sed -e 's/^ *//' -e 's/ *$//')
done
if grep -Eq '(^|, *)[^, ]+-dev([ ,(]|$)' <<<"$depends"; then
  echo "Runtime package depends on a development package" >&2
  exit 1
fi
for script in listener.py talker.py; do
  path="$PREFIX/lib/$ROS_PACKAGE/$script"
  read -r executable interpreter extra < "$path"
  test "$executable" = '#!/usr/bin/env'
  test -z "$extra"
  case "$ROS_DISTRO:$interpreter" in
    melodic:python|melodic:python2|melodic:python2.7|noetic:python3|noetic:python3.8) ;;
    *) echo "Wrong ROS interpreter in $script" >&2; exit 1 ;;
  esac
  /usr/bin/env "$interpreter" -c 'import runpy,sys; runpy.run_path(sys.argv[1])' "$path"
done
grep -Fq "libroscpp" <<<"${legacy_ldd}"
readelf -h "${PREFIX}/lib/${ROS_PACKAGE}/bridge_node" >/dev/null

roslaunch --files "${ROS_PACKAGE}" test.launch >/dev/null

copyright_file="/usr/share/doc/${PACKAGE}/copyright"
test -f "$copyright_file" && test ! -L "$copyright_file" || exit 1
test "$(sha256sum < "$copyright_file")" = "4e3b06313e7abe4360e7b3a24a635247b213909ce30d9ec1f5a3f166560e1d8b  -"
grep -Fq "Peixuan Shu" "${copyright_file}"
grep -Fq "Willow Garage, Inc." "${copyright_file}"

echo "Installed package check passed"
