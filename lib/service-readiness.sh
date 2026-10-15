#!/usr/bin/env bash
set -euo pipefail

[[ -z "${_CFTUNNEL_SERVICE_READINESS_LOADED:-}" ]] || return 0
_CFTUNNEL_SERVICE_READINESS_LOADED=1

# CFTUNNEL-020 common readiness (ROOT-012/017/018). Sourcing performs no work.
# Availability, lingering and enablement are separate facts. Read-only: this
# module never enables lingering, never creates probe units and never prompts.
# Requires common.sh, zone.sh, service.sh, service-install.sh, service-probe.sh.
service_readiness_reason_order() {
	printf '%s\n' \
		unsupported_platform wrong_user user_manager_unavailable \
		linger_required linger_unknown \
		template_missing template_conflict launcher_missing dependency_missing \
		hardening_unsupported hardening_unknown \
		journal_unavailable journal_unknown \
		legacy_conflict legacy_state_unknown migration_incomplete
}

# ── Lingering (ROOT-017) ──
# Tri-state word output so callers never die under errexit. Uses the explicit
# numeric UID: without an argument loginctl selects the calling session owner.
service_linger_state() {
	local uid="${CFTUNNEL_SERVICE_UID:-}" value
	[[ "$uid" == "$EUID" && "$uid" != 0 ]] || { printf 'unknown\n'; return 0; }
	command -v loginctl >/dev/null 2>&1 || { printf 'unknown\n'; return 0; }
	if value="$(timeout --kill-after=1s "${CFTUNNEL_SERVICE_BOUNDED_SECONDS:-5}s" env LC_ALL=C \
		loginctl --no-ask-password show-user "$uid" --property=Linger --value 2>/dev/null)"; then
		case "$value" in
		yes) printf 'enabled\n' ;;
		no) printf 'disabled\n' ;;
		*) printf 'unknown\n' ;;
		esac
	else
		printf 'unknown\n'
	fi
}

# Explicit setup action only. Never invoked by queries/plans. No password agent
# and no elevated fallback: a policy denial is an unmet prerequisite.
service_linger_enable() {
	local uid="${CFTUNNEL_SERVICE_UID:-}"
	[[ "$uid" == "$EUID" && "$uid" != 0 ]] || { service_error wrong_user; return 1; }
	[[ "$(service_linger_state)" == enabled ]] && return 0
	command -v loginctl >/dev/null 2>&1 || { service_error linger_unavailable; return 1; }
	timeout --kill-after=1s "${CFTUNNEL_SERVICE_BOUNDED_SECONDS:-5}s" env LC_ALL=C \
		loginctl --no-ask-password enable-linger "$uid" >/dev/null 2>&1 || true
	[[ "$(service_linger_state)" == enabled ]] || { service_error linger_required; return 1; }
}

# ── Manager availability ──
service_manager_state() {
	command -v systemctl >/dev/null 2>&1 || { printf 'unavailable\n'; return 0; }
	service_runtime_context >/dev/null 2>&1 || { printf 'unavailable\n'; return 0; }
	if service_user_command show --property=Version --value >/dev/null 2>&1; then
		printf 'available\n'
	else
		printf 'unavailable\n'
	fi
}

# ── Installation artifacts ──
service_readiness_template_state() {
	local record artifact state
	if [[ ! -e "$CFTUNNEL_SERVICE_TEMPLATE" && ! -L "$CFTUNNEL_SERVICE_TEMPLATE" ]]; then printf 'missing\n'; return 0; fi
	record="$(service_install_record_path 2>/dev/null)" || { printf 'missing\n'; return 0; }
	if [[ ! -f "$record" || -L "$record" ]]; then printf 'missing\n'; return 0; fi
	service_install_record_validate "$record" >/dev/null 2>&1 || { printf 'conflict\n'; return 0; }
	artifact="$(jq -c --arg path "$CFTUNNEL_SERVICE_TEMPLATE" '.artifacts[] | select(.path == $path)' -- "$record" 2>/dev/null)" || { printf 'conflict\n'; return 0; }
	[[ -n "$artifact" ]] || { printf 'conflict\n'; return 0; }
	state="$(service_install_artifact_state "$CFTUNNEL_SERVICE_TEMPLATE" "$(jq -r .kind <<< "$artifact")" "$(jq -r .value <<< "$artifact")" 2>/dev/null)" || { printf 'conflict\n'; return 0; }
	[[ "$state" == owned ]] && printf 'owned\n' || printf 'conflict\n'
}

