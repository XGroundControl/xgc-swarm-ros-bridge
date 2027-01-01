#!/usr/bin/env bash
set -euo pipefail
tools="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf -- "$tmp"' EXIT
"$tools/build_debs_in_docker.sh" --distribution focal --ros-distro noetic \
  --image "${NOETIC_DOCKER_IMAGE:-}" --work-dir "$tmp/work" --output-dir "$tmp/out"
