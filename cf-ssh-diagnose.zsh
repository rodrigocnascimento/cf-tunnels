#!/usr/bin/env zsh
# cf-ssh-diagnose.zsh
# -----------------------------------------------------------------------------
# Read-only Cloudflare Tunnel + SSH (sshd) diagnostic (CFTUNNEL-020 zero-sudo):
#  - Never invokes sudo or any privilege-escalation tool.
#  - Discovers per-tunnel user systemd units (`systemctl --user`) and local
#    configs under ~/.cloudflared/zones/<zone>/<name>.yml, with a fallback to
#    non-systemd process inspection (pgrep/ps).
#  - Unreadable privileged checks (such as `sshd -T` for non-root) are reported
#    as explicit skipped checks; use `--expected-port` to specify the SSH port.
#  - Optional `--dump` writes a private (mode 600) redacted diagnostic summary;
#    never dumps credentials, secrets, PEM blocks, or full process arguments.
#
# Usage:
#   zsh cf-ssh-diagnose.zsh [--host FQDN] [--expected-port PORT] [--zone DOMAIN] [--tunnel NAME|ID] [--dump] [--verbose]
#
# Exit status: 0 (ok), 2 (critical failures)
# -----------------------------------------------------------------------------

set -o errexit
set -o pipefail
set -o nounset
setopt extended_glob

# ---------- UI ----------
autoload -U colors && colors
is_tty=1
[[ -t 1 ]] || is_tty=0
say() { print -r -- "$*"; }
c() { (( is_tty )) && print -nr -- "${(%)1}" || true; }
tag() {
  local color="$1" label="$2"
  shift 2
  if (( is_tty )); then
    print -nr -- "${(%):-%F{${color}}[${label}]%f }"
  else
    print -nr -- "[${label}] "
  fi
  say "$*"
}
ok()   { tag green OK "$@"; }
warn() { tag yellow WARN "$@"; }
fail() { tag red FAIL "$@"; }
info() { tag blue INFO "$@"; }
skip() { tag cyan SKIP "$@"; }

# ---------- args ----------
HOSTNAME_ARG=""
EXPECTED_PORT=""
ZONE_ARG=""
TUNNEL_ARG=""
DO_DUMP=0
VERBOSE=0

while (( $# )); do
  case "$1" in
    --host)            HOSTNAME_ARG="${2:-}"; shift 2;;
    --host=*)          HOSTNAME_ARG="${1#--host=}"; shift;;
    --expected-port)   EXPECTED_PORT="${2:-}"; shift 2;;
    --expected-port=*) EXPECTED_PORT="${1#--expected-port=}"; shift;;
    --zone)            ZONE_ARG="${2:-}"; shift 2;;
    --zone=*)          ZONE_ARG="${1#--zone=}"; shift;;
    --tunnel)          TUNNEL_ARG="${2:-}"; shift 2;;
    --tunnel=*)        TUNNEL_ARG="${1#--tunnel=}"; shift;;
    --dump)            DO_DUMP=1; shift;;
    --verbose)         VERBOSE=1; shift;;
    -h|--help) sed -n '1,22p' "$0"; exit 0;;
    *) warn "Unknown argument: $1"; shift;;
  esac
done

# ---------- private redacted dump ----------
DUMP_FILE=""
if (( DO_DUMP )); then
  umask 077
  DUMP_FILE="$(mktemp "${TMPDIR:-/tmp}/cf_ssh_diag_XXXXXX.log")"
  chmod 600 "$DUMP_FILE"
  info "Private redacted dump → $DUMP_FILE (mode 600)"
fi

