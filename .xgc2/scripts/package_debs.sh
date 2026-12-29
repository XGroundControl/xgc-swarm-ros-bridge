#!/usr/bin/env bash
set -euo pipefail

INSTALL_ROOT=""
OUTPUT_DIR=""
ROS_DISTRO="${ROS_DISTRO:-melodic}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
PACKAGE="ros-${ROS_DISTRO}-swarm-ros-bridge"
ROS_PACKAGE="swarm_ros_bridge"

product_version() {
  sed -n 's/^version:[[:space:]]*//p' "${REPO_ROOT}/.xgc2/product.yml" | head -n 1 | tr -d '\r'
}

VERSION="$(product_version)"
if [[ -n "${PACKAGE_VERSION:-}" && "${PACKAGE_VERSION}" != "$VERSION" ]]; then
  echo "PACKAGE_VERSION must match product metadata" >&2
  exit 1
fi

case "${ROS_DISTRO}" in
  melodic|noetic) ;;
  *)
    echo "unsupported ROS distro: ${ROS_DISTRO}" >&2
    exit 1
    ;;
esac

while [[ $# -gt 0 ]]; do
  case "$1" in
    --install-root)
      INSTALL_ROOT="$2"
      shift 2
      ;;
    --output-dir)
      OUTPUT_DIR="$2"
      shift 2
      ;;
    *)
      echo "unknown argument: $1" >&2
      exit 1
      ;;
  esac
done

if [[ -z "${INSTALL_ROOT}" || -z "${OUTPUT_DIR}" ]]; then
  echo "--install-root and --output-dir are required" >&2
  exit 1
fi
if [[ -z "${VERSION}" ]]; then
  echo "package version is missing" >&2
  exit 1
fi

# Default to the release date (UTC) in source archives without Git.
export SOURCE_DATE_EPOCH="${SOURCE_DATE_EPOCH:-1798502400}"
if [[ ! "$SOURCE_DATE_EPOCH" =~ ^[1-9][0-9]{0,9}$ ]] || (( SOURCE_DATE_EPOCH > 4294967295 )); then
  echo "Invalid SOURCE_DATE_EPOCH" >&2
  exit 1
fi

build_deb() {
  local root="$1" deb="$2"
  find "$root" -exec touch -h -d "@$SOURCE_DATE_EPOCH" {} +
  fakeroot dpkg-deb --build "$root" "$deb" >/dev/null
}

ARCH="$(dpkg --print-architecture)"
PREFIX="/opt/ros/${ROS_DISTRO}"
PREFIX_ROOT="${INSTALL_ROOT}${PREFIX}"
PKG_ROOT="$(mktemp -d /tmp/swarm-ros-bridge-package.XXXXXX)"

cleanup() {
  case "${PKG_ROOT}" in
    /tmp/swarm-ros-bridge-package.*)
      find "${PKG_ROOT}" -depth -delete
      ;;
    *)
      echo "refusing to clean unexpected package directory: ${PKG_ROOT}" >&2
      ;;
  esac
}
trap cleanup EXIT

mkdir -p "${OUTPUT_DIR}" "${PKG_ROOT}/DEBIAN" "${PKG_ROOT}/usr/share/doc/${PACKAGE}"
if [[ -n "$(find "${OUTPUT_DIR}" -maxdepth 1 -name '*.deb' -print -quit)" ]]; then
  echo "Use an output directory without existing debs" >&2
  exit 1
fi

copy_path() {
  local src="$1"
  if [[ -e "${src}" ]]; then
    mkdir -p "${PKG_ROOT}$(dirname "${src#${INSTALL_ROOT}}")"
    cp -a "${src}" "${PKG_ROOT}${src#${INSTALL_ROOT}}"
  fi
}

copy_path "${PREFIX_ROOT}/share/${ROS_PACKAGE}"
copy_path "${PREFIX_ROOT}/lib/${ROS_PACKAGE}"

if [[ ! -f "${PKG_ROOT}${PREFIX}/share/${ROS_PACKAGE}/package.xml" ]]; then
  echo "missing installed package.xml for ${ROS_PACKAGE}" >&2
  exit 1
fi
if [[ ! -x "${PKG_ROOT}${PREFIX}/lib/${ROS_PACKAGE}/bridge_node" ]]; then
  echo "missing installed bridge_node executable" >&2
  exit 1
fi

cat > "${PKG_ROOT}/DEBIAN/control" <<EOF
Package: ${PACKAGE}
Version: ${VERSION}
Section: misc
Priority: optional
Architecture: ${ARCH}
Maintainer: XGroundControl Maintainers <apt@xgroundcontrol.com>
Depends: libzmq5, libzmqpp4, ros-${ROS_DISTRO}-geometry-msgs, ros-${ROS_DISTRO}-roscpp, ros-${ROS_DISTRO}-rospy, ros-${ROS_DISTRO}-sensor-msgs, ros-${ROS_DISTRO}-std-msgs
Description: ZeroMQ ROS1 bridge for swarm robot topics
 ROS ${ROS_DISTRO} swarm_ros_bridge package for forwarding configured ROS
 topics between robots over ZeroMQ.
EOF

cat > "${PKG_ROOT}/usr/share/doc/${PACKAGE}/README" <<EOF
${PACKAGE}

ROS package:
  ${ROS_PACKAGE}

Version:
  ${VERSION}

Compiled message types:
  sensor_msgs/Imu
  geometry_msgs/Twist
  std_msgs/String
  std_msgs/Float32
  std_msgs/UInt32
EOF

find "${PKG_ROOT}" -type d -exec chmod 0755 {} +
chmod 0755 "${PKG_ROOT}/DEBIAN"
# Verify the full notices and both installed tutorial headers.
notice="${REPO_ROOT}/debian/copyright"
license="${REPO_ROOT}/LICENSE"
for file in "$notice" "$license"; do
  test -s "$file" && test -f "$file" && test ! -L "$file" || {
    echo "Missing or symlinked notice: $file" >&2
    exit 1
  }
done
test "$(sha256sum < "$license")" = "bf8c18ab94b39835d8944b946db6d60b2da3ac0ec9ffd85574dc48cdc2d9b919  -"
test "$(sha256sum < "$notice")" = "4e3b06313e7abe4360e7b3a24a635247b213909ce30d9ec1f5a3f166560e1d8b  -"
for script in listener.py talker.py; do
  for file in "${REPO_ROOT}/scripts/$script" "${PKG_ROOT}${PREFIX}/lib/${ROS_PACKAGE}/$script"; do
    test -f "$file" && test ! -L "$file" || exit 1
    test "$(sed -n '2,33p' "$file" | sha256sum)" = "70f26b8ee05dd08f4853ac16e903d292169bb686b9075cdc283c0006913e3fd2  -"
  done
done
install -m 0644 "$notice" "${PKG_ROOT}/usr/share/doc/${PACKAGE}/copyright"
chmod 0644 "${PKG_ROOT}/DEBIAN/control" "${PKG_ROOT}/usr/share/doc/${PACKAGE}/README"

for executable in bridge_node listener.py talker.py; do
  if [[ ! -x "${PKG_ROOT}${PREFIX}/lib/${ROS_PACKAGE}/${executable}" ]]; then
    echo "packaged ROS node is not executable: ${PREFIX}/lib/${ROS_PACKAGE}/${executable}" >&2
    exit 1
  fi
done

build_deb "$PKG_ROOT" "${OUTPUT_DIR}/${PACKAGE}_${VERSION}_${ARCH}.deb"
find "${OUTPUT_DIR}" -maxdepth 1 -type f -name "${PACKAGE}_*.deb" -print | sort
