#!/usr/bin/env bash
# shellcheck disable=SC1004,SC2016
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"

ROS_DISTRO="${ROS_DISTRO:-melodic}"
DOCKER_IMAGE="${DOCKER_IMAGE:-}"
DISTRIBUTION="${DISTRIBUTION:-}"
WORK_DIR="${WORK_DIR:-${REPO_ROOT}/.work/docker}"
OUTPUT_DIR="${OUTPUT_DIR:-${REPO_ROOT}/debs}"
INSTALL_CHECK="${INSTALL_CHECK:-true}"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --distribution) DISTRIBUTION="$2"; shift 2 ;;
    --ros-distro) ROS_DISTRO="$2"; shift 2 ;;
    --image) DOCKER_IMAGE="$2"; shift 2 ;;
    --work-dir) WORK_DIR="$2"; shift 2 ;;
    --output-dir) OUTPUT_DIR="$2"; shift 2 ;;
    --skip-install-check) INSTALL_CHECK=false; shift ;;
    --network) shift 2 ;; # ignored; container stays offline
    *)
      echo "unknown argument: $1" >&2
      exit 1
      ;;
  esac
done

if [[ -z "$DISTRIBUTION" ]]; then
  case "$ROS_DISTRO" in
    melodic) DISTRIBUTION=bionic ;;
    noetic) DISTRIBUTION=focal ;;
  esac
fi
case "$ROS_DISTRO:$DISTRIBUTION" in
  melodic:bionic) ;;
  noetic:focal|noetic:noble) ;;
  *) echo 'Unsupported ROS distribution.' >&2; exit 2 ;;
esac
case "$DISTRIBUTION" in
  bionic) approved='ghcr.io/xgc-team/xgc2-images/xgc2-build-bionic-ros-melodic:1.0.3@sha256:947b08805e97b52dc4fcbd72659af70b3c2de17eb47400815d88bb1f90cbd8ab' ;;
  focal) approved='ghcr.io/xgroundcontrol/xgc-images/xgc2-build-focal-full-noetic:1.0.13@sha256:67be7083927eca7a77cfbe63c9508d44b31b189f4f9782857a66254e885dd7ef' ;;
  noble) approved='ghcr.io/xgroundcontrol/xgc-images/xgc-build-noble-simulation:1.0.1@sha256:39281fb971265ed393bb0ce88c438fbcaacdd62c6dea6a7bda76dfbdd0443e82' ;;
  *) echo 'Unsupported suite.' >&2; exit 2 ;;
esac
[[ -n "$approved" && "$approved" =~ @sha256:[0-9a-f]{64}$ ]] || {
  echo 'This suite has no approved compiler image digest.' >&2; exit 2
}
[[ -z "$DOCKER_IMAGE" || "$DOCKER_IMAGE" == "$approved" ]] || {
  echo 'The requested compiler does not match the approved image.' >&2; exit 2
}
DOCKER_IMAGE="$approved"

for location in "$WORK_DIR" "$OUTPUT_DIR"; do
  [[ -n "$location" && ! -L "$location" ]] || exit 2
  mkdir -p -- "$location"
  [[ -z "$(find "$location" -mindepth 1 -maxdepth 1 -print -quit)" ]] || {
    echo 'Use empty build and package directories.' >&2; exit 2
  }
done

[[ -z "$(find "$OUTPUT_DIR" -maxdepth 1 -name '*.deb' -printf x -quit)" ]] || {
  echo "Refusing to reuse previous package outputs" >&2; exit 1
}
docker pull "${DOCKER_IMAGE}"
# Only this phase reads the signed SDK repository. It sees no project sources.
SDK_MOUNTS=()
SDK_VOLUME=
if [[ "$DISTRIBUTION" == noble ]]; then
  for origin in "${XGC2_APT_SOURCE_URL:-}" "${XGC2_APT_BASE_URL:-}" "${XGC2_APT_OVERLAY_URL:-}"; do
    case "$origin" in
      ''|https://apt.xgroundcontrol.com|https://apt.xgroundcontrol.com/) ;;
      *) echo "Expected the signed public SDK repository." >&2; exit 2 ;;
    esac
  done
  reader="$SCRIPT_DIR/product-apt.sh"
  [[ -x "$reader" && ! -L "$reader" ]]
  SDK_VOLUME="$(docker volume create)"
  [[ "$SDK_VOLUME" =~ ^[0-9a-f]{64}$ ]]
  cleanup_sdk() {
    local status=$?
    docker volume rm "$SDK_VOLUME" >/dev/null || status=1
    exit "$status"
  }
  trap cleanup_sdk EXIT
  docker run --rm --pull=never -i \
    -e DEBIAN_FRONTEND=noninteractive \
    --mount "type=bind,source=$reader,destination=/helper.sh,readonly" \
    --mount "type=volume,source=$SDK_VOLUME,destination=/cache" \
    "$DOCKER_IMAGE" bash -s <<'FETCH_SDK'
