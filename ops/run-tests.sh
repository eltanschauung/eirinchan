#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
REPOSITORY="$(realpath -- "$SCRIPT_DIR/..")"
TOOLCHAIN_ID="${EIRINCHAN_TOOLCHAIN_ID:-elixir-1.20.4-otp-29}"
CACHE_ROOT="${EIRINCHAN_TEST_CACHE_ROOT:-${HOME}/.cache/eirinchan/test/${TOOLCHAIN_ID}}"

if [[ -n "${EIRINCHAN_TOOLCHAIN_PATH:-}" ]]; then
  export PATH="${EIRINCHAN_TOOLCHAIN_PATH}:${PATH}"
fi

export MIX_HOME="${MIX_HOME:-${HOME}/.mix}"
export HEX_HOME="${HEX_HOME:-${HOME}/.hex}"

if [[ -n "${EIRINCHAN_TEST_ENV_FILE:-}" ]]; then
  [[ -r "${EIRINCHAN_TEST_ENV_FILE}" ]] || {
    echo "EIRINCHAN_TEST_ENV_FILE is not readable; refusing to run tests." >&2
    exit 1
  }

  # shellcheck disable=SC1090
  source "${EIRINCHAN_TEST_ENV_FILE}"
fi

TEST_DATABASE_URL="${TEST_DATABASE_URL:-${AUTH_TEST_DATABASE_URL:-}}"

if [[ -z "${TEST_DATABASE_URL}" ]]; then
  echo "TEST_DATABASE_URL is missing; refusing to run tests." >&2
  exit 1
fi

if [[ -n "${DATABASE_URL:-}" && "${DATABASE_URL}" == "${TEST_DATABASE_URL}" ]]; then
  echo "TEST_DATABASE_URL matches DATABASE_URL; refusing to run tests." >&2
  exit 1
fi

export TEST_DATABASE_URL
export MIX_ENV=test
# Resolve symlinks before creating or chmodding anything. On deployed
# checkouts both tmp and var can be links into the live instance.
CACHE_ROOT="$(realpath -m -- "$CACHE_ROOT")"
checkout_id="$(printf '%s' "$REPOSITORY" | sha256sum | cut -c1-16)"
export EIRINCHAN_TEST_ROOT="$CACHE_ROOT/state/$checkout_id"
for runtime in "$REPOSITORY/tmp" "$REPOSITORY/var" "$REPOSITORY/access.log"; do
  runtime="$(realpath -m -- "$runtime")"
  for target in "$CACHE_ROOT" "$CACHE_ROOT/build" "$CACHE_ROOT/deps" "$EIRINCHAN_TEST_ROOT"; do
    resolved="$(realpath -m -- "$target")"
    if [[ "$resolved/" == "$runtime/"* || "$runtime/" == "$resolved/"* ]]; then
      echo "Test path overlaps runtime state. Refusing to run." >&2
      exit 1
    fi
  done
done

export MIX_DEPS_PATH="$CACHE_ROOT/deps"
export MIX_BUILD_PATH="$CACHE_ROOT/build"
unset DATABASE_URL PHX_SERVER PORT

install -d -m 0700 "$CACHE_ROOT" "$MIX_DEPS_PATH" "$MIX_BUILD_PATH"
[[ -O "$CACHE_ROOT" ]] || { echo "Test cache is not owned by the current user." >&2; exit 1; }
chmod 0700 "$CACHE_ROOT" "$MIX_DEPS_PATH" "$MIX_BUILD_PATH"

exec 9>"$CACHE_ROOT/test.lock"
flock 9
install -d -m 0700 "$EIRINCHAN_TEST_ROOT"
TMPDIR="$(mktemp -d "$EIRINCHAN_TEST_ROOT/run.XXXXXXXX")"
export TMPDIR
trap 'rm -rf -- "$TMPDIR"' EXIT

cd "$REPOSITORY"
mix deps.get --only test --check-locked
mix test "$@"
