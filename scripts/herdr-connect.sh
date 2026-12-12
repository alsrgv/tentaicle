#!/usr/bin/env bash
set -euo pipefail

usage() {
  printf 'Usage: %s [--new] [--name NAME] MACHINE [AGENT_TYPE]\n' "${0##*/}" >&2
  exit 2
}

new_session=0
name=
while [[ $# -gt 0 ]]; do
  case "$1" in
    --new)
      new_session=1
      shift
      ;;
    --name)
      [[ -n ${2:-} ]] || usage
      name=$2
      shift 2
      ;;
    *)
      break
      ;;
  esac
done
if [[ $# -lt 1 || $# -gt 2 || -z $1 || $1 == -* ]]; then
  usage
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
  --env "TENTAICLE_NEW_SESSION=$new_session" \
  --env "TENTAICLE_HERDR_NAME=$name" \
  --env "HERDR_AGENT=${2:-}"
