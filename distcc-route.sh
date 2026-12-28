#!/usr/bin/env bash
# distcc-route.sh — opt-in build router for AcreetionOS.
#
# Why this exists:
#   local_server_build only ever talks to the local build box (192.168.0.240).
#   The US server (us.iso.acreetionos.org) is a bigger, mostly idle EPYC.
#   This wrapper picks a *healthy* server per build, runs the same flow as
#   local_server_build (tar workdir -> ssh -> container -> build.sh), and
#   sends the C wrapper compile through distcc with every healthy server as a
#   remote.  local_server_build itself is left untouched.
#
# Why containers:
#   Both machines run the same acreetionos-builder image (see Containerfile).
#   Identical toolchains on both ends keep distcc from rejecting the far side
#   over gcc drift, and the servers stay clean of archiso build deps.
#
# Why this laptop is in the middle:
#   US cannot reach 192.168.0.240 (LAN behind NAT, local nft drops non-LAN
#   TCP).  This machine can ssh into both, so when US is the build server and
#   the local server is still a healthy distcc remote, we open a reverse
#   tunnel (US 127.0.0.1:13632 -> local 192.168.0.240:3632) for the duration
#   of the build and tear it down on exit.  Local reaches US directly.
#
# Usage:
#   ./distcc-route.sh                  # make + ./build.sh on the chosen server
#   ./distcc-route.sh <cmd> [args...]  # run an explicit command in the container
#   ./distcc-route.sh --probe          # health table + routing decision only
#
# Env overrides:
#   MAX_LOAD_PER_CORE  (default 0.75)  load1 / nproc limit
#   MAX_TEMP_C         (default 80)    max sensor temp in C (skipped if no sensors)
#   MAX_SWAP_PCT       (default 50)    disk swap used % (zram is ignored)
#   FORCE_ROUTE        (local|us)      bypass health routing (testing only)
#
# SPDX-License-Identifier: GPL-3.0-or-later

set -euo pipefail

load_env() {
  local need=(
    LOCAL_SERVER_IP LOCAL_SERVER_PORT SUDO_LOCAL_SERVER SUDO_LOCAL_SERVER_PASSWORD
    US_SERVER_ADDRESS US_SERVER_PORT US_SERVER_USER US_SERVER_PASSWORD
  )
  local v missing=0
  for v in "${need[@]}"; do [[ -n "${!v:-}" ]] || missing=1; done
  if (( missing )); then
    if [[ -r "$HOME/.bashrc" ]]; then
      set +euo pipefail
      # why: creds and server addresses live in ~/.bashrc — read them, never
      # guess. Non-interactive shells don't source it on their own.
      # shellcheck disable=SC1090
      source "$HOME/.bashrc" >/dev/null 2>&1
      set -euo pipefail
    fi
  fi
  for v in "${need[@]}"; do
    if [[ -z "${!v:-}" ]]; then
      echo "distcc-route: $v is not set (checked env and ~/.bashrc)" >&2
      exit 1
    fi
  done
}

load_env

readonly IMAGE="acreetionos-builder:latest"
readonly DISTCCD_CONTAINER="acreetionos-distccd"
readonly DISTCC_PORT=3632
readonly TUNNEL_PORT=13632

readonly MAX_LOAD_PER_CORE="${MAX_LOAD_PER_CORE:-0.75}"
readonly MAX_TEMP_C="${MAX_TEMP_C:-80}"
readonly MAX_SWAP_PCT="${MAX_SWAP_PCT:-50}"
readonly FORCE_ROUTE="${FORCE_ROUTE:-}"

readonly LOCAL_USER="$SUDO_LOCAL_SERVER"
readonly US_USER="$US_SERVER_USER"
PROJECT_NAME="$(basename "$PWD")"
readonly PROJECT_NAME