service_readiness_launcher_state() {
	# CURRENT is an owned symlink; follow it, but the launcher file itself must
	# be a regular, readable, own file rather than a further indirection.
	local launcher="$CFTUNNEL_SERVICE_CURRENT/libexec/run-tunnel.sh"
	if [[ -f "$launcher" && ! -L "$launcher" && -r "$launcher" && "$(stat -c '%u' -- "$launcher" 2>/dev/null)" == "$EUID" ]]; then
		printf 'present\n'
	else
		printf 'missing\n'
	fi
}

service_readiness_dependency_state() {
	local record dependency
	record="$(service_install_record_path 2>/dev/null)" || { printf 'missing\n'; return 0; }
	if [[ ! -f "$record" || -L "$record" ]]; then printf 'missing\n'; return 0; fi
	dependency="$(jq -r '.dependency.path // ""' -- "$record" 2>/dev/null)" || { printf 'unknown\n'; return 0; }
	if [[ -n "$dependency" && -x "$dependency" && ! -d "$dependency" ]]; then printf 'present\n'; else printf 'missing\n'; fi
}

# ── Legacy system connector conflict ──
# A conflict is an active or boot-enabled *system* connector for the same
# tunnel, not a leftover file. Read-only, unprivileged system query; if the
# system manager cannot be queried the state is unknown and blocks cutover.
service_readiness_system_unit() {
	local unit="$1"
	command -v systemctl >/dev/null 2>&1 && command -v timeout >/dev/null 2>&1 || return 1
	timeout --kill-after=1s "${CFTUNNEL_SERVICE_BOUNDED_SECONDS:-5}s" env LC_ALL=C \
		systemctl --no-ask-password --no-pager show --property=LoadState,ActiveState,UnitFileState -- "$unit"
}

service_readiness_legacy_conflict_state() {
	local record units unit output load active boot conflict=0
	record="$(service_install_record_path 2>/dev/null)" || { printf 'none\n'; return 0; }
	if [[ ! -f "$record" || -L "$record" ]]; then printf 'none\n'; return 0; fi
	units="$(jq -r '.units[].unit' -- "$record" 2>/dev/null)" || { printf 'unknown\n'; return 0; }
	[[ -n "$units" ]] || { printf 'none\n'; return 0; }
	while IFS= read -r unit; do
		[[ -n "$unit" ]] || continue
		output="$(service_readiness_system_unit "$unit" 2>/dev/null)" || { printf 'unknown\n'; return 0; }
		load=""; active=""; boot=""
		while IFS='=' read -r key value; do
			case "$key" in
			LoadState) load="$value" ;;
			ActiveState) active="$value" ;;
			UnitFileState) boot="$value" ;;
			esac
		done <<< "$output"
		[[ "$load" == not-found ]] && continue
		case "$active" in active | activating | reloading) conflict=1 ;; esac
		case "$boot" in enabled | enabled-runtime) conflict=1 ;; esac
	done <<< "$units"
	[[ "$conflict" == 1 ]] && printf 'conflict\n' || printf 'none\n'
}

