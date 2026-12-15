#!/usr/bin/env bash
#------------------------------------------------------------------------------
# cloudflared-container
# Menu-driven management tool for rootless cloudflared Podman Quadlet
# deployments created by cloudflared-container-setup.sh.
#
# Manages either the "prod" or "dev" instance, selected at runtime:
#   - prod: user "<base>-prod", unit cloudflared.service
#   - dev:  user "<base>-dev",  unit cloudflared-dev.service
#
# Must be run with sudo/root. Internally switches to the instance user's
# systemd --user session via XDG_RUNTIME_DIR so any sudoer can manage the
# container without needing to log in as that user directly.
#
# Usage:
#   sudo cloudflared-container
#------------------------------------------------------------------------------

set -euo pipefail

die() { echo "ERROR: $*" >&2; exit 1; }
info() { echo "INFO: $*" >&2; }
warn() { echo "WARN: $*" >&2; }

require_root() { [[ "${EUID}" -eq 0 ]] || die "Run as root: sudo cloudflared-container"; }

user_exists() { id "$1" >/dev/null 2>&1; }

user_uid() { id -u "$1"; }

user_home() { getent passwd "$1" | awk -F: '{print $6}'; }

iface_exists() { ip link show dev "$1" >/dev/null 2>&1; }

# Recover the container's interface name from its Quadlet .container
# file (written by create_quadlet_rootless() as
# "Network=pasta:-i,<iface>,--outbound-if4,<iface>"), without
# re-prompting the operator. Matches only the -i,<iface> token (stops
# at the next comma) so the --outbound-if4 repeat of the same
# interface doesn't get swept into the match. Used by action_upgrade to
# re-apply the same pasta network line after rewriting the image drop-in.
container_iface_from_container_file() {
  [[ -f "$CONTAINER_FILE" ]] || { warn "Container unit not found: ${CONTAINER_FILE}"; return 1; }
  local iface
  # grep -Eo exits non-zero when the pattern isn't found. Under
  # `set -o pipefail` that would otherwise kill this assignment (and,
  # without a guard at the call site, the whole script) before the
  # empty-check below ever runs -- add `|| true` so a genuine "not
  # found" is reported by that check instead of a silent script exit.
  iface="$(grep -Eo 'pasta:-i,[^,[:space:]]+' "$CONTAINER_FILE" 2>/dev/null | sed -E 's/^pasta:-i,//' | head -n1 || true)"
  if [[ -z "$iface" ]]; then
    warn "Could not determine the container's interface from ${CONTAINER_FILE} (no 'pasta:-i,<iface>' network line found)."
    return 1
  fi
  echo "$iface"
}

# Run systemctl --user for a given user, setting XDG_RUNTIME_DIR so that
# any sudo-privileged caller (not just the instance user itself) can
# reach that user's systemd --user session and manage the container.
user_systemctl() {
  local u="$1"; shift
  local uid; uid="$(user_uid "$u")"
  local runtime_dir="/run/user/${uid}"

  if [[ ! -d "$runtime_dir" ]]; then
    mkdir -p "$runtime_dir"
    chown "${uid}:${uid}" "$runtime_dir"
    chmod 0700 "$runtime_dir"
  fi

  sudo -u "$u" env XDG_RUNTIME_DIR="$runtime_dir" systemctl --user "$@"
}

# Run an arbitrary command as the instance user with XDG_RUNTIME_DIR set,
# e.g. for podman commands that talk to the user's rootless Podman socket.
user_run() {
  local u="$1"; shift
  local uid; uid="$(user_uid "$u")"
  local runtime_dir="/run/user/${uid}"
  local homedir; homedir="$(user_home "$u")"

  if [[ ! -d "$runtime_dir" ]]; then
    mkdir -p "$runtime_dir"
    chown "${uid}:${uid}" "$runtime_dir"
    chmod 0700 "$runtime_dir"
  fi

  sudo -H -u "$u" env XDG_RUNTIME_DIR="$runtime_dir" bash -lc "cd '$homedir' && $*"
}