# why: mirror local_server_build's ssh options for the legacy local box
# (ssh-rsa only, no host key persistence) and same host-key hygiene for US.
LOCAL_SSH_OPTS=(
  -o HostKeyAlgorithms=+ssh-rsa -o PubkeyAcceptedAlgorithms=+ssh-rsa
  -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null
  -o PubkeyAuthentication=no -o PreferredAuthentications=password
  -o ConnectTimeout=5 -o LogLevel=ERROR
)
US_SSH_OPTS=(
  -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null
  -o PubkeyAuthentication=no -o PreferredAuthentications=password
  -o ConnectTimeout=5 -o LogLevel=ERROR
)

log() {
  printf '%s [route] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >&2
}

local_ssh() {
  sshpass -p "$SUDO_LOCAL_SERVER_PASSWORD" ssh "${LOCAL_SSH_OPTS[@]}" \
    -p "$LOCAL_SERVER_PORT" "$LOCAL_USER@$LOCAL_SERVER_IP" "$@"
}
us_ssh() {
  sshpass -p "$US_SERVER_PASSWORD" ssh "${US_SSH_OPTS[@]}" \
    -p "$US_SERVER_PORT" "$US_USER@$US_SERVER_ADDRESS" "$@"
}

# Container runtime per server:
#   local -> docker (daemon healthy, image already built there)
#   us    -> podman (rootful). US's docker daemon cannot resolve Docker Hub
#            (systemd-resolved stub is wedged) and `docker load` of the ~500MB
#            image stalls indefinitely behind its crash-looping containers
#            (loader-playwright etc. restarting thousands of times). Podman
#            runs the exact same OCI image from the same tar in ~20s and does
#            not touch the running docker workloads. Same image, same flags.
runtime_for() {
  case "$1" in
    local) printf 'docker' ;;
    us)    printf 'podman' ;;
    *) echo "runtime_for: unknown server $1" >&2; return 1 ;;
  esac
}

# Run a container command on a server as root. Uses %q so arguments survive
# the remote shell intact (distcc --allow lists, container filters, etc.).
container_on() {
  local s=$1; shift
  local cmd rt
  rt=$(runtime_for "$s")
  printf -v cmd '%q ' "$rt" "$@"
  case "$s" in
    local) local_ssh "echo '$SUDO_LOCAL_SERVER_PASSWORD' | sudo -S $cmd" ;;
    us)    us_ssh "echo '$US_SERVER_PASSWORD' | sudo -S $cmd" ;;
  esac
}

# Same, but with a tty so long build output streams cleanly like
# local_server_build's ssh -tt.
container_on_tty() {
  local s=$1; shift
  local cmd rt
  rt=$(runtime_for "$s")
  printf -v cmd '%q ' "$rt" "$@"
  case "$s" in
    local)
      sshpass -p "$SUDO_LOCAL_SERVER_PASSWORD" ssh "${LOCAL_SSH_OPTS[@]}" -tt \
        -p "$LOCAL_SERVER_PORT" "$LOCAL_USER@$LOCAL_SERVER_IP" \
        "echo '$SUDO_LOCAL_SERVER_PASSWORD' | sudo -S $cmd"
      ;;
    us)
      sshpass -p "$US_SERVER_PASSWORD" ssh "${US_SSH_OPTS[@]}" -tt \
        -p "$US_SERVER_PORT" "$US_USER@$US_SERVER_ADDRESS" \
        "echo '$US_SERVER_PASSWORD' | sudo -S $cmd"
      ;;
  esac
}

remote_dir_for() {
  case "$1" in
    local) printf '/home/%s/builds/%s' "$LOCAL_USER" "$PROJECT_NAME" ;;
    us)    printf '/home/%s/builds/%s' "$US_USER" "$PROJECT_NAME" ;;
  esac
}

