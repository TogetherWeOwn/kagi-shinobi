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

set +m
active_pid=""
active_log=""
tmp_dir=""

read_proc_stat() {
  local f="$1" raw="" rest
  [ -r "$f" ] || return 1
  IFS= read -r -d "" raw < "$f" 2>/dev/null || [ -n "$raw" ] || return 1
  PROC_PID="${raw%% *}"
  rest="${raw##*) }"
  read -r PROC_STATE PROC_PPID _ _ _ _ _ _ _ _ _ _ _ _ _ _ _ _ _ PROC_START _ <<< "$rest"
  [ -n "${PROC_STATE:-}" ] && [ -n "${PROC_PPID:-}" ] && [ -n "${PROC_START:-}" ]
}

stop_active() {
  local sig="${1:-TERM}" i p ch cur qidx self_ok=0
  if [ -z "$active_pid" ]; then
    return 0
  fi
  if [ -r "/proc/$$/stat" ]; then
    self_ok=1
  fi
  if [ "$self_ok" -eq 0 ]; then
    kill "-$sig" "$active_pid" 2>/dev/null || true
    if [ "$sig" != "TERM" ]; then
      kill -TERM "$active_pid" 2>/dev/null || true
    fi
    i=0
    while [ "$i" -lt 30 ]; do
      kill -0 "$active_pid" 2>/dev/null || break
      sleep 0.1
      i=$((i + 1))
    done
    if kill -0 "$active_pid" 2>/dev/null; then
      kill -KILL "$active_pid" 2>/dev/null || true
      i=0
      while [ "$i" -lt 20 ]; do
        kill -0 "$active_pid" 2>/dev/null || break
        sleep 0.1
        i=$((i + 1))
      done
    fi
    wait "$active_pid" 2>/dev/null || true
    active_pid=""
    return 0
  fi

  declare -A seen_start=()
  declare -A signaled=()
  declare -A children=()
  declare -A states=()
  declare -A starts=()
  declare -A in_living=()
  local -a queue=() living=()
  local f

  scan_living() {
    children=()
    states=()
    starts=()
    in_living=()
    queue=()
    living=()
    for f in /proc/[0-9]*/stat; do
      read_proc_stat "$f" || continue
      states["$PROC_PID"]="$PROC_STATE"
      starts["$PROC_PID"]="$PROC_START"
      children["$PROC_PPID"]="${children["$PROC_PPID"]:-} $PROC_PID"
    done
    if [ -n "$active_pid" ]; then
      if [ -n "${starts[$active_pid]:-}" ]; then
        if [ -z "${seen_start[$active_pid]:-}" ]; then
          seen_start["$active_pid"]="${starts[$active_pid]}"
        fi
        if [ "${seen_start[$active_pid]}" = "${starts[$active_pid]}" ] && [ "${states[$active_pid]:-Z}" != "Z" ]; then
          queue+=("$active_pid")
          in_living["$active_pid"]=1
        fi
      fi
    fi
    for p in "${!seen_start[@]}"; do
      if [ -n "${in_living[$p]:-}" ]; then
        continue
      fi
      if [ "${starts[$p]:-}" = "${seen_start[$p]}" ] && [ "${states[$p]:-Z}" != "Z" ]; then
        queue+=("$p")
        in_living["$p"]=1
      fi
    done
    qidx=0
    while [ "$qidx" -lt "${#queue[@]}" ]; do
      cur="${queue[$qidx]}"
      qidx=$((qidx + 1))
      living+=("$cur")
      for ch in ${children["$cur"]:-}; do
        [ -n "${in_living[$ch]:-}" ] && continue
        [ -n "${starts[$ch]:-}" ] || continue
        if [ -n "${seen_start[$ch]:-}" ] && [ "${seen_start[$ch]}" != "${starts[$ch]}" ]; then
          continue
        fi
        seen_start["$ch"]="${starts[$ch]}"
        if [ "${states[$ch]:-Z}" != "Z" ]; then
          queue+=("$ch")
          in_living["$ch"]=1
        fi
      done
    done
  }

  scan_living
  for p in "${living[@]}"; do
    kill "-$sig" "$p" 2>/dev/null || true
    if [ "$sig" != "TERM" ]; then
      kill -TERM "$p" 2>/dev/null || true
    fi
    signaled["$p"]="${seen_start[$p]}"
  done

  i=0
  while [ "$i" -lt 30 ]; do
    scan_living
    if [ -n "$active_pid" ]; then
      if [ -z "${states[$active_pid]:-}" ] || [ "${states[$active_pid]}" = "Z" ] || [ "${starts[$active_pid]:-}" != "${seen_start[$active_pid]:-}" ]; then
        wait "$active_pid" 2>/dev/null || true
        active_pid=""
      fi
    fi
    for p in "${living[@]}"; do
      if [ "${signaled[$p]:-}" != "${seen_start[$p]}" ]; then
        kill "-$sig" "$p" 2>/dev/null || true
        if [ "$sig" != "TERM" ]; then
          kill -TERM "$p" 2>/dev/null || true
        fi
        signaled["$p"]="${seen_start[$p]}"
      fi
    done
    if [ -z "$active_pid" ] && [ "${#living[@]}" -eq 0 ]; then
      break
    fi
    sleep 0.1
    i=$((i + 1))
  done

  scan_living
  if [ -n "$active_pid" ] || [ "${#living[@]}" -gt 0 ]; then
    i=0
    while [ "$i" -lt 20 ]; do
      for p in "${living[@]}"; do
        kill -KILL "$p" 2>/dev/null || true
      done
      if [ -n "$active_pid" ]; then
        if [ -z "${states[$active_pid]:-}" ] || [ "${states[$active_pid]}" = "Z" ] || [ "${starts[$active_pid]:-}" != "${seen_start[$active_pid]:-}" ]; then
          wait "$active_pid" 2>/dev/null || true
          active_pid=""
        fi
      fi
      if [ -z "$active_pid" ] && [ "${#living[@]}" -eq 0 ]; then
        break
      fi
      sleep 0.1
      scan_living
      i=$((i + 1))
    done
  fi

  if [ -n "$active_pid" ]; then
    wait "$active_pid" 2>/dev/null || true
    active_pid=""
  fi
}