# Check which transport protocol cloudflared's currently-registered
# tunnel connections actually negotiated, by reading "Registered
# tunnel connection ... protocol=<quic|http2>" lines from this boot's
# journal for unit $2 (as user $1). This reflects the real, live
# connections -- NOT cloudflared's own startup "connectivity
# pre-checks" summary (the "SUMMARY: Environment ready with degraded
# transport..." message), which Cloudflare's own docs describe as
# purely diagnostic and non-blocking: it can warn about a transport
# probe failure (e.g. to region2) even when every connection the
# tunnel actually registers ends up using QUIC. Only the per-connection
# "protocol=" field reflects what's really in use. Prints one line per
# distinct connection (deduplicated by connection ID, keeping the most
# recent registration if a connection re-registered) and warns loudly
# if any is not "quic". Returns 1 if any non-quic connection is found
# or none could be read at all, 0 if every connection found is quic.
check_tunnel_protocol() {
  local u="$1" unit="$2"
  local uid; uid="$(user_uid "$u")"
  local lines
  lines="$(sudo -u "$u" env XDG_RUNTIME_DIR="/run/user/${uid}" \
    journalctl --user -u "$unit" -b --no-pager 2>/dev/null | \
    grep -E 'Registered tunnel connection' || true)"

  if [[ -z "$lines" ]]; then
    warn "No 'Registered tunnel connection' log lines found for ${unit} yet -- cannot verify protocol (service may still be starting; try again in a few seconds)."
    return 1
  fi

  # Keep only the last registration line per connection= ID, in case a
  # connection dropped and re-registered during this boot.
  local parsed
  parsed="$(echo "$lines" | grep -oE 'connection=[^ ]+ event=[0-9]+ ip=[^ ]+ location=[^ ]+ protocol=[a-z0-9]+' | \
    awk -F'connection=| location=| protocol=' '{conn=$2; sub(/ .*/,"",conn); print conn"\t"$0}' | \
    sort -k1,1 -u)"

  if [[ -z "$parsed" ]]; then
    warn "Found 'Registered tunnel connection' lines for ${unit} but could not parse connection/protocol fields -- check journal format: journalctl --user -u ${unit} -b | grep 'Registered tunnel connection'"
    return 1
  fi

  local any_bad=0
  local rest location protocol
  while IFS=$'\t' read -r _conn_field rest; do
    [[ -n "$rest" ]] || continue
    location="$(echo "$rest" | grep -oE 'location=[^ ]+' | sed 's/^location=//')"
    protocol="$(echo "$rest" | grep -oE 'protocol=[a-z0-9]+' | sed 's/^protocol=//')"
    if [[ "$protocol" == "quic" ]]; then
      info "Tunnel connection OK: location=${location:-?} protocol=quic"
    else
      any_bad=1
      warn "Tunnel connection DEGRADED: location=${location:-?} protocol=${protocol:-unknown} (expected quic)"
    fi
  done <<<"$parsed"

  if [[ "$any_bad" -eq 1 ]]; then
    warn "${unit}: at least one tunnel connection is NOT using QUIC. Check firewall/UDP egress on port 7844 for the container's interface."
    return 1
  fi

  info "${unit}: all registered tunnel connections are using QUIC."
  return 0
}

# Print the host's own hostname exactly as set (full form, may include a
# domain) for the current instance: prod = hostname, dev = hostname-dev.
# Prints nothing if no usable hostname is available.
container_hostname_for_instance() {
  local host
  host="$(hostname 2>/dev/null || true)"
  [[ -n "$host" && "$host" != "localhost" && "$host" != "localhost.localdomain" ]] || return 0
  if [[ "$INSTANCE" == "dev" ]]; then
    echo "${host}-dev"
  else
    echo "$host"
  fi
}