redact() {
  sed -E \
    -e 's/(credentials-file:[[:space:]]*).*/\1REDACTED/gI' \
    -e 's/(--credentials-file[ =])[^[:space:]]+/\1REDACTED/gI' \
    -e 's/(--credentials-contents[ =])[^[:space:]]+/\1REDACTED/gI' \
    -e 's/(--token[ =])[^[:space:]]+/\1REDACTED/gI' \
    -e 's/(--token-file[ =])[^[:space:]]+/\1REDACTED/gI' \
    -e 's/(--origincert[ =])[^[:space:]]+/\1REDACTED/gI' \
    -e 's/("?(TunnelSecret|AccountTag|CF_API_TOKEN)"?[[:space:]]*[:=][[:space:]]*"?)[^",[:space:]]+/\1REDACTED/gI' \
    -e 's/(token=|authorization:[[:space:]]*Bearer[[:space:]]+)[[:alnum:]_.=-]+/\1REDACTED/gI' \
    -e '/-----BEGIN ARGO TUNNEL TOKEN-----/,/-----END ARGO TUNNEL TOKEN-----/c\REDACTED_TOKEN_BLOCK'
}

dump_text() {
  (( DO_DUMP )) || return 0
  local title="$1"
  shift || true
  print -r -- "==== $title ====" >> "$DUMP_FILE"
  if (( $# )); then
    print -r -- "$*" | redact >> "$DUMP_FILE"
  else
    cat | redact >> "$DUMP_FILE"
  fi
  print >> "$DUMP_FILE"
}

dump_cmd() {
  (( DO_DUMP )) || return 0
  local title="$1"
  shift || true
  print -r -- "==== $title ====" >> "$DUMP_FILE"
  "$@" 2>&1 | redact >> "$DUMP_FILE" || true
  print >> "$DUMP_FILE"
}

# ---------- helpers ----------
need() {
  local b="$1"
  if ! command -v "$b" >/dev/null 2>&1; then
    fail "Required binary not found: $b"
    exit 1
  fi
}
has() { command -v "$1" >/dev/null 2>&1; }

# ---------- requirements ----------
need zsh
need grep
need awk
need sed
need ssh
need ss
need cloudflared

USER_SYSTEMD_OK=0
if has systemctl; then
  if systemctl --user --no-ask-password --no-pager show --property=Version --value >/dev/null 2>&1; then
    USER_SYSTEMD_OK=1
  fi
fi
if (( USER_SYSTEMD_OK )); then
  info "Mode: user systemd available (systemctl --user, no sudo)"
else
  info "Mode: user systemd unavailable (using local config and process checks)"
fi

DNS_TOOL=""
if has dig; then DNS_TOOL="dig"
elif has host; then DNS_TOOL="host"
elif has getent; then DNS_TOOL="getent"
fi

dump_cmd "cloudflared --version" cloudflared --version

# ---------- sshd: port detection (zero elevation) ----------
detected_ports=()
if [[ -n "$EXPECTED_PORT" ]]; then
  info "Expected port (provided): $EXPECTED_PORT"
else
  SSHD_BIN=""
  if has sshd; then SSHD_BIN="sshd"
  elif [[ -x /usr/sbin/sshd ]]; then SSHD_BIN="/usr/sbin/sshd"
  fi

  if [[ -n "$SSHD_BIN" ]]; then
    ssht="$("$SSHD_BIN" -T 2>/dev/null || true)"
    if [[ -n "$ssht" ]]; then
      detected_ports=("${(@f)$(print -r -- "$ssht" | awk '/^port /{print $2}')}")
      dump_text "sshd -T (safe summary)" "$(print -r -- "$ssht" | grep -E '^(port|authorizedkeysfile|pubkeyauthentication|trustedusercakeys|passwordauthentication|strictmodes) ' || true)"
    else
      skip "Privileged sshd -T check unreadable without root (no sudo used); pass --expected-port <PORT> if sshd uses a non-default port."
    fi
  else
    skip "sshd binary not found on PATH or /usr/sbin/sshd."
  fi

  if (( ${#detected_ports[@]} )); then
    EXPECTED_PORT="${detected_ports[1]}"
    info "Expected port (inferred from sshd -T): $EXPECTED_PORT"
  else
    EXPECTED_PORT="22"
    info "Expected port (default): $EXPECTED_PORT"
  fi
fi

# ---------- cloudflared: discover user per-tunnel units and local configs ----------
CF_RUNNING=0
CF_UNIT=""
CF_CFG=""
typeset -a DISCOVERED_UNITS=()
typeset -a DISCOVERED_CFGS=()

# Build candidate unit/config list from user's ~/.cloudflared/zones/
ZONES_ROOT="${HOME}/.cloudflared/zones"
if [[ -d "$ZONES_ROOT" ]]; then
  if [[ -n "$ZONE_ARG" && -n "$TUNNEL_ARG" ]]; then
    local zc="${${ZONE_ARG:l}%.}"
    local candidate="${ZONES_ROOT}/${zc}/${TUNNEL_ARG}.yml"
    [[ -r "$candidate" ]] && DISCOVERED_CFGS+=("$candidate")
    DISCOVERED_UNITS+=("cloudflared@${zc}_${TUNNEL_ARG}.service")
  elif [[ -n "$ZONE_ARG" ]]; then
    local zc="${${ZONE_ARG:l}%.}"
    if [[ -d "${ZONES_ROOT}/${zc}" ]]; then
      for f in "${ZONES_ROOT}/${zc}"/*.yml(N); do
        [[ -r "$f" ]] || continue
        DISCOVERED_CFGS+=("$f")
        DISCOVERED_UNITS+=("cloudflared@${zc}_${${f:t}%.yml}.service")
      done
    fi
  else
    for f in "${ZONES_ROOT}"/*/*.yml(N); do
      [[ -r "$f" ]] || continue
      local zname="${f:h:t}"
      local tname="${${f:t}%.yml}"
      if [[ -n "$TUNNEL_ARG" && "$tname" != "$TUNNEL_ARG" ]]; then
        continue
      fi
      DISCOVERED_CFGS+=("$f")
      DISCOVERED_UNITS+=("cloudflared@${zname}_${tname}.service")
    done
  fi
fi

if (( USER_SYSTEMD_OK )); then
  # Also discover active user cloudflared@ units if none matched locally
  if (( ${#DISCOVERED_UNITS[@]} == 0 )); then
    local active_units
    active_units="$(systemctl --user --no-ask-password --no-pager --plain --no-legend list-units 'cloudflared@*.service' 2>/dev/null | awk '{print $1}' || true)"
    if [[ -n "$active_units" ]]; then
      DISCOVERED_UNITS=("${(@f)active_units}")
    fi
  fi

  local u ustate
  for u in "${DISCOVERED_UNITS[@]}"; do
    [[ -n "$u" ]] || continue
    ustate="$(systemctl --user --no-ask-password --no-pager show --property=ActiveState --value -- "$u" 2>/dev/null || printf 'unknown')"
    if [[ "$ustate" == "active" ]]; then
      CF_RUNNING=1
      [[ -n "$CF_UNIT" ]] || CF_UNIT="$u"
      ok "User unit active: $u (systemctl --user)"
    else
      info "User unit $u: state=$ustate"
    fi
    dump_text "user unit summary: $u" "$(systemctl --user --no-ask-password --no-pager show --property=Id,LoadState,ActiveState,SubState,UnitFileState -- "$u" 2>/dev/null || true)"
  done

  if (( ! CF_RUNNING )); then
    warn "No active user cloudflared@*.service unit detected in systemctl --user."
  fi
fi

# Non-systemd / fallback process check (safe summary only — never dumps raw args/tokens)
typeset -a CF_PIDS=()
if (( ! CF_RUNNING )); then
  if has pgrep; then
    CF_PIDS=("${(@f)$(pgrep -u "$EUID" -x cloudflared 2>/dev/null || true)}")
  else
    CF_PIDS=("${(@f)$(ps -u "$EUID" -o pid=,comm= 2>/dev/null | awk '$2 == "cloudflared" {print $1}' || true)}")
  fi
  if (( ${#CF_PIDS[@]} )); then
    CF_RUNNING=1
    ok "cloudflared process running for UID $EUID: PIDs ${CF_PIDS[*]}"
    dump_text "cloudflared process summary (redacted)" "UID=$EUID PIDs=${CF_PIDS[*]}"
  else
    fail "cloudflared is NOT running for UID $EUID."
  fi
fi

# Select config matching --host if multiple exist
if (( ${#DISCOVERED_CFGS[@]} )); then
  if [[ -n "$HOSTNAME_ARG" ]]; then
    local cfile
    for cfile in "${DISCOVERED_CFGS[@]}"; do
      if grep -qF "hostname: \"${HOSTNAME_ARG}\"" "$cfile" 2>/dev/null || grep -qF "hostname: ${HOSTNAME_ARG}" "$cfile" 2>/dev/null; then
        CF_CFG="$cfile"
        break
      fi
    done
  fi
  [[ -n "$CF_CFG" ]] || CF_CFG="${DISCOVERED_CFGS[1]}"
  ok "Selected local config: $CF_CFG"
elif [[ -r "${HOME}/.cloudflared/config.yml" ]]; then
  CF_CFG="${HOME}/.cloudflared/config.yml"
  ok "Selected fallback local config: $CF_CFG"
else
  warn "Could not locate a readable local cloudflared YAML configuration under ~/.cloudflared/."
fi

# ---------- ingress: safe local summary (hostname -> service only) ----------
typeset -A INGRESS
if [[ -n "$CF_CFG" ]]; then
  local_hostname=""
  while IFS= read -r line; do
    case "$line" in
      (#i)*hostname:*)
        local_hostname="${${${line#*hostname:}//[[:space:]]/}//\"/}"
        ;;
      (#i)*service:*)
        local service="${${${line#*service:}//[[:space:]]/}//\"/}"
        if [[ -n "$local_hostname" && -n "$service" ]]; then
          INGRESS[$local_hostname]="$service"
          local_hostname=""
        fi
        ;;
    esac
  done < "$CF_CFG"

  if (( ${#INGRESS[@]} )); then
    info "Ingress summary (hostname → service):"
    local ingress_summary=""
    for k v in "${(@kv)INGRESS}"; do
      say "  - $k  ->  $v"
      ingress_summary+="  - $k -> $v"$'\n'
    done
    dump_text "Ingress summary ($CF_CFG)" "$ingress_summary"
  else
    warn "Could not extract hostname/service pairs from $CF_CFG."
  fi

  if cloudflared tunnel ingress --help >/dev/null 2>&1; then
    if cloudflared tunnel --config "$CF_CFG" ingress validate >/dev/null 2>&1; then
      ok "Local ingress syntax valid ($CF_CFG)."
    else
      warn "cloudflared ingress validate reported an issue for $CF_CFG."
    fi
  fi
fi

# ---------- sshd: process and listening port ----------
if pgrep -x sshd >/dev/null 2>&1 || ps -eo comm= 2>/dev/null | grep -q '^sshd$'; then
  ok "sshd process detected."
else
  fail "sshd process NOT detected."
fi

listen_line="$(ss -lnt 2>/dev/null | grep -E ":${EXPECTED_PORT}[[:space:]]" || true)"
dump_text "ss -lnt (port ${EXPECTED_PORT})" "${listen_line:-not listening}"
if [[ -n "$listen_line" ]]; then
  ok "TCP port ${EXPECTED_PORT} is listening (ss -lnt)."
else
  fail "TCP port ${EXPECTED_PORT} NOT found in listening state (ss -lnt)."
fi

# ---------- Hostname DNS (read-only) ----------
cname=""
if [[ -n "$HOSTNAME_ARG" ]]; then
  info "Hostname DNS: $HOSTNAME_ARG"
  case "$DNS_TOOL" in
    dig)
      cname="$(dig +short CNAME "$HOSTNAME_ARG" 2>/dev/null | tr -d '\r' || true)"
      arec="$(dig +short A "$HOSTNAME_ARG" 2>/dev/null | tr -d '\r' || true)"
      dump_text "DNS summary ($HOSTNAME_ARG)" "CNAME=${cname:-none} A=${arec:-none}"
      if [[ -n "$cname" ]]; then
        say "  CNAME: $cname"
        if [[ "$cname" == *".cfargotunnel.com." ]]; then ok "CNAME points to cfargotunnel.com (expected)."
        else warn "CNAME does not point to cfargotunnel.com"; fi
      elif [[ -n "$arec" ]]; then
        warn "No CNAME; A record found: $arec"
      else
        warn "No CNAME/A records visible."
      fi
      ;;
    host)
      dump_cmd "host $HOSTNAME_ARG" host "$HOSTNAME_ARG"
      host "$HOSTNAME_ARG" || warn "'host' could not resolve."
      ;;
    getent)
      dump_cmd "getent ahosts $HOSTNAME_ARG" getent ahosts "$HOSTNAME_ARG"
      getent ahosts "$HOSTNAME_ARG" || warn "'getent ahosts' failed."
      ;;
    *)
      warn "No dig/host/getent available to inspect DNS."
      ;;
  esac
fi

# ---------- Minimal local TCP check ----------
if has nc; then
  if nc -z 127.0.0.1 "$EXPECTED_PORT" >/dev/null 2>&1; then
    ok "Local TCP check: 127.0.0.1:$EXPECTED_PORT reachable."
  else
    warn "Local TCP check: 127.0.0.1:$EXPECTED_PORT unreachable."
  fi
fi

# ---------- Ingress validation vs expected port ----------
if [[ -n "$HOSTNAME_ARG" && -n "${INGRESS[$HOSTNAME_ARG]:-}" ]]; then
  svc="${INGRESS[$HOSTNAME_ARG]}"
  if [[ "$svc" == "ssh://localhost:${EXPECTED_PORT}" || "$svc" == "ssh://127.0.0.1:${EXPECTED_PORT}" ]]; then
    ok "Ingress $HOSTNAME_ARG → $svc (port matches expected SSH port)."
  elif [[ "$svc" == ssh://* ]]; then
    warn "Ingress uses ssh:// but target differs: $svc (expected port :$EXPECTED_PORT)."
  elif [[ "$svc" == tcp://* ]]; then
    warn "Ingress uses tcp://; works, but ssh:// is recommended for SSH."
  else
    fail "Ingress $HOSTNAME_ARG points to $svc (not ssh://localhost:$EXPECTED_PORT)."
  fi
elif [[ -n "$HOSTNAME_ARG" ]]; then
  warn "Ingress: hostname $HOSTNAME_ARG not found in selected config."
fi

# ---------- Summary ----------
say ""
c "%F{cyan}==== SUMMARY ====%f"; say ""
CRIT=0

(( CF_RUNNING )) && ok "cloudflared: running" || { fail "cloudflared: NOT running"; CRIT=1; }
if pgrep -x sshd >/dev/null 2>&1 || ps -eo comm= 2>/dev/null | grep -q '^sshd$'; then
  ok "sshd: running"
else
  fail "sshd: NOT running"; CRIT=1
fi
if [[ -n "$listen_line" ]]; then
  ok "sshd port: $EXPECTED_PORT (listening)"
else
  fail "sshd port: $EXPECTED_PORT NOT found"; CRIT=1
fi

say ""
if (( DO_DUMP )); then info "Private redacted dump saved to $DUMP_FILE"; fi
if (( CRIT )); then fail "There are critical failures above."; exit 2; else ok "Diagnostic complete."; exit 0; fi
