#!/usr/bin/env bash
set -euo pipefail

[[ -z "${_CFTUNNEL_SERVICE_OPS_LOADED:-}" ]] || return 0
_CFTUNNEL_SERVICE_OPS_LOADED=1

# CFTUNNEL-020 operational CLI service boundary (ROOT-006–012, 018, 030–038).
# Sourcing this module performs no discovery, manager call or write.
# Requires: common.sh, zone.sh, service.sh, service-install.sh,
# service-probe.sh, service-readiness.sh.

service_ops_reject_wrong_user() {
	if [[ "$EUID" -eq 0 ]]; then
		service_error wrong_user
		return 1
	fi
	if [[ -n "${RUN_USER:-}" ]]; then
		local selected_uid
		selected_uid="$(id -u -- "$RUN_USER" 2>/dev/null)" || { service_error wrong_user; return 1; }
		[[ "$selected_uid" == "$EUID" ]] || { service_error wrong_user; return 1; }
	fi
}

service_ops_ensure_paths() {
	service_ops_reject_wrong_user || return 1
	if [[ "${CFTUNNEL_SERVICE_UID:-}" == "$EUID" && -n "${CFTUNNEL_SERVICE_STATE_DIR:-}" && -n "${CFTUNNEL_SERVICE_TEMPLATE:-}" ]]; then
		return 0
	fi
	service_resolve_paths >/dev/null
}

# Read-only lookup of the installed cloudflared path from the validated
# ownership record. Falls back cleanly (returns 1) when not yet installed.
service_ops_recorded_cloudflared() {
	local record dep
	service_ops_ensure_paths >/dev/null 2>&1 || return 1
	record="$(service_install_record_path 2>/dev/null)" || return 1
	[[ -f "$record" && ! -L "$record" ]] || return 1
	service_install_record_validate "$record" >/dev/null 2>&1 || return 1
	dep="$(jq -r '.dependency.path // ""' -- "$record" 2>/dev/null)" || return 1
	[[ -n "$dep" && -x "$dep" && ! -d "$dep" ]] || return 1
	printf '%s\n' "$dep"
}

service_ops_format_blocker_reason() {
	case "${1:-unknown}" in
	unsupported_platform)
		printf 'this host or directory layout is not supported by the user systemd backend\n' ;;
	wrong_user)
		printf 'run cftunnel as your own regular user, never as root or with a foreign RUN_USER\n' ;;
	user_manager_unavailable)
		printf 'no usable user systemd manager/session bus for UID %s (check XDG_RUNTIME_DIR and user@%s.service)\n' "$EUID" "$EUID" ;;
	linger_required)
		printf 'user lingering is disabled for UID %s; run the installer or enable lingering via loginctl enable-linger %s (or host administration)\n' "$EUID" "$EUID" ;;
	linger_unknown)
		printf 'user lingering state could not be verified via loginctl for UID %s\n' "$EUID" ;;
	template_missing)
		printf 'user systemd template is missing (%s); run ./install.sh\n' "${CFTUNNEL_SERVICE_TEMPLATE:-~/.config/systemd/user/cloudflared@.service}" ;;
	template_conflict)
		printf 'user systemd template conflicts with the installation ownership record; inspect or reinstall cftunnel\n' ;;
	launcher_missing)
		printf 'packaged connector launcher is missing; reinstall cftunnel\n' ;;
	dependency_missing)
		printf 'recorded cloudflared executable is missing or not executable; reinstall cftunnel\n' ;;
	hardening_unsupported)
		printf 'mandatory user-service hardening directives are not supported on this host\n' ;;
	hardening_unknown)
		printf "effective hardening has not been verified for this host/template; run 'cftunnel service check --refresh'\n" ;;
	journal_unavailable)
		printf 'own-user journal access is unavailable; configure persistent user journal storage on this host\n' ;;
	journal_unknown)
		printf "own-user journal access has not been verified for this host/template; run 'cftunnel service check --refresh'\n" ;;
	legacy_conflict)
		printf 'a legacy system-level cloudflared unit is active or boot-enabled for a managed tunnel; retire it before cutover\n' ;;
	legacy_state_unknown)
		printf 'legacy system-manager state could not be queried; refusing cutover while conflict state is unknown\n' ;;
	migration_incomplete)
		printf 'an incomplete installation or migration transaction is pending recovery\n' ;;
	*)
		printf 'user-service prerequisite blocked (%s)\n' "${1:-unknown}" ;;
	esac
}