set -euo pipefail
. /etc/os-release
[[ "$VERSION_CODENAME" == noble && ! -e /opt/ros ]]
arch="$(dpkg --print-architecture)"
case "$arch" in
  amd64) digest=1b71ca1952066926f90c06360b4960948056a7789f1f31b64e83a3262e08eacb ;;
  arm64) digest=f7c4bd2b47e6f32843c3225e6806b0408b7b21e478b8d1f14313934aa550ab34 ;;
  *) echo "Unsupported SDK architecture" >&2; exit 2 ;;
esac
bash /helper.sh noble main "$arch"
apt-get -o APT::Update::Error-Mode=any update
apt-get -o Dir::Cache::archives=/cache --download-only --no-remove --no-install-recommends install -y xgc-ros-noetic=1.0.1-3~noble
cd /cache
printf '%s  %s\n' "$digest" "xgc-ros-noetic_1.0.1-3~noble_${arch}.deb" | sha256sum --check --strict -
sha256sum -- *.deb >SHA256SUMS
FETCH_SDK
  SDK_MOUNTS=(--mount "type=volume,source=$SDK_VOLUME,destination=/cache,readonly")
fi
docker run --rm -i --pull=never --network none "${SDK_MOUNTS[@]}" \
  -e XGC2_BUILD_GID="$(id -g)" \
  -e XGC2_BUILD_UID="$(id -u)" \
  -e ROS_DISTRO="${ROS_DISTRO}" \
  -e DISTRIBUTION="$DISTRIBUTION" \
  -e SOURCE_DATE_EPOCH \
  -e DEBIAN_FRONTEND=noninteractive \
  -e INSTALL_CHECK="${INSTALL_CHECK}" \
  -v "${REPO_ROOT}:/workspace/repo:ro" \
  -v "${WORK_DIR}:/workspace/work" \
  -v "${OUTPUT_DIR}:/workspace/out" \
  "${DOCKER_IMAGE}" \
  bash -s <<'IN_BUILDER'
    set -euo pipefail
    trap 'build_status=$?; chown -R "${XGC2_BUILD_UID}:${XGC2_BUILD_GID}" /workspace/work /workspace/out; exit "${build_status}"' EXIT
    ros_prefix="/opt/ros/$ROS_DISTRO"
    actual="$(. /etc/os-release && printf %s "$VERSION_CODENAME")"
    [[ "$actual" == "$DISTRIBUTION" ]] || { echo "Wrong builder suite" >&2; exit 1; }
