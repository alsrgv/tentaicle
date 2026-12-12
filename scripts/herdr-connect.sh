#!/usr/bin/env bash
set -euo pipefail

if [[ $# -lt 1 || $# -gt 2 || -z $1 ]]; then
  printf 'Usage: %s MACHINE [AGENT_TYPE]\n' "${0##*/}" >&2
  exit 2
fi

repo_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
tentaicle=${TENTAICLE_BIN:-$repo_dir/bin/tentaicle}
if [[ -z ${TENTAICLE_BIN:-} && ! -x $tentaicle ]]; then
  tentaicle=tentaicle
fi
case "$tentaicle" in
  /*) ;;
  */*) tentaicle="$PWD/$tentaicle" ;;
esac

exec herdr plugin pane open --plugin tentaicle.remote --entrypoint connect \
  --placement tab --focus \
  --env "TENTAICLE_BIN=$tentaicle" \
  --env "TENTAICLE_MACHINE=$1" \
  --env "HERDR_AGENT=${2:-}"