# ── health probe ────────────────────────────────────────────────────
# One SSH round trip per box. Prints key=value pairs.
# why disk-only swap: the local box's 4G zram is normally 100% full and
# that is not memory pressure — MemAvailable is reported for that instead.
PROBE_SCRIPT='
set -u
nproc=$(nproc 2>/dev/null || echo 0)
load1=$(cut -d" " -f1 /proc/loadavg 2>/dev/null || echo 0)
memavail_kb=$(awk "/^MemAvailable:/ {print \$2}" /proc/meminfo 2>/dev/null)
swap_total=0
swap_used=0
while read -r name type size used; do
  case "$type" in
    partition|file)
      case "$name" in
        /dev/zram*|/dev/zd*) ;;  # zram is ignored on purpose
        *) swap_total=$((swap_total + ${size:-0})); swap_used=$((swap_used + ${used:-0})) ;;
      esac
      ;;
  esac
done < <(swapon --show=NAME,TYPE,SIZE,USED --bytes --noheadings 2>/dev/null || true)
max_temp=$(LC_ALL=C sensors -u 2>/dev/null | awk "/temp[0-9]+_input:/ { v=\$2+0; if (v>0 && v<150 && v>m) m=v } END { if (m>0) printf \"%.1f\", m }")
printf "nproc=%s load1=%s memavail_kb=%s swap_total=%s swap_used=%s max_temp=%s\n" \
  "$nproc" "$load1" "${memavail_kb:-0}" "$swap_total" "$swap_used" "$max_temp"
'

declare -A S_PING S_NPROC S_LOAD S_TEMP S_SWAPTOT S_SWAPUSED S_MEMAVAIL S_OK S_LOADPC S_SWAPPCT S_REASONS S_HOST S_PINGTARGET

eval_server_config() {
  S_HOST[local]="$LOCAL_SERVER_IP"
  S_HOST[us]="$US_SERVER_ADDRESS"
  S_PINGTARGET[local]="$LOCAL_SERVER_IP"
  S_PINGTARGET[us]="$US_SERVER_ADDRESS"
  for s in local us; do
    S_PING[$s]=0; S_NPROC[$s]=0; S_LOAD[$s]=0
    S_TEMP[$s]=""; S_SWAPTOT[$s]=0; S_SWAPUSED[$s]=0; S_MEMAVAIL[$s]=0
    S_OK[$s]=0; S_LOADPC[$s]="n/a"; S_SWAPPCT[$s]="n/a"; S_REASONS[$s]=""
  done
}

probe_server() {
  local s=$1 out k v
  if ping -c 1 -W 2 "${S_PINGTARGET[$s]}" >/dev/null 2>&1; then
    S_PING[$s]=1
  else
    S_REASONS[$s]="ping failed"
    return 0
  fi
  if [[ $s == local ]]; then
    out=$(local_ssh "$PROBE_SCRIPT" 2>/dev/null) || { S_REASONS[$s]="ssh probe failed"; return 0; }
  else
    out=$(us_ssh "$PROBE_SCRIPT" 2>/dev/null) || { S_REASONS[$s]="ssh probe failed"; return 0; }
  fi
  while IFS='=' read -r k v; do
    case "$k" in
      nproc)       S_NPROC[$s]="${v:-0}" ;;
      load1)       S_LOAD[$s]="${v:-0}" ;;
      memavail_kb) S_MEMAVAIL[$s]="${v:-0}" ;;
      swap_total)  S_SWAPTOT[$s]="${v:-0}" ;;
      swap_used)   S_SWAPUSED[$s]="${v:-0}" ;;
      max_temp)    S_TEMP[$s]="${v:-}" ;;
    esac
  done < <(printf '%s\n' "$out" | tr ' ' '\n')
}