# Non-fatal structured activity logging for safe user-manager / prerequisite
# failures (ROOT-045). Never logs secrets, never blocks the caller, and never
# pollutes stdout.
service_ops_emit_failure_event() {
	local reason="${1:-unknown}" operation="${2:-${cmd:-service}}"
	[[ -n "${SCRIPT_DIR:-}" && -x "$SCRIPT_DIR/run.sh" ]] || return 0
	[[ "${CFTUNNEL_SKIP_SERVICE_ACTIVITY:-0}" != "1" ]] || return 0
	local -a args=(log write --type systemd --level error --message "user-service prerequisite blocked: $reason" --operation "$operation")
	[[ -z "${ZONE:-}" ]] || args+=(--zone "$ZONE")
	CFTUNNEL_SKIP_MAIN="" CFTUNNEL_SKIP_SERVICE_ACTIVITY=1 "$SCRIPT_DIR/run.sh" "${args[@]}" >/dev/null 2>&1 || true
}

# Full startup readiness gate for mutations that create, start, or restart a
# connector (ROOT-012, ROOT-030, ROOT-032, ROOT-034). Read-only: never enables
# lingering, never creates probe units, never falls back to system manager.
service_ops_require_start_readiness() {
	need jq
	local readiness ready reason blockers
	readiness="$(service_readiness_collect)" || die "could not evaluate user-service readiness"
	ready="$(jq -r '.ready' <<< "$readiness")"
	if [[ "$ready" == true ]]; then
		# service_readiness_collect ran in a subshell; populate parent-shell
		# service path/UID globals before subsequent service_user_command calls.
		service_ops_ensure_paths || return 1
		return 0
	fi
	reason="$(jq -r '.reason // "unknown"' <<< "$readiness")"
	blockers="$(jq -r '.blockers | join(", ")' <<< "$readiness")"
	service_ops_emit_failure_event "$reason" "${cmd:-service}"
	echo "error: user systemd service backend is not ready (${reason}): $(service_ops_format_blocker_reason "$reason")" >&2
	if [[ -n "$blockers" && "$blockers" != "$reason" ]]; then
		echo "       blockers: $blockers" >&2
	fi
	echo "       Run 'cftunnel service check' for full diagnostics." >&2
	return 1
}

# Action-specific readiness gate for stopping/removing an existing unit
# (ROOT-018, ROOT-033, ROOT-034). Does NOT require startup-only prerequisites
# such as lingering, hardening probe cache, or a valid replacement binary.
service_ops_require_stop_readiness() {
	local unit="${1:-}" record state
	service_ops_reject_wrong_user || { service_ops_emit_failure_event wrong_user "${cmd:-service}"; die "$(service_ops_format_blocker_reason wrong_user)"; }
	service_validate_unit "$unit" || die "invalid systemd unit identity: '$unit'"
	service_ops_ensure_paths || { service_ops_emit_failure_event unsupported_platform "${cmd:-service}"; die "$(service_ops_format_blocker_reason unsupported_platform)"; }
	if [[ "$(service_manager_state)" != available ]]; then
		service_ops_emit_failure_event user_manager_unavailable "${cmd:-service}"
		die "$(service_ops_format_blocker_reason user_manager_unavailable)"
	fi
	record="$(service_install_record_path)" || die "could not resolve installation ownership record path"
	if [[ -e "$record" || -L "$record" ]]; then
		service_install_record_validate "$record" || die "installation ownership record is corrupt; refusing destructive service action"
		state="$(service_install_unit_effective_state "$unit" "$CFTUNNEL_SERVICE_TEMPLATE")" || state=unknown
		case "$state" in
		owned | missing) ;;
		unmanaged) die "unit '$unit' is loaded from an unmanaged unit file; refusing to stop or disable it" ;;
		conflicting) die "unit '$unit' has conflicting drop-ins, generator source, or template permissions; refusing to modify it" ;;
		*) die "could not verify effective ownership for unit '$unit' (state: $state)" ;;
		esac
	fi
}

# Locked helper: atomically record a user unit in ownership.json so the
# packaged launcher (libexec/run-tunnel.sh) authorizes its startup.
service_ops_record_unit_locked() {
	local unit="$1" config="$2" record dir tmp next
	[[ "${CFTUNNEL_INSTALL_LOCK_PID:-}" == "$BASHPID" ]] || { service_error lock_required; return 1; }
	service_validate_unit "$unit" || return 1
	local instance="${unit#cloudflared@}"
	service_config_path_allowed "${instance%.service}" "$config" || return 1
	record="$(service_install_record_path)" || return 1
	[[ -f "$record" && ! -L "$record" ]] || { service_error missing_record; return 1; }
	service_install_record_validate "$record" || return 1
	dir="${record%/*}"
	umask 077
	tmp="$(mktemp "$dir/.ownership-unit.XXXXXX")" || return 1
	if ! next="$(jq --arg unit "$unit" --arg config "$config" '
		.units = (([.units[] | select(.unit != $unit)] + [{manager:"user",unit:$unit,config:$config}]) | sort_by(.unit))
	' -- "$record")"; then
		rm -f -- "$tmp"
		return 1
	fi
	printf '%s\n' "$next" > "$tmp" || { rm -f -- "$tmp"; return 1; }
	chmod 600 -- "$tmp" || { rm -f -- "$tmp"; return 1; }
	service_install_record_validate "$tmp" || { rm -f -- "$tmp"; return 1; }
	sync -f "$tmp" || { rm -f -- "$tmp"; return 1; }
	mv -fT -- "$tmp" "$record" || { rm -f -- "$tmp"; return 1; }
	sync -f "$dir" || return 1
}