cleanup() {
  stop_active TERM
  if [ -n "$active_log" ]; then
    rm -f -- "$active_log"
    active_log=""
  fi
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
  if [ -n "$active_log" ]; then
    cat "$active_log" 2>/dev/null || true
    rm -f -- "$active_log"
    active_log=""
  fi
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
  "$@" &
  active_pid=$!
  if wait "$active_pid"; then
    rc=0
  else
    rc=$?
  fi
  active_pid=""
  return "$rc"
}

run_supervised_logged() {
  local log_path="$1" rc
  shift
  [ -n "$log_path" ] && [ ! -L "$log_path" ] || return 126
  : > "$log_path" || return 126
  active_log="$log_path"
  "$@" > "$log_path" 2>&1 &
  active_pid=$!
  if wait "$active_pid"; then
    rc=0
  else
    rc=$?
  fi
  active_pid=""
  cat "$log_path" 2>/dev/null || true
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

is_download_outage() {
  node --input-type=commonjs -e '
const fs = require("node:fs");
const [pm, logPath] = process.argv.slice(1);
const raw = fs.readFileSync(logPath, "utf8");
const clean = raw.replace(/\x1b\[[0-9;]*[A-Za-z]/g, "").replace(/\r\n?/g, "\n");
const lines = clean.split("\n").map((l) => l.replace(/^[\s\u2009]+/, ""));
if (pm === "npm") {
  const hardFail = /^npm (?:error|ERR!) code (?:EUSAGE|EJSONPARSE|EINTEGRITY|ENOLOCK|ERESOLVE|EOVERRIDE|E404|EBADENGINE|EBADPLATFORM|EISDIR|ENOENT)\s*$/;
  const outage = /^npm (?:error|ERR!) code (?:ECONNREFUSED|ECONNRESET|ETIMEDOUT|ESOCKETTIMEDOUT|ENOTFOUND|EAI_AGAIN|ENETUNREACH|EHOSTUNREACH|ECONNABORTED|EPIPE|FETCH_ERROR|E429|E500|E502|E503|E504)\s*$/;
  process.exit(!lines.some((l) => hardFail.test(l)) && lines.some((l) => outage.test(l)) ? 0 : 1);
}
if (pm === "pnpm") {
  const hasUpToDate = lines.some((l) => l === "Lockfile is up to date, resolution step is skipped");
  const hardFail = /(?:ERR_PNPM_OUTDATED_LOCKFILE|ERR_PNPM_NO_LOCKFILE|ERR_PNPM_BROKEN_LOCKFILE|ERR_PNPM_LOCKFILE_|ERR_PNPM_TARBALL_INTEGRITY|ERR_PNPM_NO_MATURE_MATCHING_VERSION|ERR_PNPM_INVALID_WORKSPACE|ERR_PNPM_BAD_PM_VERSION|ERR_PNPM_UNEXPECTED_PKG_NAME|ERR_PNPM_FETCH_404)/;
  const outage = /^(?:ERR_PNPM_FETCH_(?:429|500|502|503|504)|ERR_PNPM_META_FETCH_FAIL|ERR_PNPM_TARBALL_FETCH|ERR_PNPM_NO_OFFLINE_(?:TARBALL|META)|ECONNREFUSED|ECONNRESET|ETIMEDOUT|ESOCKETTIMEDOUT|ENOTFOUND|EAI_AGAIN|ENETUNREACH|EHOSTUNREACH|ECONNABORTED|ERR_SOCKET_TIMEOUT|FetchError:)/;
  process.exit(hasUpToDate && !lines.some((l) => hardFail.test(l)) && lines.some((l) => outage.test(l)) ? 0 : 1);
}
process.exit(1);
' -- "$1" "$2" 9>&-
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
  install_log="$lock_dir/$lock_key.install.log"
  if run_supervised_logged "$install_log" npm ci --include=dev --no-audit --no-fund; then
    install_rc=0
  else
    install_rc=$?
  fi
  if [ "$install_rc" -ne 0 ]; then
    if [ "$install_rc" -lt 128 ] && is_download_outage "npm" "$install_log"; then
      echo "agent-check.sh: package download/registry outage (exit $install_rc); exiting 126" >&2
      rm -f -- "$install_log"
      active_log=""
      exit 126
    fi
    rm -f -- "$install_log"
    active_log=""
    exit "$install_rc"
  fi
  rm -f -- "$install_log"
  active_log=""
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
