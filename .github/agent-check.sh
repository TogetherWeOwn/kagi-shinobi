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

active_pid=""
active_pgid=""
tmp_dir=""

pid_alive() {
  local p="$1" stat_line state
  kill -0 "$p" 2>/dev/null || return 1
  if [ -r "/proc/$p/stat" ]; then
    stat_line="$(cat "/proc/$p/stat" 2>/dev/null || true)"
    state="${stat_line##*) }"
    case "$state" in
      Z*) return 1 ;;
    esac
  fi
  return 0
}

stop_active() {
  local sig="${1:-TERM}" i
  if [ -z "$active_pid" ] && [ -z "$active_pgid" ]; then
    return 0
  fi
  if [ -n "$active_pgid" ]; then
    kill "-$sig" -- "-$active_pgid" 2>/dev/null || { [ -n "$active_pid" ] && kill "-$sig" "$active_pid" 2>/dev/null; } || true
  elif [ -n "$active_pid" ]; then
    kill "-$sig" "$active_pid" 2>/dev/null || true
  fi
  i=0
  while [ "$i" -lt 50 ]; do
    if [ -n "$active_pid" ] && ! pid_alive "$active_pid"; then
      wait "$active_pid" 2>/dev/null || true
      active_pid=""
    fi
    if [ -z "$active_pid" ] && { [ -z "$active_pgid" ] || ! kill -0 -- "-$active_pgid" 2>/dev/null; }; then
      break
    fi
    sleep 0.1
    i=$((i + 1))
  done
  if [ -n "$active_pid" ] || { [ -n "$active_pgid" ] && kill -0 -- "-$active_pgid" 2>/dev/null; }; then
    if [ -n "$active_pgid" ]; then
      kill -KILL -- "-$active_pgid" 2>/dev/null || { [ -n "$active_pid" ] && kill -KILL "$active_pid" 2>/dev/null; } || true
    elif [ -n "$active_pid" ]; then
      kill -KILL "$active_pid" 2>/dev/null || true
    fi
    i=0
    while [ "$i" -lt 10 ]; do
      if [ -n "$active_pid" ] && ! pid_alive "$active_pid"; then
        wait "$active_pid" 2>/dev/null || true
        active_pid=""
      fi
      if [ -z "$active_pid" ] && { [ -z "$active_pgid" ] || ! kill -0 -- "-$active_pgid" 2>/dev/null; }; then
        break
      fi
      sleep 0.1
      i=$((i + 1))
    done
  fi
  if [ -n "$active_pid" ]; then
    wait "$active_pid" 2>/dev/null || true
  fi
  active_pid=""
  active_pgid=""
}

cleanup() {
  stop_active TERM
  if [ -n "$tmp_dir" ]; then
    cd "$repo_root" 2>/dev/null || true
    rm -rf -- "$tmp_dir"
    tmp_dir=""
  fi
}

on_signal() {
  local sig="$1"
  trap '' TERM INT HUP
  stop_active "$sig"
  if [ -n "$tmp_dir" ]; then
    cd "$repo_root" 2>/dev/null || true
    rm -rf -- "$tmp_dir"
    tmp_dir=""
  fi
  exec 9>&- 2>/dev/null || true
  trap - EXIT "$sig"
  kill "-$sig" $$
}

run_supervised() {
  local rc
  if command -v setsid >/dev/null 2>&1; then
    setsid "$@" 9>&- &
    active_pid=$!
    active_pgid="$active_pid"
  else
    "$@" 9>&- &
    active_pid=$!
    active_pgid=""
  fi
  if wait "$active_pid"; then
    rc=0
  else
    rc=$?
  fi
  active_pid=""
  active_pgid=""
  return "$rc"
}

trap cleanup EXIT
trap 'on_signal TERM' TERM
trap 'on_signal INT' INT
trap 'on_signal HUP' HUP