# Try to auto-detect a sensible default base username by scanning for any
# existing "<base>-prod" or "<base>-dev" account with a Quadlet container
# file already in place. Falls back to "cloudflared" if nothing is found.
detect_base_user() {
  local pw_home pw_user

  for pw_home in $(getent passwd | awk -F: '{print $6}'); do
    pw_user="$(getent passwd | awk -F: -v h="$pw_home" '$6==h {print $1; exit}')"
    [[ -n "$pw_user" ]] || continue

    if [[ "$pw_user" == *-prod && -f "${pw_home}/.config/containers/systemd/cloudflared.container" ]]; then
      echo "${pw_user%-prod}"
      return 0
    fi
    if [[ "$pw_user" == *-dev && -f "${pw_home}/.config/containers/systemd/cloudflared-dev.container" ]]; then
      echo "${pw_user%-dev}"
      return 0
    fi
  done

  echo "cloudflared"
  return 0
}

# Prompt for the base username and prod/dev instance, then resolve the
# concrete user + unit/container names + Quadlet file paths for it.
# Called at startup and again from the "switch user/instance" menu item.
resolve_instance() {
  local detected_base
  detected_base="$(detect_base_user)"

  read -r -p "Base username for cloudflared [${detected_base}]: " BASE_USER
  BASE_USER="${BASE_USER:-$detected_base}"

  local inst_choice=""
  while [[ "$inst_choice" != "prod" && "$inst_choice" != "dev" ]]; do
    read -r -p "Manage which instance? [prod/dev] (default: prod): " inst_choice
    inst_choice="${inst_choice:-prod}"
    inst_choice="${inst_choice,,}"
    [[ "$inst_choice" == "prod" || "$inst_choice" == "dev" ]] || warn "Please enter 'prod' or 'dev'"
  done
  INSTANCE="$inst_choice"

  if [[ "$INSTANCE" == "prod" ]]; then
    CF_USER="${BASE_USER}-prod"
    UNIT_BASE="cloudflared"
    CONTAINER_NAME="cloudflared"
    IMAGE_DROPIN_NAME="40-image.conf"
    TOKEN_ENV_NAME="cloudflared.env"
  else
    CF_USER="${BASE_USER}-dev"
    UNIT_BASE="cloudflared-dev"
    CONTAINER_NAME="cloudflared-dev"
    IMAGE_DROPIN_NAME="40-image-dev.conf"
    TOKEN_ENV_NAME="cloudflared-dev.env"
  fi

  user_exists "$CF_USER" || die "User '${CF_USER}' does not exist on this system"

  QUADLET_DIR="$(user_home "$CF_USER")/.config/containers/systemd"
  DROPIN_DIR="${QUADLET_DIR}/${UNIT_BASE}.container.d"
  IMAGE_DROPIN="${DROPIN_DIR}/${IMAGE_DROPIN_NAME}"
  TOKEN_ENV_FILE="${DROPIN_DIR}/${TOKEN_ENV_NAME}"
  CONTAINER_FILE="${QUADLET_DIR}/${UNIT_BASE}.container"

  [[ -d "$QUADLET_DIR" ]] || die "Quadlet directory not found for ${CF_USER}: ${QUADLET_DIR}"
}

#------------------------------------------------------------------------------
# 1) Show cloudflared container status
#------------------------------------------------------------------------------
action_status() {
  echo
  info "== podman status (as user: ${CF_USER}) =="
  user_run "$CF_USER" "podman ps -a --filter name=${CONTAINER_NAME}" || warn "Failed to list podman containers"

  echo
  user_run "$CF_USER" "podman inspect ${CONTAINER_NAME} --format 'State: {{.State.Status}}  |  Started: {{.State.StartedAt}}  |  Image: {{.Config.Image}}'" 2>/dev/null || \
    warn "Could not inspect '${CONTAINER_NAME}' container (it may not be running)"

  echo
  info "== systemctl --user status ${UNIT_BASE}.service (as user: ${CF_USER}) =="
  user_systemctl "$CF_USER" status "${UNIT_BASE}.service" -l --no-pager || \
    warn "Could not read systemctl --user status for ${UNIT_BASE}.service"

  echo
  info "== Recent journal (last 30 lines) =="
  if user_systemctl "$CF_USER" list-units "${UNIT_BASE}.service" >/dev/null 2>&1; then
    sudo -u "$CF_USER" env XDG_RUNTIME_DIR="/run/user/$(user_uid "$CF_USER")" \
      journalctl --user -u "${UNIT_BASE}.service" -n 30 --no-pager 2>/dev/null || \
      warn "Could not read recent journal entries"
  else
    warn "${UNIT_BASE}.service unit not found; skipping journal output"
  fi

  echo
  info "== Tunnel connection protocol (live connections, not the startup pre-check) =="
  check_tunnel_protocol "$CF_USER" "${UNIT_BASE}.service" || \
    warn "Protocol check reported an issue -- see above."
}