service_ops_record_unit() {
	local unit="${1:-}" config="${2:-}"
	service_ops_ensure_paths || return 1
	service_install_with_lock service_ops_record_unit_locked "$unit" "$config"
}

service_ops_unrecord_unit_locked() {
	local unit="$1" record dir tmp next
	[[ "${CFTUNNEL_INSTALL_LOCK_PID:-}" == "$BASHPID" ]] || { service_error lock_required; return 1; }
	service_validate_unit "$unit" || return 1
	record="$(service_install_record_path)" || return 1
	if [[ ! -e "$record" && ! -L "$record" ]]; then
		return 0
	fi
	service_install_record_validate "$record" || return 1
	dir="${record%/*}"
	umask 077
	tmp="$(mktemp "$dir/.ownership-unit.XXXXXX")" || return 1
	if ! next="$(jq --arg unit "$unit" '.units = [.units[] | select(.unit != $unit)]' -- "$record")"; then
		rm -f -- "$tmp"
		return 1
	fi
	printf '%s\n' "$next" > "$tmp" || { rm -f -- "$tmp"; return 1; }
	chmod 600 -- "$tmp" || { rm -f -- "$tmp"; return 1; }
	service_install_record_validate "$tmp" || { rm -f -- "$tmp"; return 1; }
	sync -f "$tmp" || { rm -f -- "$tmp"; return 1; }
	mv -fT -- "$tmp" "$record" || { rm -f -- "$tmp"; return 1; }
	sync -f "$dir" || return 1
}

service_ops_unrecord_unit() {
	local unit="${1:-}"
	service_ops_ensure_paths || return 1
	service_install_with_lock service_ops_unrecord_unit_locked "$unit"
}

# Read-only unit snapshot for inventory/status/health. Never treats an
# unreachable user manager as "inactive", "disabled", or "not-found".
service_ops_unit_snapshot() {
	local unit="${1:-}"
	need jq
	if ! service_validate_unit "$unit" >/dev/null 2>&1; then
		jq -cn --arg unit "$unit" \
			'{manager:"user",unit:$unit,status:"unknown",load_state:null,active_state:null,sub_state:null,boot_state:"unknown",main_pid:null,reason:"invalid_unit"}'
		return 0
	fi
	if service_ops_ensure_paths >/dev/null 2>&1; then
		service_unit_snapshot "$unit"
		return 0
	fi
	jq -cn --arg unit "$unit" \
		'{manager:"user",unit:$unit,status:"unavailable",load_state:null,active_state:null,sub_state:null,boot_state:"unavailable",main_pid:null,reason:"user_manager_unavailable"}'
}

# Accurate boot-readiness warnings (ROOT-036). Read-only: never enables linger.
# Arguments: zero or more observed unit boot_state values.
service_ops_boot_warnings_json() {
	need jq
	local warnings='[]' linger="unknown" state has_runtime_only=false
	if service_ops_ensure_paths >/dev/null 2>&1; then
		linger="$(service_linger_state)"
	fi
	case "$linger" in
	enabled) ;;
	disabled)
		warnings="$(jq -c '. + ["User lingering is disabled; enabled user services will not start before login or survive after logout."]' <<< "$warnings")"
		;;
	*)
		warnings="$(jq -c '. + ["User lingering state is unknown; boot persistence cannot be confirmed."]' <<< "$warnings")"
		;;
	esac
	for state in "$@"; do
		case "$state" in
		enabled-runtime | linked-runtime) has_runtime_only=true ;;
		esac
	done
	if [[ "$has_runtime_only" == true ]]; then
		warnings="$(jq -c '. + ["One or more services are enabled only for this boot (runtime-only) and will not start after a reboot."]' <<< "$warnings")"
	fi
	printf '%s\n' "$warnings"
}

service_ops_verify_active() {
	local unit="${1:-}" snap status
	service_ops_ensure_paths || return 1
	snap="$(service_unit_snapshot "$unit")" || return 1
	status="$(jq -r '.status' <<< "$snap")"
	if [[ "$status" == active ]]; then
		return 0
	fi
	service_user_command status -- "$unit" >&2 || true
	return 1
}