# The rest of the build, including package installation and tests, is offline.
if [[ "$DISTRIBUTION" == noble ]]; then
  [[ ! -e /opt/ros ]]
  (cd /cache && sha256sum --check --strict --quiet SHA256SUMS)
  apt-get --no-remove --no-install-recommends install -y /cache/*.deb
  [[ "$(dpkg-query -W -f='${db:Status-Status} ${Version} ${Architecture}' xgc-ros-noetic)" == "installed 1.0.1-3~noble $(dpkg --print-architecture)" ]]
  [[ -s /opt/ros/noetic/setup.bash ]]
fi
    required=(libzmq3-dev)
    if [[ "$DISTRIBUTION" == noble ]]; then
      required+=(xgc-ros-noetic)
      [[ "$(dpkg-query -W -f='${Version}' xgc-ros-noetic)" == '1.0.1-3~noble' ]] || {
        echo "Incorrect Noble ROS SDK revision" >&2
        exit 1
      }
    else
      for part in geometry-msgs roscpp sensor-msgs std-msgs; do
        required+=("ros-${ROS_DISTRO}-$part")
      done
    fi
    for pkg in "${required[@]}"; do
      [[ "$(dpkg-query -W -f='${db:Status-Status}' "$pkg")" == installed ]] || {
        echo "Missing build dependency: $pkg" >&2
        exit 1
      }
    done

    rm -rf /workspace/work/src /workspace/work/build /workspace/work/devel /workspace/work/install-root
    mkdir -p /workspace/work/src/swarm_ros_bridge
    rsync -a --delete \
      --exclude .git --exclude .work --exclude debs \
      /workspace/repo/ /workspace/work/src/swarm_ros_bridge/

    cd /workspace/work
    set +u
    source "${ros_prefix}/setup.bash"
    set -u
    parallel_jobs="$(nproc)"
    if (( parallel_jobs > 2 )); then parallel_jobs=2; fi
    DESTDIR=/workspace/work/install-root catkin_make -j"${parallel_jobs}" -l"${parallel_jobs}" install \
      -DCATKIN_ENABLE_TESTING=ON -DCMAKE_INSTALL_PREFIX="${ros_prefix}" \
      -DCMAKE_BUILD_TYPE=Release \
      -DCMAKE_CXX_FLAGS_RELEASE="-O3 -DNDEBUG" \
      -DCMAKE_C_FLAGS_RELEASE="-O3 -DNDEBUG"

    if [[ "$ROS_DISTRO" == noetic ]]; then
      python3 -c 'import zmq'
      cmake --build build --target test_zmq_wire --parallel 1
      (
        cd build
        ctest -N > /tmp/bridge-tests
        for expected in bridge_start_order bridge_peer_down_long bridge_master_down_long \
                        bridge_master_wait_stop bridge_lifecycle_asan bridge_received_frame_asan; do
          grep -Eq "[[:space:]]$expected$" /tmp/bridge-tests
        done
        grep -Fq 'test_zmq_wire' /tmp/bridge-tests
        ctest --output-on-failure
      )
      test -x "/workspace/work/install-root$ros_prefix/lib/swarm_ros_bridge/bridge_node"
      test ! -e "/workspace/work/install-root$ros_prefix/lib/libswarm_ros_bridge_protocol_v2.so"
    fi
    /workspace/repo/.xgc2/scripts/package_debs.sh \
      --ros-distro "$ROS_DISTRO" --distribution "$DISTRIBUTION" \
      --install-root /workspace/work/install-root \
      --output-dir /workspace/out

    mapfile -t package_debs < <(
      find /workspace/out -maxdepth 1 -type f \
        -name "ros-${ROS_DISTRO}-swarm-ros-bridge_*.deb" -print | sort
    )
    if [[ "${#package_debs[@]}" -ne 1 ]]; then
      echo "expected exactly one swarm_ros_bridge deb, found ${#package_debs[@]}" >&2
      exit 1
    fi

    deb_root=/workspace/work/deb-root
    rm -rf "${deb_root}"
    mkdir -p "${deb_root}"
    dpkg-deb -x "${package_debs[0]}" "${deb_root}"
    required_deb_files=(
      "${ros_prefix}/lib/swarm_ros_bridge/bridge_node"
      "${ros_prefix}/share/swarm_ros_bridge/package.xml"
      "${ros_prefix}/share/swarm_ros_bridge/launch/test.launch"
      "/usr/share/doc/ros-${ROS_DISTRO}-swarm-ros-bridge/copyright"
    )
    for required_file in "${required_deb_files[@]}"; do
      if [[ ! -f "${deb_root}${required_file}" ]]; then
        echo "deb is missing required file: ${required_file}" >&2
        exit 1
      fi
    done

    if [[ "${INSTALL_CHECK}" == "true" ]]; then
      dpkg --path-include="/usr/share/doc/ros-${ROS_DISTRO}-swarm-ros-bridge/README" -i "${package_debs[0]}"
      package_name="ros-${ROS_DISTRO}-swarm-ros-bridge"
      verification="$(dpkg -V "${package_name}")"
      if [[ -n "${verification}" ]]; then
        echo "dpkg verification failed for ${package_name}:" >&2
        printf "%s\n" "${verification}" >&2
        exit 1
      fi
      /workspace/repo/.xgc2/scripts/check_installed_packages.sh
    fi
IN_BUILDER

meta="$REPO_ROOT/.xgc2/product.yml"
[[ -f "$meta" ]] || meta="$REPO_ROOT/.xgc2/release.yml"
version="$(awk '/^version:/ {print $2}' "$meta")"
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+-[1-9][0-9]*$ ]] || exit 1
pkg="ros-$ROS_DISTRO-swarm-ros-bridge"
arch="$(dpkg --print-architecture)"
expected="${version}~${DISTRIBUTION}"
deb="$OUTPUT_DIR/${pkg}_${expected}_${arch}.deb"
shopt -s nullglob dotglob
files=("$OUTPUT_DIR"/*.deb)
[[ "${#files[@]}" == 1 && -f "$deb" && ! -L "$deb" ]]
[[ "$(dpkg-deb -f "$deb" Package)" == "$pkg" ]]
[[ "$(dpkg-deb -f "$deb" Version)" == "$expected" ]]
[[ "$(dpkg-deb -f "$deb" Architecture)" == "$arch" ]]
echo "Debian package output:"
find "${OUTPUT_DIR}" -maxdepth 1 -type f -name "*.deb" -print | sort