#------------------------------------------------------------------------------
# 2) Restart the cloudflared container
#------------------------------------------------------------------------------
action_restart() {
  echo
  info "Restarting ${UNIT_BASE}.service for user: ${CF_USER}"
  user_systemctl "$CF_USER" restart "${UNIT_BASE}.service" || die "Failed to restart ${UNIT_BASE}.service"

  sleep 2
  info "Restart complete. Current status:"
  user_systemctl "$CF_USER" status "${UNIT_BASE}.service" -l --no-pager || true
}

#------------------------------------------------------------------------------
# 3) Stop the cloudflared container
#------------------------------------------------------------------------------
action_stop() {
  echo
  info "Stopping ${UNIT_BASE}.service for user: ${CF_USER}"
  user_systemctl "$CF_USER" stop "${UNIT_BASE}.service" || die "Failed to stop ${UNIT_BASE}.service"

  sleep 1
  info "Stop complete. Current status:"
  user_systemctl "$CF_USER" status "${UNIT_BASE}.service" -l --no-pager || true
}

#------------------------------------------------------------------------------
# 4) Start the cloudflared container
#------------------------------------------------------------------------------
action_start() {
  echo
  info "Starting ${UNIT_BASE}.service for user: ${CF_USER}"
  user_systemctl "$CF_USER" start "${UNIT_BASE}.service" || die "Failed to start ${UNIT_BASE}.service"

  sleep 2
  info "Start complete. Current status:"
  user_systemctl "$CF_USER" status "${UNIT_BASE}.service" -l --no-pager || true
}

# Ensure the Quadlet .container unit has a complete pasta Network= line:
#   Network=pasta:-i,<iface>,--outbound-if4,<iface>
# -i alone only controls what the container's own namespace sees; it
# does not pin pasta's host-side forwarding sockets to that interface
# -- without --outbound-if4, those sockets fall back to whatever the
# host's main routing table prefers (i.e. its default route), which
# can silently egress a different interface than the one the operator
# chose. --outbound-if6 is deliberately NOT added: pasta requires the
# named interface to have a genuinely usable (global, non-link-local)
# IPv6 address, and aborts the whole container start with "External
# interface not usable" if it only has the automatic fe80::/10
# link-local address -- the common case for an otherwise IPv4-only
# interface. Older installs (created before this fix, or before pasta
# networking existed at all) may have no Network= line, or an
# -i-only line missing the --outbound-if4 pinning -- both are
# corrected here. Called from action_upgrade so existing deployments
# get the fix without a full reinstall; also re-applies the existing
# line unchanged when it's already correct, so repeated upgrades are
# idempotent.
repair_pasta_network_line() {
  [[ -f "$CONTAINER_FILE" ]] || { warn "Container unit not found, skipping network fix: ${CONTAINER_FILE}"; return 0; }

  local existing_network_line
  existing_network_line="$(grep -E '^Network=pasta:' "$CONTAINER_FILE" 2>/dev/null || true)"

  local iface=""
  iface="$(container_iface_from_container_file 2>/dev/null || true)"

  if [[ -z "$iface" ]]; then
    if [[ -n "$existing_network_line" ]]; then
      info "Existing Network= line found (${existing_network_line}); leaving it as-is."
      return 0
    fi
    read -r -p "Enter the network interface the container should bind to [skip]: " iface
    [[ -n "$iface" ]] || { warn "No interface given; not adding a Network= line."; return 0; }
    iface_exists "$iface" || die "Interface not found: ${iface}"
  fi

  local desired_network_line="Network=pasta:-i,${iface},--outbound-if4,${iface}"
  if [[ "$existing_network_line" == "$desired_network_line" ]]; then
    info "Network= line already correct (${desired_network_line})."
    return 0
  fi

  info "Setting ${desired_network_line} in ${CONTAINER_FILE}"
  if [[ -n "$existing_network_line" ]]; then
    sed -i -E "s#^Network=pasta:.*#${desired_network_line}#" "$CONTAINER_FILE"
  else
    sed -i "/^Exec=/a ${desired_network_line}" "$CONTAINER_FILE"
  fi
}

