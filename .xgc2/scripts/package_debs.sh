#!/usr/bin/env bash
set -euo pipefail

INSTALL_ROOT=""
OUTPUT_DIR=""
ROS_DISTRO="${ROS_DISTRO:-noetic}"
DISTRIBUTION="${DISTRIBUTION:-}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
ROS_PACKAGE="swarm_ros_bridge"

product_version() {
  local meta="${REPO_ROOT}/.xgc2/product.yml"
  [[ -f "$meta" ]] || meta="${REPO_ROOT}/.xgc2/release.yml"
  sed -n 's/^version:[[:space:]]*//p' "$meta" | head -n 1 | tr -d '\r'
}

BASE_VERSION="$(product_version)"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --install-root) INSTALL_ROOT="$2"; shift 2 ;;
    --output-dir) OUTPUT_DIR="$2"; shift 2 ;;
    --ros-distro) ROS_DISTRO="$2"; shift 2 ;;
    --distribution) DISTRIBUTION="$2"; shift 2 ;;
    *) echo "unknown argument: $1" >&2; exit 1 ;;
  esac
done

if [[ -z "${DISTRIBUTION}" && -f /etc/os-release ]]; then
  # shellcheck disable=SC1091
  DISTRIBUTION="$(. /etc/os-release && printf '%s' "${VERSION_CODENAME:-}")"
fi

case "${ROS_DISTRO}:${DISTRIBUTION}" in
  melodic:bionic)
    PY_DEPENDS="python, ros-melodic-rospy, ros-melodic-std-msgs"
    ;;
  noetic:focal)
    # listener.py & talker.py import rospy and std_msgs.msg (zero header-only geometry/sensor-msgs bloat)
    PY_DEPENDS="python3, ros-noetic-rospy, ros-noetic-std-msgs"
    ;;
  noetic:noble)
    PY_DEPENDS="python3, xgc-ros-noetic (>= 1.0.1-3~noble)"
    ;;
  *)
    echo "unsupported ROS_DISTRO:DISTRIBUTION combination: ${ROS_DISTRO}:${DISTRIBUTION}" >&2
    exit 1
    ;;
esac

PACKAGE="ros-${ROS_DISTRO}-swarm-ros-bridge"
VERSION="${BASE_VERSION}~${DISTRIBUTION}"
if [[ -n "${PACKAGE_VERSION:-}" && "${PACKAGE_VERSION}" != "${VERSION}" && "${PACKAGE_VERSION}" != "${BASE_VERSION}" ]]; then
  echo "PACKAGE_VERSION must match product metadata (${VERSION})" >&2
  exit 1
fi

if [[ -z "${INSTALL_ROOT}" || -z "${OUTPUT_DIR}" || -z "${BASE_VERSION}" ]]; then
  echo "--install-root, --output-dir, and product version are required" >&2
  exit 1
fi

export SOURCE_DATE_EPOCH="${SOURCE_DATE_EPOCH:-1798502400}"
if [[ ! "$SOURCE_DATE_EPOCH" =~ ^[1-9][0-9]{0,9}$ ]] || (( SOURCE_DATE_EPOCH > 4294967295 )); then
  echo "Invalid SOURCE_DATE_EPOCH" >&2
  exit 1
fi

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