install_fingerprint() {
  node --input-type=commonjs -e '
const fs = require("node:fs");
const path = require("node:path");
const crypto = require("node:crypto");

const [root, modeTag, pmVersion, ...trackedList] = process.argv.slice(1);
const tracked = new Set(trackedList);
const skipDirs = new Set([
  ".git",
  "node_modules",
  "dist",
  ".wrangler",
  "coverage",
  ".deploy",
  "test-results",
  "playwright-report",
]);

const hash = crypto.createHash("sha256");
function add(value) {
  const buf = Buffer.isBuffer(value) ? value : Buffer.from(String(value), "utf8");
  hash.update(String(buf.length) + ":");
  hash.update(buf);
  hash.update("\0");
}

add("agent-check-install-v2");
add(modeTag);
add(process.version);
add(pmVersion);
for (const name of [...tracked].sort((a, b) => Buffer.compare(Buffer.from(a), Buffer.from(b)))) {
  add("TRACK");
  add(name);
}

function safeStat(p) {
  try {
    return fs.statSync(p);
  } catch {
    return null;
  }
}

function walk(dir, relPrefix, visitedDirs) {
  const entries = fs.readdirSync(dir, { withFileTypes: true });
  entries.sort((a, b) => Buffer.compare(Buffer.from(a.name), Buffer.from(b.name)));
  for (const entry of entries) {
    const full = path.join(dir, entry.name);
    const rel = relPrefix ? relPrefix + "/" + entry.name : entry.name;
    const lst = fs.lstatSync(full);
    if (lst.isDirectory()) {
      if (skipDirs.has(entry.name)) continue;
      const real = fs.realpathSync(full);
      if (!visitedDirs.has(real)) {
        visitedDirs.add(real);
        walk(full, rel, visitedDirs);
        visitedDirs.delete(real);
      }
    } else if (lst.isSymbolicLink()) {
      const target = fs.readlinkSync(full);
      let real = null;
      try {
        real = fs.realpathSync(full);
      } catch {
        real = null;
      }
      const tst = real ? safeStat(real) : null;
      if (tst && tst.isDirectory()) {
        if (skipDirs.has(entry.name)) continue;
        add("SLDIR");
        add(rel);
        add(target);
        if (!visitedDirs.has(real)) {
          visitedDirs.add(real);
          walk(full, rel, visitedDirs);
          visitedDirs.delete(real);
        } else {
          add("CYCLE");
          add(real);
        }
      } else if (tracked.has(entry.name)) {
        if (tst && tst.isFile()) {
          add("SLFILE");
          add(rel);
          add(target);
          add(fs.readFileSync(real));
        } else if (tst) {
          add("OTHER");
          add(rel);
          add(target);
        } else {
          add("SLFILE");
          add(rel);
          add(target);
          add("UNRESOLVED");
        }
      }
    } else if (tracked.has(entry.name)) {
      if (lst.isFile()) {
        add("FILE");
        add(rel);
        add(fs.readFileSync(full));
      } else {
        add("OTHER");
        add(rel);
      }
    }
  }
}

const rootVisited = new Set([fs.realpathSync(root)]);
walk(root, "", rootVisited);
process.stdout.write(hash.digest("hex") + "\n");
' -- "$repo_root" "npm-ci-include-dev" "$1" package.json package-lock.json npm-shrinkwrap.json .npmrc 9>&-
}

hash_file() {
  node --input-type=commonjs -e '
const fs = require("node:fs");
const crypto = require("node:crypto");
const data = fs.readFileSync(process.argv[1]);
process.stdout.write(crypto.createHash("sha256").update(data).digest("hex") + "\n");
' -- "$1" 9>&-
}

if [ -L node_modules ]; then
  echo "agent-check.sh: refusing symlinked node_modules" >&2
  exit 126
fi

pm_version="$(npm --version 9>&-)" || exit 126
want_hash="$(install_fingerprint "$pm_version")" || exit 126
meta_file="node_modules/.package-lock.json"
stamp_file="node_modules/.agent-check-install.stamp"
need_install=1
if [ -d node_modules ] && [ ! -L node_modules ] && [ -f "$meta_file" ] && [ ! -L "$meta_file" ] && ! { [ ! -x node_modules/.bin/tsc ] || [ ! -x node_modules/.bin/vitest ] || [ ! -x node_modules/.bin/wrangler ]; } && [ -f "$stamp_file" ] && [ ! -L "$stamp_file" ]; then
  tree_hash="$(hash_file "$meta_file")" || exit 126
  have_stamp="$(cat "$stamp_file" 2>/dev/null || true)"
  if [ "$have_stamp" = "$want_hash $tree_hash" ]; then
    need_install=0
  fi
fi

if [ "$need_install" -eq 1 ]; then
  rm -f -- "$stamp_file" "$stamp_file.tmp" "node_modules/.agent-check-lock.sha256" 2>/dev/null || true
  run_supervised npm ci --include=dev --no-audit --no-fund
  [ -d node_modules ] && [ ! -L node_modules ] && [ -f "$meta_file" ] && [ ! -L "$meta_file" ] || exit 126
  if [ ! -x node_modules/.bin/tsc ] || [ ! -x node_modules/.bin/vitest ] || [ ! -x node_modules/.bin/wrangler ]; then
    echo "agent-check.sh: required tool binary missing after install" >&2
    exit 126
  fi
  tree_hash="$(hash_file "$meta_file")" || exit 126
  rm -f -- "$stamp_file.tmp" 2>/dev/null || true
  printf '%s %s\n' "$want_hash" "$tree_hash" > "$stamp_file.tmp" || exit 126
  mv -f "$stamp_file.tmp" "$stamp_file" || exit 126
fi

run_supervised npm ls agents @modelcontextprotocol/client @modelcontextprotocol/server @modelcontextprotocol/sdk
run_supervised env WRANGLER_SEND_METRICS=false npm run cf-typegen
run_supervised npm run typecheck
run_supervised env WRANGLER_SEND_METRICS=false npm test