# Ensure the Quadlet .container unit sets HostName= to the server's own
# hostname (dev instances: hostname-dev). Without it Podman uses the first
# 12 characters of the container ID, which cloudflared reports as the
# replica's hostname -- so the Cloudflare dashboard shows a random hex
# string instead of the server's name. Adds the line if missing, rewrites
# it if the server was renamed or it differs, and leaves it alone when it
# already matches, so repeated upgrades are idempotent. Called from
# action_upgrade so existing deployments pick it up without a reinstall.
repair_hostname_line() {
  [[ -f "$CONTAINER_FILE" ]] || { warn "Container unit not found, skipping hostname fix: ${CONTAINER_FILE}"; return 0; }

  local desired_host
  desired_host="$(container_hostname_for_instance)"
  if [[ -z "$desired_host" ]]; then
    warn "Could not determine this server's hostname; not changing HostName= in ${CONTAINER_FILE}."
    return 0
  fi

  local desired_line="HostName=${desired_host}"
  local existing_line
  existing_line="$(grep -E '^HostName=' "$CONTAINER_FILE" 2>/dev/null | head -n1 || true)"

  if [[ "$existing_line" == "$desired_line" ]]; then
    info "HostName= line already correct (${desired_line})."
    return 0
  fi

  info "Setting ${desired_line} in ${CONTAINER_FILE}"
  if [[ -n "$existing_line" ]]; then
    # Replace every HostName= line with the desired one (first match only
    # is kept if duplicates exist), avoiding sed-special characters in the
    # hostname by using awk.
    awk -v new="$desired_line" '
      /^HostName=/ { if (!done) { print new; done=1 } ; next }
      { print }
    ' "$CONTAINER_FILE" >"${CONTAINER_FILE}.tmp" && mv -f "${CONTAINER_FILE}.tmp" "$CONTAINER_FILE"
  else
    awk -v new="$desired_line" '
      { print }
      /^ContainerName=/ && !done { print new; done=1 }
    ' "$CONTAINER_FILE" >"${CONTAINER_FILE}.tmp" && mv -f "${CONTAINER_FILE}.tmp" "$CONTAINER_FILE"
  fi
  chown "${CF_USER}:${CF_USER}" "$CONTAINER_FILE"
  chmod 0600 "$CONTAINER_FILE"
}

# Ensure the Quadlet .container unit's Exec= line pins the tunnel
# transport to "--protocol quic". Installs created before this flag was
# added have no such option in their Exec= line at all; called from
# action_upgrade so existing deployments pick it up without a full
# uninstall/reinstall.
repair_exec_protocol_flag() {
  [[ -f "$CONTAINER_FILE" ]] || { warn "Container unit not found, skipping protocol flag fix: ${CONTAINER_FILE}"; return 0; }

  local existing_exec_line
  existing_exec_line="$(grep -E '^Exec=' "$CONTAINER_FILE" 2>/dev/null || true)"
  [[ -n "$existing_exec_line" ]] || { warn "No Exec= line found in ${CONTAINER_FILE}; skipping protocol flag fix."; return 0; }

  if [[ "$existing_exec_line" == *"--protocol"* ]]; then
    info "Exec= line already has a --protocol flag (${existing_exec_line}); leaving it as-is."
    return 0
  fi

  local desired_exec_line="${existing_exec_line/--no-autoupdate/--no-autoupdate --protocol quic}"
  if [[ "$desired_exec_line" == "$existing_exec_line" ]]; then
    # --no-autoupdate wasn't present to anchor on; append the flag right
    # after "Exec=tunnel" instead.
    desired_exec_line="${existing_exec_line/Exec=tunnel/Exec=tunnel --protocol quic}"
  fi

  info "Setting ${desired_exec_line} in ${CONTAINER_FILE}"
  sed -i -E "s#^Exec=.*#${desired_exec_line}#" "$CONTAINER_FILE"
}