copy_path() {
  local src="$1"
  if [[ -e "${src}" ]]; then
    mkdir -p "${PKG_ROOT}$(dirname "${src#${INSTALL_ROOT}}")"
    cp -a "${src}" "${PKG_ROOT}${src#${INSTALL_ROOT}}"
  fi
}

copy_path "${PREFIX_ROOT}/share/${ROS_PACKAGE}"
copy_path "${PREFIX_ROOT}/lib/${ROS_PACKAGE}"

BRIDGE_BIN="${PKG_ROOT}${PREFIX}/lib/${ROS_PACKAGE}/bridge_node"
if [[ ! -f "${PKG_ROOT}${PREFIX}/share/${ROS_PACKAGE}/package.xml" ]]; then
  echo "missing installed package.xml for ${ROS_PACKAGE}" >&2
  exit 1
fi
if [[ ! -x "${BRIDGE_BIN}" ]]; then
  echo "missing installed bridge_node executable" >&2
  exit 1
fi

# Compute real ELF runtime dependencies via dpkg-shlibdeps + exact owning Debian package for unversioned /opt/ros .so
compute_elf_depends() {
  local work_dir="$1"
  shift
  # Resolve caller-relative inputs before entering the isolated Debian probe directory.
  LC_ALL=C python3 - "$work_dir" "$PREFIX" "$PY_DEPENDS" "$@" <<'PY'
import os, re, subprocess, sys
from pathlib import Path

work = Path(sys.argv[1]).resolve()
lib = Path(sys.argv[2]) / "lib"
elfs = [str(Path(arg).resolve(strict=True)) for arg in sys.argv[4:]]
if not elfs:
    sys.exit("No ELF input to inspect")
(work / "debian").mkdir(parents=True)
(work / "debian/control").write_text("Source: shlibprobe\n\nPackage: shlibprobe\nArchitecture: any\n")
needed = set()
for elf in elfs:
    data = subprocess.check_output(["readelf", "-Wd", elf], universal_newlines=True)
    names = re.findall(r"\(NEEDED\).*?\[([^\]]+)\]", data)
    if not names or any(not re.fullmatch(r"[a-zA-Z0-9.+_-]+", name) for name in names):
        sys.exit("Invalid or empty DT_NEEDED for " + Path(elf).name)
    needed.update(names)

# dpkg-shlibdeps cannot infer package names for unversioned ROS libraries.
# A direct ROS file must have exactly one owner, even if other libraries resolve.
ros_owners = set()
unresolved = []
for name in sorted(needed):
    file = lib / name
    if not file.is_file():
        if name.endswith(".so") or file.is_symlink():
            unresolved.append(name + " (missing from ROS prefix)")
        continue
    owners = set()
    for path in {file, file.resolve(strict=True)}:
        query = subprocess.run(["dpkg-query", "-S", str(path)], universal_newlines=True,
                               stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        if query.returncode not in (0, 1):
            sys.exit("Owner query failed for " + name)
        for line in query.stdout.splitlines():
            match = re.fullmatch(r"([a-z0-9][a-z0-9.+-]*)(?::[a-z0-9-]+)?: (.+)", line)
            if not match or match.group(2) != str(path):
                sys.exit("Ambiguous owner record for " + name)
            owners.add(match.group(1))
    if len(owners) != 1:
        unresolved.append(name + " (expected one Debian owner)")
        continue
    owner = owners.pop()
    if owner == "xgc-ros-noetic":
        owner += " (>= 1.0.1-3~noble)"
    ros_owners.add(owner)

probe = subprocess.run(["dpkg-shlibdeps", "-O", "-l" + str(lib), *elfs], cwd=str(work),
                       stdout=subprocess.PIPE, universal_newlines=True)
if unresolved:
    sys.exit("Unresolved ROS libraries: " + ", ".join(unresolved))
if probe.returncode != 0:
    sys.exit("dpkg-shlibdeps failed")
rows = [line.partition("=")[2].strip() for line in probe.stdout.splitlines() if line.startswith("shlibs:Depends=")]
if len(rows) != 1 or not rows[0]:
    sys.exit("Missing or ambiguous shlibs:Depends")
by_name = {}
for chunk in (rows[0], ", ".join(sorted(ros_owners)), sys.argv[3]):
    for raw in chunk.split(","):
        tok = raw.strip()
        if not tok:
            continue
        name = tok.split()[0]
        # Prefer versioned constraints over bare package names
        if name not in by_name or ("(" in tok and "(" not in by_name[name]):
            by_name[name] = tok
print(", ".join(by_name[k] for k in sorted(by_name)))
PY
}

DEPENDS="$(compute_elf_depends "${PKG_ROOT}/.shlibprobe" "${BRIDGE_BIN}")"
rm -rf "${PKG_ROOT}/.shlibprobe"

cat > "${PKG_ROOT}/DEBIAN/control" <<EOF
Package: ${PACKAGE}
Version: ${VERSION}
Section: misc
Priority: optional
Architecture: ${ARCH}
Maintainer: XGroundControl Maintainers <apt@xgroundcontrol.com>
Depends: ${DEPENDS}
Description: ZeroMQ ROS1 bridge for swarm robot topics
 ROS ${ROS_DISTRO} swarm_ros_bridge package for forwarding configured ROS
 topics between robots over ZeroMQ using 64-bit big-endian framing
 wire-compatible with legacy libzmqpp4 deployments.
EOF

cat > "${PKG_ROOT}/usr/share/doc/${PACKAGE}/README" <<EOF
${PACKAGE}

ROS package:
  ${ROS_PACKAGE}

Version:
  ${VERSION}

Wire framing:
  Direct libzmq5 (zero libzmqpp) with 64-bit big-endian length + ROS payload.

Compiled message types:
  sensor_msgs/Imu
  geometry_msgs/Twist
  std_msgs/String
  std_msgs/Float32
  std_msgs/UInt32
EOF

find "${PKG_ROOT}" -type d -exec chmod 0755 {} +
chmod 0755 "${PKG_ROOT}/DEBIAN"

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

find "${PKG_ROOT}" -exec touch -h -d "@${SOURCE_DATE_EPOCH}" {} +
DEB_PATH="${OUTPUT_DIR}/${PACKAGE}_${VERSION}_${ARCH}.deb"
fakeroot dpkg-deb --build "${PKG_ROOT}" "${DEB_PATH}" >/dev/null
echo "Built ${DEB_PATH}"