# ── Aggregate ──
service_readiness_collect() {
	local blockers='[]'
	local platform_reason='' user_manager='false' linger_check='null' template_check='false' launcher_check='false' cloudflared_check='false' hardening_check='null' journal_check='null' legacy_check='null'
	local reason='' checked_at='' state
	add_blocker() { blockers="$(jq -c --arg b "$1" '. + [$b]' <<< "$blockers")"; }

	if [[ "$(uname -s 2>/dev/null)" != Linux ]]; then add_blocker unsupported_platform; platform_reason=1; fi
	if [[ "$EUID" == 0 ]]; then add_blocker wrong_user; fi
	if [[ -n "${RUN_USER:-}" ]]; then
		local selected; selected="$(id -u -- "$RUN_USER" 2>/dev/null)" || selected=''
		[[ "$selected" == "$EUID" ]] || add_blocker wrong_user
	fi
	# Everything below needs resolved user paths. A failure here is an
	# unsupported host, not a fixable permission prompt.
	if service_resolve_paths >/dev/null 2>&1; then
		case "$(service_manager_state)" in
		available) user_manager='true' ;;
		*) user_manager='false'; add_blocker user_manager_unavailable ;;
		esac
		case "$(service_linger_state)" in
		enabled) linger_check='true' ;;
		disabled) linger_check='false'; add_blocker linger_required ;;
		*) linger_check='null'; add_blocker linger_unknown ;;
		esac
		case "$(service_readiness_template_state)" in
		owned) template_check='true' ;;
		missing) template_check='false'; add_blocker template_missing ;;
		*) template_check='false'; add_blocker template_conflict ;;
		esac
		case "$(service_readiness_launcher_state)" in
		present) launcher_check='true' ;;
		*) launcher_check='false'; add_blocker launcher_missing ;;
		esac
		case "$(service_readiness_dependency_state)" in
		present) cloudflared_check='true' ;;
		missing) cloudflared_check='false'; add_blocker dependency_missing ;;
		*) cloudflared_check='false'; add_blocker dependency_missing ;;
		esac
		case "$(service_probe_hardening_state_cached 2>/dev/null || printf unknown)" in
		supported) hardening_check='true' ;;
		unsupported) hardening_check='false'; add_blocker hardening_unsupported ;;
		*) hardening_check='null'; add_blocker hardening_unknown ;;
		esac
		case "$(service_probe_journal_state_cached 2>/dev/null || printf unknown)" in
		available) journal_check='true' ;;
		unavailable) journal_check='false'; add_blocker journal_unavailable ;;
		*) journal_check='null'; add_blocker journal_unknown ;;
		esac
		case "$(service_readiness_legacy_conflict_state)" in
		none) legacy_check='false' ;;
		conflict) legacy_check='true'; add_blocker legacy_conflict ;;
		*) legacy_check='null'; add_blocker legacy_state_unknown ;;
		esac
		if [[ -e "$CFTUNNEL_SERVICE_STATE_DIR/install/transaction" || -L "$CFTUNNEL_SERVICE_STATE_DIR/install/transaction" ]]; then
			add_blocker migration_incomplete
		fi
	elif [[ -z "$platform_reason" ]] && ! jq -e 'index("wrong_user")' <<< "$blockers" >/dev/null 2>&1; then
		add_blocker unsupported_platform
	fi

	# First blocker in the canonical order becomes the reported reason.
	if [[ "$(jq 'length' <<< "$blockers")" -eq 0 ]]; then
		reason='ready'
	else
		local code
		for code in $(service_readiness_reason_order); do
			if jq -e --arg c "$code" 'index($c)' <<< "$blockers" >/dev/null 2>&1; then reason="$code"; break; fi
		done
		[[ -n "$reason" ]] || reason="$(jq -r '.[0]' <<< "$blockers")"
	fi
	checked_at="$(date -u '+%Y-%m-%dT%H:%M:%SZ')"

	jq -cn --arg reason "$reason" --argjson blockers "$blockers" \
		--argjson user_manager "$user_manager" --argjson linger "$linger_check" \
		--argjson template "$template_check" --argjson launcher "$launcher_check" \
		--argjson cloudflared "$cloudflared_check" --argjson hardening "$hardening_check" \
		--argjson journal "$journal_check" --argjson legacy "$legacy_check" --arg checked_at "$checked_at" \
		'{manager:"user",ready:($blockers|length==0),reason:$reason,blockers:$blockers,checked_at:$checked_at,
		  checks:{user_manager:$user_manager,linger:$linger,template:$template,launcher:$launcher,cloudflared:$cloudflared,hardening:$hardening,journal:$journal,legacy_conflict:$legacy}}'
}

service_readiness_ready() {
	[[ "$(service_readiness_collect | jq -r '.ready')" == true ]]
}