#------------------------------------------------------------------------------
# 5) Upgrade the cloudflared container
#------------------------------------------------------------------------------
action_upgrade() {
  # Where the Image= line lives: the 40-image drop-in (Podman >= 5.0 installs)
  # or the main .container file (single-file installs made for older Podman,
  # whose Quadlet ignores drop-ins, e.g. Ubuntu 24.04's 4.9.3).
  local image_file=""
  if [[ -f "$IMAGE_DROPIN" ]]; then
    image_file="$IMAGE_DROPIN"
  elif [[ -f "$CONTAINER_FILE" ]] && grep -q '^Image=' "$CONTAINER_FILE"; then
    image_file="$CONTAINER_FILE"
  else
    die "Image setting not found: no ${IMAGE_DROPIN} and no Image= line in ${CONTAINER_FILE}"
  fi

  local current_tag=""
  # `|| true` guards against grep's non-zero "no match" exit under
  # `set -o pipefail` silently killing the script (see comment on
  # resolve_ipv4_addresses for the same failure mode).
  current_tag="$(grep -E '^Image=' "$image_file" 2>/dev/null | sed -E 's#^Image=docker\.io/cloudflare/cloudflared:##' || true)"

  echo
  info "Current image tag: ${current_tag:-unknown}"
  read -r -p "Enter the new cloudflared image tag (e.g., 2025.11.1) [latest]: " NEW_TAG
  NEW_TAG="${NEW_TAG:-latest}"

  # "latest" is a moving tag: pulling it again can fetch a newer build even
  # though the tag name is unchanged, so only warn about a repeat for
  # pinned (version) tags.
  if [[ "$NEW_TAG" == "$current_tag" && "$NEW_TAG" != "latest" ]]; then
    read -r -p "New tag matches the current tag (${current_tag}). Continue anyway? [y/N]: " confirm_same
    [[ "${confirm_same,,}" == "y" ]] || { info "Upgrade cancelled."; return 0; }
  fi

  local new_image="docker.io/cloudflare/cloudflared:${NEW_TAG}"

  info "Pulling new image as user ${CF_USER}: ${new_image}"
  user_run "$CF_USER" "podman pull '${new_image}'" || die "Failed to pull image: ${new_image}"

  if [[ "$image_file" == "$IMAGE_DROPIN" ]]; then
    info "Updating image drop-in: ${IMAGE_DROPIN}"
    {
      echo "[Container]"
      echo "Image=${new_image}"
      echo "Pull=never"
    } >"${IMAGE_DROPIN}"
    chown "${CF_USER}:${CF_USER}" "${IMAGE_DROPIN}"
    chmod 0600 "${IMAGE_DROPIN}"
  else
    info "Updating Image= in ${CONTAINER_FILE}"
    sed -i -E "s#^Image=.*#Image=${new_image}#" "$CONTAINER_FILE"
    grep -q '^Pull=' "$CONTAINER_FILE" || sed -i -E "/^Image=/a Pull=never" "$CONTAINER_FILE"
  fi

  repair_pasta_network_line
  repair_exec_protocol_flag
  repair_hostname_line

  info "Reloading systemd --user daemon for user: ${CF_USER}"
  user_systemctl "$CF_USER" daemon-reload || die "Failed to reload user daemon"

  echo
  read -r -p "Restart ${UNIT_BASE}.service now to apply the new image? [Y/n]: " do_restart
  do_restart="${do_restart:-y}"
  if [[ "${do_restart,,}" == "y" ]]; then
    user_systemctl "$CF_USER" restart "${UNIT_BASE}.service" || die "Failed to restart ${UNIT_BASE}.service after upgrade"
    sleep 2
    info "Upgrade complete. Current status:"
    user_systemctl "$CF_USER" status "${UNIT_BASE}.service" -l --no-pager || true
  else
    warn "Image updated but service not restarted. The old container keeps running the previous image until restarted."
  fi
}