evaluate_server() {
  local s=$1 reasons=() ok=1 loadpc swappct
  if [[ ${S_REASONS[$s]} == "ping failed" || ${S_REASONS[$s]} == "ssh probe failed" ]]; then
    S_OK[$s]=0
    return 0
  fi
  if (( S_NPROC[$s] <= 0 )); then
    reasons+=("nproc unavailable"); ok=0
  fi
  if (( ok )); then
    loadpc=$(awk -v l="${S_LOAD[$s]}" -v n="${S_NPROC[$s]}" 'BEGIN{printf "%.2f", l/n}')
    S_LOADPC[$s]="$loadpc"
    if awk -v pc="$loadpc" -v m="$MAX_LOAD_PER_CORE" 'BEGIN{exit !(pc>m)}'; then
      reasons+=("load/core $loadpc > $MAX_LOAD_PER_CORE"); ok=0
    fi
    if [[ -n "${S_TEMP[$s]}" ]]; then
      if awk -v t="${S_TEMP[$s]}" -v m="$MAX_TEMP_C" 'BEGIN{exit !(t>m)}'; then
        reasons+=("temp ${S_TEMP[$s]}C > ${MAX_TEMP_C}C"); ok=0
      fi
    fi
    if (( S_SWAPTOT[$s] > 0 )); then
      swappct=$(( S_SWAPUSED[$s] * 100 / S_SWAPTOT[$s] ))
      S_SWAPPCT[$s]="$swappct"
      if (( swappct > MAX_SWAP_PCT )); then
        reasons+=("disk swap ${swappct}% > ${MAX_SWAP_PCT}%"); ok=0
      fi
    fi
  fi
  S_OK[$s]=$ok
  if (( ${#reasons[@]} > 0 )); then
    local IFS='; '
    S_REASONS[$s]="${reasons[*]}"
  fi
  return 0
}

print_server_line() {
  local s=$1 temp swap mem_gb state
  if [[ -z "${S_TEMP[$s]}" ]]; then temp="temp N/A (no sensors)"; else temp="temp ${S_TEMP[$s]}C"; fi
  if [[ "${S_SWAPPCT[$s]}" == "n/a" ]]; then swap="disk swap none"; else swap="disk swap ${S_SWAPPCT[$s]}%"; fi
  mem_gb=$(awk -v kb="${S_MEMAVAIL[$s]}" 'BEGIN{printf "%.1f", kb/1048576}')
  if [[ ${S_OK[$s]} == 1 ]]; then state="HEALTHY"; else state="UNHEALTHY (${S_REASONS[$s]})"; fi
  log "  ${s} (${S_HOST[$s]}): ping=$([[ ${S_PING[$s]} == 1 ]] && echo ok || echo FAIL) load=${S_LOAD[$s]}/${S_NPROC[$s]} (${S_LOADPC[$s]}/core) ${temp} ${swap} memavail=${mem_gb}G -> ${state}"
}

# ── image / repo / distccd management ───────────────────────────────
sync_repo() {
  local s=$1 rdir
  rdir=$(remote_dir_for "$s")
  # why: tar extraction overwrites files but never deletes ones removed from
  # the repo. The local server's mirror still had airootfs/usr/bin/wifi-connection
  # from before 3afbc66, which collided with the wifi-connection package during
  # pacstrap. Clear the mirror first so it matches this checkout exactly.
  # Keep the kernel-related entries us_build deliberately leaves on ssh-us.
  # why: same tar-over-ssh flow as local_server_build, only excluding build
  # artifacts so we don't ship an old work/ or out/ into the container.
  # zstd -1 instead of gzip: the repo is ~400MB and gzip -6 spent a full
  # minute of CPU per sync for no benefit over 1Gb LAN / WAN ssh.
  local clean_cmd
  clean_cmd="find '$rdir' -mindepth 1 -maxdepth 1 \
    ! -name 'linux-*' ! -name 'staging*' ! -name '*.tar.xz' \
    ! -name 'kernel-*-modules.tar.gz' ! -name 'dist' \
    -exec rm -rf -- {} +"
  # why sudo: a failed container build leaves work/ owned by root (mkarchiso
  # runs as root in the container). Plain rm as natalie can't clear it.
  if [[ $s == local ]]; then
    local_ssh "mkdir -p '$rdir' && echo '$SUDO_LOCAL_SERVER_PASSWORD' | sudo -S $clean_cmd" || return 1
    tar -I 'zstd -1' -cf - -C "$PWD" --exclude='./work' --exclude='./out' . | local_ssh "zstd -d | tar xf - -C '$rdir'"
  else
    us_ssh "mkdir -p '$rdir' && echo '$US_SERVER_PASSWORD' | sudo -S $clean_cmd" || return 1
    tar -I 'zstd -1' -cf - -C "$PWD" --exclude='./work' --exclude='./out' . | us_ssh "zstd -d | tar xf - -C '$rdir'"
  fi
}

stream_image_to_us() {
  # why not just docker build on US: US systemd-resolved is currently wedged
  # (127.0.0.53 stub times out), so dockerd on US cannot resolve Docker Hub to
  # pull archlinux:latest. The local box can, so build there and ship the
  # image over the same ssh path the repo sync uses.
  log "streaming $IMAGE local -> US"
  local_ssh "echo '$SUDO_LOCAL_SERVER_PASSWORD' | sudo -S docker save '$IMAGE'" \
    | gzip -1 \
    | us_ssh "cat > /tmp/acreetionos-builder.tar.gz"
  # podman load hangs on a stdin pipe the same way docker did with this
  # daemon; load from a file instead.
  us_ssh "gunzip -f /tmp/acreetionos-builder.tar.gz && echo '$US_SERVER_PASSWORD' | sudo -S podman load -i /tmp/acreetionos-builder.tar >/dev/null && rm -f /tmp/acreetionos-builder.tar"
}

ensure_image() {
  local s=$1 rdir
  if container_on "$s" image inspect "$IMAGE" >/dev/null 2>&1; then
    return 0
  fi
  if [[ $s == us ]]; then
    ensure_image local
    stream_image_to_us
    return 0
  fi
  log "image $IMAGE missing on local — syncing repo and building it"
  rdir=$(remote_dir_for "$s")
  sync_repo "$s"
  container_on "$s" build -t "$IMAGE" -f "$rdir/Containerfile" "$rdir"
}

prepare_resolv_conf() {
  # why: the build container runs with --network host, so it would inherit
  # the host's /etc/resolv.conf. US's systemd-resolved stub is dead, which
  # would break pacman inside the container. Bind-mount a known-good one.
  local s=$1 path
  local content='nameserver 9.9.9.9
nameserver 1.1.1.1
'
  case "$s" in
    local)
      path="/home/$LOCAL_USER/.cache/acreetion-resolv.conf"
      local_ssh "mkdir -p ~/.cache && printf '%s' '$content' > '$path'"
      ;;
    us)
      path="/home/$US_USER/.cache/acreetion-resolv.conf"
      us_ssh "mkdir -p ~/.cache && printf '%s' '$content' > '$path'"
      ;;
  esac
  printf '%s' "$path"
}

local_egress_ip() {
  # why: US distccd only allowlists the local server's public egress IP so
  # port 3632 is not world-open. NAT means it can move; ask the local box.
  local_ssh "curl -fsS --max-time 5 https://ifconfig.me 2>/dev/null || true" 2>/dev/null | tr -d '[:space:]' || true
}

remote_ids() {
  # why: the build container runs as root and chowns the ISO back; using this
  # laptop's uid/gid gave natalie:UNKNOWN (local server is 1000:1000, US is
  # 1001:1001, laptop gid is 1003). Ask the server where files are written.
  local s=$1 out
  if [[ $s == local ]]; then
    out=$(local_ssh 'printf "%s:%s" "$(id -u)" "$(id -g)"' 2>/dev/null) || out=""
  else
    out=$(us_ssh 'printf "%s:%s" "$(id -u)" "$(id -g)"' 2>/dev/null) || out=""
  fi
  if [[ $out =~ ^[0-9]+:[0-9]+$ ]]; then
    printf '%s' "$out"
  fi
}

ensure_distccd() {
  local s=$1
  ensure_image "$s"

  local -a allow_args
  if [[ $s == local ]]; then
    # local nft only accepts LAN/loopback on 3632 already; keep distccd tight too
    allow_args=(--allow 127.0.0.1 --allow 192.168.0.0/24)
  else
    local egress
    egress=$(local_egress_ip)
    if [[ -n "$egress" ]]; then
      allow_args=(--allow 127.0.0.1 --allow "$egress")
    else
      # fail open is bad, but distccd without --allow is world-open anyway;
      # be loud about it so it is not a silent hole.
      log "WARN: could not determine local server egress IP; US distccd will accept all sources"
      allow_args=()
    fi
  fi

  local have=""
  if [[ -n "$(container_on "$s" ps -q -f "name=^/${DISTCCD_CONTAINER}$" 2>/dev/null || true)" ]]; then
    have=$(container_on "$s" inspect -f '{{join .Config.Cmd " "}}' "$DISTCCD_CONTAINER" 2>/dev/null || true)
    local want="distccd ${allow_args[*]:-}"
    want="${want% }"
    if [[ "$have" == "$want" ]]; then
      return 0
    fi
    log "distccd on $s has stale args ($have); recreating"
    container_on "$s" rm -f "$DISTCCD_CONTAINER" >/dev/null
  fi

  log "starting distccd container on $s (allow: ${allow_args[*]:-ALL})"
  container_on "$s" run -d --name "$DISTCCD_CONTAINER" \
    --restart unless-stopped --network host \
    "$IMAGE" distccd "${allow_args[@]}" >/dev/null
}

# ── tunnel (laptop as intermediary: US -> local distccd) ────────────
TUNNEL_PID=""
cleanup() {
  if [[ -n "$TUNNEL_PID" ]]; then
    kill "$TUNNEL_PID" 2>/dev/null || true
    wait "$TUNNEL_PID" 2>/dev/null || true
  fi
}
trap cleanup EXIT

open_tunnel() {
  log "opening reverse tunnel via this laptop: US 127.0.0.1:$TUNNEL_PORT -> local ${LOCAL_SERVER_IP}:${DISTCC_PORT}"
  sshpass -p "$US_SERVER_PASSWORD" ssh -N \
    -o ExitOnForwardFailure=yes \
    -o ServerAliveInterval=15 -o ServerAliveCountMax=3 \
    "${US_SSH_OPTS[@]}" \
    -R "127.0.0.1:${TUNNEL_PORT}:${LOCAL_SERVER_IP}:${DISTCC_PORT}" \
    -p "$US_SERVER_PORT" "$US_USER@$US_SERVER_ADDRESS" &
  TUNNEL_PID=$!
  sleep 1
  if ! kill -0 "$TUNNEL_PID" 2>/dev/null; then
    log "ERROR: reverse tunnel failed to start"
    TUNNEL_PID=""
    exit 1
  fi
}

# ── main ────────────────────────────────────────────────────────────
PROBE_ONLY=0
if [[ "${1:-}" == "--probe" ]]; then
  PROBE_ONLY=1
  shift
fi

log "probing build servers (thresholds: load/core<=$MAX_LOAD_PER_CORE temp<=${MAX_TEMP_C}C disk swap<=${MAX_SWAP_PCT}%)"
eval_server_config
for s in local us; do
  probe_server "$s"
  evaluate_server "$s"
done
for s in local us; do
  print_server_line "$s"
done

ROUTE=""
if [[ -n "$FORCE_ROUTE" ]]; then
  log "WARN: FORCE_ROUTE=$FORCE_ROUTE set — bypassing health routing"
  case "$FORCE_ROUTE" in
    local) ROUTE=local ;;
    us)    ROUTE=us ;;
    *) log "ERROR: FORCE_ROUTE must be 'local' or 'us'"; exit 1 ;;
  esac
