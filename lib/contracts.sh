[[ -z "${_CFTUNNEL_CONTRACTS_LOADED:-}" ]] || return 0
_CFTUNNEL_CONTRACTS_LOADED=1

json_enabled() {
	[[ "${OUTPUT_FORMAT:-text}" == "json" ]]
}

utc_now() {
	date -u '+%Y-%m-%dT%H:%M:%SZ'
}

json_success() {
	local operation="${1:-}"
	local data="${2:-}"
	local warnings="${3:-}"
	[[ -n "$data" ]] || data='{}'
	[[ -n "$warnings" ]] || warnings='[]'
	need jq
	jq -cn \
		--arg operation "$operation" \
		--argjson data "$data" \
		--argjson warnings "$warnings" \
		'{schema_version: 1, operation: $operation, ok: true, data: $data, warnings: $warnings}'
}

# Pure bash user-manager queries (no jq required so `cftunnel list` text mode
# remains jq-free). Manager connection failures return "unavailable", never
# "inactive", "disabled", or "not-found" (CFTUNNEL-020 §4 / ROOT-035).
systemd_unit_status() {
	local unit="${1:-}" properties line key value load="" active=""
	if ! command -v systemctl >/dev/null 2>&1; then
		printf '%s\n' unavailable
		return
	fi
	if ! service_ops_ensure_paths >/dev/null 2>&1; then
		printf '%s\n' unavailable
		return
	fi
	if ! properties="$(service_user_query "$unit" 2>/dev/null)"; then
		printf '%s\n' unavailable
		return
	fi
	while IFS= read -r line; do
		key="${line%%=*}"
		value="${line#*=}"
		case "$key" in
		LoadState) load="$value" ;;
		ActiveState) active="$value" ;;
		esac
	done <<< "$properties"
	case "$load" in
	not-found) printf '%s\n' not-found ;;
	loaded | masked | error | bad-setting | merged | stub)
		case "$active" in
		active | inactive | failed | activating | deactivating | reloading | maintenance | refreshing)
			printf '%s\n' "$active"
			;;
		*) printf '%s\n' unknown ;;
		esac
		;;
	*) printf '%s\n' unknown ;;
	esac
}

systemd_unit_boot_state() {
	local unit="${1:-}" properties line key value boot=""
	if ! command -v systemctl >/dev/null 2>&1; then
		printf '%s\n' unavailable
		return
	fi
	if ! service_ops_ensure_paths >/dev/null 2>&1; then
		printf '%s\n' unavailable
		return
	fi
	if ! properties="$(service_user_query "$unit" 2>/dev/null)"; then
		printf '%s\n' unavailable
		return
	fi
	while IFS= read -r line; do
		key="${line%%=*}"
		value="${line#*=}"
		if [[ "$key" == UnitFileState ]]; then
			boot="$value"
		fi
	done <<< "$properties"
	case "$boot" in
	enabled | enabled-runtime | disabled | static | indirect | masked | masked-runtime | generated | transient | linked | linked-runtime | alias | bad-setting | not-found)
		printf '%s\n' "$boot"
		;;
	*) printf '%s\n' unknown ;;
	esac
}

json_nullable_string() {
	local value="${1:-}"
	need jq
	if [[ -n "$value" ]]; then
		jq -cn --arg value "$value" '$value'
	else
		printf '%s\n' null
	fi
}

op_capabilities() {
	if ! json_enabled; then
		echo "cftunnel contract schema 1 (user systemd backend, no sudo)"
		echo "Use: cftunnel capabilities --output json"
		return
	fi
	local version data
	need jq
	version="$(print_cftunnel_version | awk '{print $2}')" || return 1
	data="$(jq -cn --arg version "$version" '
		{
			application_version: $version,
			service_manager: "user",
			privilege_escalation: false,
			operations: {
				"zone.list": {json: true},
				"zone.current": {json: true},
				"zone.use": {json: true},
				"zone.unset": {json: true},
				"zone.remove.plan": {json: true},
				"zone.remove": {json: true},
				"tunnel.list": {json: true},
				"tunnel.status": {json: true},
				"tunnel.health": {json: true},
				"hostname.add.plan": {json: true},
				"hostname.remove.plan": {json: true},
				"service.check": {json: true, text: true},
				"privilege.check": {json: true, deprecated: true, replacement: "service.check"}
			}
		}')"
	json_success "capabilities" "$data"
}

op_service_check() {
	need jq
	local data warnings='[]'
	data="$(service_readiness_collect)" || die "could not collect user-service readiness"
	if json_enabled; then
		json_success "service.check" "$data" "$warnings"
		return 0
	fi
	local ready reason manager checked_at
	ready="$(jq -r '.ready' <<< "$data")"
	reason="$(jq -r '.reason' <<< "$data")"
	manager="$(jq -r '.manager' <<< "$data")"
	checked_at="$(jq -r '.checked_at' <<< "$data")"
	echo "Service manager : $manager (systemd --user, no sudo)"
	echo "Ready           : $ready"
	echo "Reason          : $reason"
	echo "Checked at      : $checked_at"
	echo "Checks:"
	jq -r '.checks | to_entries[] | "  - \(.key): \(if .value == null then "unknown" else (.value | tostring) end)"' <<< "$data"
	if [[ "$ready" != true ]]; then
		echo "Blockers:"
		local blocker
		while IFS= read -r blocker; do
			[[ -n "$blocker" ]] || continue
			printf '  - %s: %s\n' "$blocker" "$(service_ops_format_blocker_reason "$blocker")"
		done < <(jq -r '.blockers[]' <<< "$data")
	fi
	return 0
}

# Deprecated read-only compatibility alias for `service check --output json`
# (CFTUNNEL-020 §4 / ROOT-040). Never invokes sudo or tests a sudo cache.
op_privilege_check() {
	if ! json_enabled; then
		die "privilege check requires --output json"
	fi
	need jq
	local readiness available reason data warnings
	readiness="$(service_readiness_collect)" || die "could not collect user-service readiness"
	available="$(jq -r '.ready' <<< "$readiness")"
	reason="$(jq -r '.reason' <<< "$readiness")"
	data="$(jq -cn \
		--arg reason "$reason" \
		--argjson available "$available" \
		'{available: $available, reason: $reason, manager: "user", deprecated: true, replacement: "service.check"}')"
	warnings='["privilege.check is deprecated; use service.check (cftunnel service check --output json) for user-service readiness."]'
	json_success "privilege.check" "$data" "$warnings"
}
