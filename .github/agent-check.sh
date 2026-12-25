#!/usr/bin/env bash
set -euo pipefail
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
cd "$repo_root"

case "${#}:${1:-}" in
  1:check) ;;
  *)
    echo "usage: agent-check.sh check" >&2
    exit 64
    ;;
esac

for cmd in node npm flock; do
  if ! command -v "$cmd" >/dev/null 2>&1; then
    echo "agent-check.sh: missing required command: $cmd" >&2
    exit 127
  fi
done

if [ -n "${XDG_CACHE_HOME:-}" ]; then
  lock_dir="$XDG_CACHE_HOME/agent-check-locks/kagi-shinobi"
elif [ -n "${HOME:-}" ]; then
  lock_dir="$HOME/.cache/agent-check-locks/kagi-shinobi"
else
  lock_dir="${TMPDIR:-/tmp}/agent-check-locks-kagi-shinobi-$(id -u)"
fi
mkdir -p "$lock_dir" || exit 126
[ -d "$lock_dir" ] && [ ! -L "$lock_dir" ] || exit 126
chmod 700 "$lock_dir" || exit 126
if command -v sha256sum >/dev/null 2>&1; then
  lock_key="$(printf '%s\n' "$repo_root" | sha256sum | awk '{print $1}')" || exit 126
else
  lock_key="$(printf '%s\n' "$repo_root" | cksum | awk '{print $1 "-" $2}')" || exit 126
fi
lock_path="$lock_dir/$lock_key.lock"
[ -n "$lock_path" ] && [ ! -L "$lock_path" ] || exit 126
exec 9>>"$lock_path" || exit 126
flock 9 || exit 126

if command -v sha256sum >/dev/null 2>&1; then
  want_hash="$(sha256sum package-lock.json | awk '{print $1}')" || exit 126
else
  want_hash="$(cksum package-lock.json | awk '{print $1 "-" $2}')" || exit 126
fi
stamp_file="node_modules/.agent-check-lock.sha256"
have_hash=""
if [ -f "$stamp_file" ] && [ ! -L "$stamp_file" ]; then
  have_hash="$(cat "$stamp_file" 2>/dev/null || true)"
fi
if [ ! -d node_modules ] || [ ! -x node_modules/.bin/tsc ] || [ ! -x node_modules/.bin/vitest ] || [ ! -x node_modules/.bin/wrangler ] || [ "$have_hash" != "$want_hash" ]; then
  npm ci --no-audit --no-fund 9>&- || exit 126
  printf '%s\n' "$want_hash" > "$stamp_file.tmp" || exit 126
  mv -f "$stamp_file.tmp" "$stamp_file" || exit 126
fi

npm ls agents @modelcontextprotocol/client @modelcontextprotocol/server @modelcontextprotocol/sdk 9>&-
WRANGLER_SEND_METRICS=false npm run cf-typegen 9>&-
npm run typecheck 9>&-
WRANGLER_SEND_METRICS=false npm test 9>&-