elif [[ ${S_OK[local]} == 1 ]]; then
  ROUTE=local
elif [[ ${S_OK[us]} == 1 ]]; then
  ROUTE=us
fi

if [[ -z "$ROUTE" ]]; then
  log "FATAL: no healthy build server — refusing to build on a hot/overloaded box"
  log "  local: ${S_REASONS[local]:-unknown}"
  log "  us:    ${S_REASONS[us]:-unknown}"
  exit 1
fi

if [[ $ROUTE == local ]]; then
  log "=== ROUTE: local (${S_HOST[local]}) — local preferred; US=$([[ ${S_OK[us]} == 1 ]] && echo healthy-remote || echo skipped-unhealthy) ==="
elif [[ ${S_OK[local]} == 1 ]]; then
  log "=== ROUTE: us (${S_HOST[us]}) — forced; local stays as distcc remote over laptop tunnel ==="
else
  log "=== ROUTE: us (${S_HOST[us]}) — local unhealthy, falling back to US ==="
fi

if (( PROBE_ONLY )); then
  exit 0
fi

# distccd on every healthy box; unhealthy boxes are never used as remotes.
if [[ ${S_OK[local]} == 1 ]]; then ensure_distccd local; fi
if [[ ${S_OK[us]} == 1 ]]; then ensure_distccd us; fi