#------------------------------------------------------------------------------
# 6) Change the tunnel token
#------------------------------------------------------------------------------
action_change_token() {
  [[ -f "$TOKEN_ENV_FILE" ]] || die "Token env file not found: ${TOKEN_ENV_FILE}"

  echo
  warn "The new token will be visible on screen while typing."
  read -r -p "Enter the new tunnel token: " NEW_TOKEN
  [[ -n "$NEW_TOKEN" ]] || die "Token cannot be empty"

  info "Updating token file: ${TOKEN_ENV_FILE}"
  cat >"${TOKEN_ENV_FILE}" <<EOF
TUNNEL_TOKEN=${NEW_TOKEN}
EOF
  chown "${CF_USER}:${CF_USER}" "${TOKEN_ENV_FILE}"
  chmod 0600 "${TOKEN_ENV_FILE}"

  info "Reloading systemd --user daemon for user: ${CF_USER}"
  user_systemctl "$CF_USER" daemon-reload || die "Failed to reload user daemon"

  echo
  read -r -p "Restart ${UNIT_BASE}.service now to apply the new token? [Y/n]: " do_restart
  do_restart="${do_restart:-y}"
  if [[ "${do_restart,,}" == "y" ]]; then
    user_systemctl "$CF_USER" restart "${UNIT_BASE}.service" || die "Failed to restart ${UNIT_BASE}.service after token change"
    sleep 2
    info "Token updated. Current status:"
    user_systemctl "$CF_USER" status "${UNIT_BASE}.service" -l --no-pager || true
  else
    warn "Token updated but service not restarted. The old token stays active until restarted."
  fi
}

#------------------------------------------------------------------------------
# 7) Reload the systemd --user daemon
#------------------------------------------------------------------------------
action_daemon_reload() {
  echo
  info "Running systemctl --user daemon-reload for user: ${CF_USER}"
  user_systemctl "$CF_USER" daemon-reload || die "Failed to reload user daemon"
  info "Daemon reload complete."
}

print_menu() {
  echo
  echo "=========================================="
  echo " cloudflared-container management (instance: ${INSTANCE}, user: ${CF_USER})"
  echo "=========================================="
  echo "  1) Show status"
  echo "  2) Restart container"
  echo "  3) Stop container"
  echo "  4) Start container"
  echo "  5) Upgrade container (change image tag, repair pasta network line, protocol flag and hostname)"
  echo "  6) Change tunnel token"
  echo "  7) Reload systemd --user daemon"
  echo "  8) Switch base username / prod-dev instance"
  echo "  q) Quit"
  echo
}

main() {
  require_root
  resolve_instance

  # Allow non-interactive one-shot invocation, still prompting first for
  # base username / instance:
  #   cloudflared-container status|restart|stop|start|upgrade|change-token|daemon-reload
  if [[ "${1:-}" != "" ]]; then
    case "${1}" in
      status)        action_status ;;
      restart)       action_restart ;;
      stop)          action_stop ;;
      start)         action_start ;;
      upgrade)       action_upgrade ;;
      change-token)  action_change_token ;;
      daemon-reload) action_daemon_reload ;;
      *) die "Unknown action: ${1}. Valid actions: status, restart, stop, start, upgrade, change-token, daemon-reload" ;;
    esac
    exit 0
  fi

  while true; do
    print_menu
    read -r -p "Select an option: " choice
    case "$choice" in
      1) action_status ;;
      2) action_restart ;;
      3) action_stop ;;
      4) action_start ;;
      5) action_upgrade ;;
      6) action_change_token ;;
      7) action_daemon_reload ;;
      8) resolve_instance ;;
      q|Q) info "Exiting."; exit 0 ;;
      *) warn "Invalid selection: ${choice}" ;;
    esac
  done
}

main "$@"
