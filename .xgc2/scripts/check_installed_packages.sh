#!/usr/bin/env bash
# shellcheck disable=SC1090
set -euo pipefail

ROS_DISTRO="${ROS_DISTRO:-noetic}"
DISTRIBUTION="${DISTRIBUTION:-}"
if [[ -z "${DISTRIBUTION}" && -f /etc/os-release ]]; then
  # shellcheck disable=SC1091
  DISTRIBUTION="$(. /etc/os-release && printf '%s' "${VERSION_CODENAME:-}")"
fi
PREFIX="/opt/ros/${ROS_DISTRO}"
PACKAGE="ros-${ROS_DISTRO}-swarm-ros-bridge"
ROS_PACKAGE="swarm_ros_bridge"

case "${ROS_DISTRO}" in
  melodic|noetic) ;;
  *) echo "unsupported ROS distro: ${ROS_DISTRO}" >&2; exit 1 ;;
esac

dpkg -s "${PACKAGE}" >/dev/null
verification="$(dpkg -V "${PACKAGE}")"
if [[ -f /etc/dpkg/dpkg.cfg.d/excludes ]] && grep -Fq 'path-exclude=/usr/share/doc/*' /etc/dpkg/dpkg.cfg.d/excludes; then
  verification="$(printf '%s\n' "${verification}" | grep -vE "^missing[[:space:]]+/usr/share/doc/${PACKAGE}/README$" || true)"
fi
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

bridge_ldd="$(ldd "${PREFIX}/lib/${ROS_PACKAGE}/bridge_node")"
if grep -Fq 'not found' <<<"${bridge_ldd}"; then
  echo "bridge_node has unresolved dynamic dependencies" >&2
  printf '%s\n' "${bridge_ldd}" >&2
  exit 1
fi
grep -Fq "libzmq.so.5" <<<"${bridge_ldd}"
if grep -Fq "libzmqpp" <<<"${bridge_ldd}"; then
  echo "bridge_node must not link libzmqpp" >&2
  printf '%s\n' "${bridge_ldd}" >&2
  exit 1
fi
grep -Fq "libroscpp" <<<"${bridge_ldd}"

depends="$(dpkg-query -W -f='${Depends}' "${PACKAGE}")"
for forbidden in libzmqpp "ros-${ROS_DISTRO}-geometry-msgs" "ros-${ROS_DISTRO}-sensor-msgs"; do
  if grep -Fq "${forbidden}" <<<"${depends}"; then
    echo "Runtime package has forbidden/header-only dependency: ${forbidden}" >&2
    exit 1
  fi
done
case "$ROS_DISTRO:$DISTRIBUTION" in
  melodic:bionic) python_runtime=python; gcc_runtime=libgcc1 ;;
  noetic:focal|noetic:noble) python_runtime=python3; gcc_runtime=libgcc-s1 ;;
  *) echo "Unsupported ROS and Ubuntu combination" >&2; exit 1 ;;
esac
required=(libc6 libstdc++6 "$gcc_runtime" libzmq5 "$python_runtime")
if [[ "$DISTRIBUTION" == noble ]]; then
  required+=(xgc-ros-noetic)
else
  for part in roscpp rosconsole roscpp-serialization rostime xmlrpcpp rospy std-msgs; do
    required+=("ros-${ROS_DISTRO}-$part")
  done
fi
# Match complete package names. For example, roscpp-serialization cannot stand in for roscpp.
names="$(tr ',' '\n' <<< "$depends" | awk '{sub(/:.*/, "", $1); print $1}')"
for req in "${required[@]}"; do
  grep -Fxq "$req" <<< "$names" || {
    echo "Missing $DISTRIBUTION runtime dependency $req" >&2
    exit 1
  }
done
if grep -Eq '(^|, *)[^, ]+-dev([ ,(]|$)' <<<"${depends}"; then
  echo "Runtime package depends on a development package" >&2
  exit 1
fi

for script in listener.py talker.py; do
  path="$PREFIX/lib/$ROS_PACKAGE/$script"
  read -r executable interpreter extra < "$path"
  test "$executable" = '#!/usr/bin/env'
  test -z "$extra"
  case "$ROS_DISTRO:$interpreter" in
    melodic:python|melodic:python2|melodic:python2.7|noetic:python3|noetic:python3.8|noetic:python3.12) ;;
    *) echo "Wrong ROS interpreter in $script: $interpreter" >&2; exit 1 ;;
  esac
  /usr/bin/env "$interpreter" -c 'import runpy,sys; runpy.run_path(sys.argv[1])' "$path"
done

readelf -h "${PREFIX}/lib/${ROS_PACKAGE}/bridge_node" >/dev/null
roslaunch --files "${ROS_PACKAGE}" test.launch >/dev/null

copyright_file="/usr/share/doc/${PACKAGE}/copyright"
test -f "$copyright_file" && test ! -L "$copyright_file" || exit 1
test "$(sha256sum < "$copyright_file")" = "4e3b06313e7abe4360e7b3a24a635247b213909ce30d9ec1f5a3f166560e1d8b  -"
grep -Fq "Peixuan Shu" "${copyright_file}"
grep -Fq "Willow Garage, Inc." "${copyright_file}"

echo "Installed package check passed (${PACKAGE} on ${DISTRIBUTION})"