# Build the distcc host list from healthy machines only.
declare -a hosts=()
JOBS=0
if [[ $ROUTE == local ]]; then
  hosts+=("127.0.0.1/${S_NPROC[local]}")
  JOBS=$(( JOBS + S_NPROC[local] ))
  if [[ ${S_OK[us]} == 1 ]]; then
    hosts+=("${S_HOST[us]}:${DISTCC_PORT}/${S_NPROC[us]}")
    JOBS=$(( JOBS + S_NPROC[us] ))
  fi
else
  hosts+=("127.0.0.1/${S_NPROC[us]}")
  JOBS=$(( JOBS + S_NPROC[us] ))
  if [[ ${S_OK[local]} == 1 ]]; then
    # US -> local only works through this laptop; open tunnel for this run.
    open_tunnel
    hosts+=("127.0.0.1:${TUNNEL_PORT}/${S_NPROC[local]}")
    JOBS=$(( JOBS + S_NPROC[local] ))
  fi
fi
DISTCC_HOSTS="${hosts[*]}"
log "distcc remotes: ${DISTCC_HOSTS} (make -j${JOBS})"

# Sync the workdir to the chosen server (same flow as local_server_build).
RDIR=$(remote_dir_for "$ROUTE")
log "syncing $PWD -> $ROUTE:$RDIR"
sync_repo "$ROUTE"

# Build container: host network so distcc sees 127.0.0.1:* on both ends,
# privileged because mkarchiso needs loop/squashfs mounts.
RESOLV_PATH=$(prepare_resolv_conf "$ROUTE")
HOST_IDS=$(remote_ids "$ROUTE") || HOST_IDS=""
if [[ -z "$HOST_IDS" ]]; then
  log "WARN: could not read remote uid:gid; ISO will stay root-owned"
  HOST_IDS="0:0"
fi
HOST_UID="${HOST_IDS%%:*}"
HOST_GID="${HOST_IDS##*:}"
log "running build container on $ROUTE"
container_on_tty "$ROUTE" run --rm --privileged --network host \
  -e "DISTCC_HOSTS=$DISTCC_HOSTS" \
  -e "DISTCC_VERBOSE=1" \
  -e "MAKE_JOBS=$JOBS" \
  -e "HOST_UID=$HOST_UID" -e "HOST_GID=$HOST_GID" \
  -v "$RESOLV_PATH:/etc/resolv.conf:ro" \
  -v "/home/$( [[ $ROUTE == local ]] && echo "$LOCAL_USER" || echo "$US_USER" )/builds:/builds" \
  -w "/builds/$PROJECT_NAME" \
  "$IMAGE" build "$@"