service_ops_enable_unit() {
	local unit="${1:-}"
	service_ops_ensure_paths || return 1
	service_validate_unit "$unit" || return 1
	service_user_command enable -- "$unit"
}

service_ops_enable_and_start_unit() {
	local unit="${1:-}"
	service_ops_ensure_paths || return 1
	service_validate_unit "$unit" || return 1
	service_user_command enable --now -- "$unit" || return 1
	service_ops_verify_active "$unit"
}

service_ops_restart_unit() {
	local unit="${1:-}"
	service_ops_ensure_paths || return 1
	service_validate_unit "$unit" || return 1
	service_user_command restart -- "$unit" || return 1
	service_ops_verify_active "$unit"
}

service_ops_enable_and_restart_unit() {
	local unit="${1:-}"
	service_ops_enable_unit "$unit" || return 1
	service_ops_restart_unit "$unit"
}

# Stop and disable a user unit and verify it is no longer running or enabled
# (ROOT-033, ROOT-034). Never suppresses a genuine stop/disable failure.
service_ops_stop_and_disable_unit() {
	local unit="${1:-}" before before_status before_boot after after_status after_boot after_pid disable_rc=0
	service_ops_ensure_paths || return 1
	service_validate_unit "$unit" || return 1
	before="$(service_unit_snapshot "$unit")" || return 1
	before_status="$(jq -r '.status' <<< "$before")"
	before_boot="$(jq -r '.boot_state' <<< "$before")"
	case "$before_status" in
	unavailable | unknown)
		echo "error: cannot stop '$unit': user systemd manager is unavailable or returned an unknown state" >&2
		return 1
		;;
	not-found)
		return 0
		;;
	esac

	service_user_command disable --now -- "$unit" || disable_rc=$?

	after="$(service_unit_snapshot "$unit")" || return 1
	after_status="$(jq -r '.status' <<< "$after")"
	after_boot="$(jq -r '.boot_state' <<< "$after")"
	after_pid="$(jq -r '.main_pid // 0' <<< "$after")"

	case "$after_status" in
	inactive | failed | not-found) ;;
	*)
		echo "error: unit '$unit' did not stop cleanly (status: $after_status)" >&2
		return 1
		;;
	esac
	if [[ "$after_pid" != "0" && "$after_pid" != "null" && -n "$after_pid" ]]; then
		echo "error: unit '$unit' still reports an active main PID ($after_pid)" >&2
		return 1
	fi
	case "$after_boot" in
	enabled | enabled-runtime | linked | linked-runtime)
		echo "error: unit '$unit' is still enabled at boot (boot_state: $after_boot)" >&2
		return 1
		;;
	esac
	if [[ "$disable_rc" -ne 0 && ( "$before_status" == active || "$before_boot" == enabled || "$before_boot" == enabled-runtime ) ]]; then
		echo "error: failed to stop/disable unit '$unit' (exit $disable_rc)" >&2
		return 1
	fi
	return 0
}

# Stream own-user journal logs for an exact unit (ROOT-037). Never escalates
# privileges and never advises adding the user to a broad journal/admin group.
service_ops_logs() {
	local unit="${1:-}" probe_journal rc=0
	service_ops_reject_wrong_user || die "$(service_ops_format_blocker_reason wrong_user)"
	service_validate_unit "$unit" || die "invalid systemd unit identity: '$unit'"
	service_ops_ensure_paths || die "$(service_ops_format_blocker_reason unsupported_platform)"
	service_runtime_context || die "$(service_ops_format_blocker_reason user_manager_unavailable)"
	command -v journalctl >/dev/null 2>&1 || die "journalctl is unavailable; cannot read user-service logs"

	probe_journal="$(service_probe_journal_state_cached 2>/dev/null || printf unknown)"
	if [[ "$probe_journal" == unavailable ]]; then
		die "own-user journal access is unavailable on this host; configure persistent user journal storage (do not use sudo or add your user to system journal/admin groups)"
	fi

	if ! service_bounded journalctl --user --no-pager --unit="$unit" -n 0 >/dev/null 2>&1; then
		die "cannot read own-user journal for '$unit' (access denied or user journal unavailable); verify persistent user journal storage on this host"
	fi

	env LC_ALL=C XDG_RUNTIME_DIR="$CFTUNNEL_SERVICE_RUNTIME" DBUS_SESSION_BUS_ADDRESS="$CFTUNNEL_SERVICE_BUS" \
		journalctl --user --no-pager -fu "$unit" || rc=$?
	return "$rc"
}
