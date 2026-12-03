#!/usr/bin/env bash
set -euo pipefail

[[ -z "${_CFTUNNEL_SERVICE_LAUNCHER_LOADED:-}" ]] || return 0
_CFTUNNEL_SERVICE_LAUNCHER_LOADED=1

# systemd quoting and shell quoting are independent. ExecStart uses ':' to
# disable dollar expansion; percent specifiers must still be doubled.
service_systemd_quote() {
	local value="${1:-}" LC_ALL=C
	[[ "$value" != *[[:cntrl:]]* ]] || { service_error unsafe_unit_value; return 1; }
	value="${value//\\/\\\\}"
	value="${value//\"/\\\"}"
	value="${value//%/%%}"
	printf '"%s"' "$value"
}

service_user_template() {
	service_install_record_path >/dev/null || return 1
	local launcher data config state
	launcher="$(service_systemd_quote "$CFTUNNEL_SERVICE_CURRENT/libexec/run-tunnel.sh")" || return 1
	data="$(service_systemd_quote "XDG_DATA_HOME=${CFTUNNEL_SERVICE_DATA_DIR%/cftunnel}")" || return 1
	config="$(service_systemd_quote "XDG_CONFIG_HOME=${CFTUNNEL_SERVICE_CONFIG_DIR%/systemd/user}")" || return 1
	state="$(service_systemd_quote "XDG_STATE_HOME=${CFTUNNEL_SERVICE_STATE_DIR%/cftunnel}")" || return 1
	cat <<UNIT
[Unit]
Description=Cloudflare Tunnel (%i)
StartLimitIntervalSec=30
StartLimitBurst=5

[Service]
Type=exec
WorkingDirectory=%h
ExecStart=:/bin/bash $launcher "%i"
Environment="PATH=/usr/bin:/bin" "LC_ALL=C.UTF-8" $data $config $state
UnsetEnvironment=BASH_ENV ENV CDPATH RUN_USER LD_PRELOAD LD_LIBRARY_PATH
Restart=on-failure
RestartSec=10
RestartPreventExitStatus=78
StandardOutput=journal
StandardError=journal
NoNewPrivileges=true
PrivateTmp=true
PrivateUsers=true
RestrictAddressFamilies=AF_INET AF_INET6
RestrictRealtime=true
MemoryMax=256M
LimitNOFILE=65536

[Install]
WantedBy=default.target
UNIT
}

service_launcher_safe_file() {
	local path="$1" allow_root="${2:-false}" owner mode
	[[ -f "$path" && ! -L "$path" && -r "$path" && "$(stat -c '%h' -- "$path")" == 1 ]] || { service_error unsafe_launcher_file; return 1; }
	owner="$(stat -c '%u' -- "$path")" || return 1
	mode="$(stat -c '%a' -- "$path")" || return 1
	if [[ "$allow_root" == true && "$owner" != "$EUID" && "$owner" != 0 ]]; then
		service_namespace_root_matches "$path" "$owner" "$mode" || { service_error foreign_launcher_file; return 1; }
		owner=0
	fi
	[[ "$owner" == "$EUID" || ( "$allow_root" == true && "$owner" == 0 ) ]] || { service_error foreign_launcher_file; return 1; }
	mode="$(stat -c '%a' -- "$path")" || return 1
	(( (8#$mode & 0022) == 0 )) || { service_error writable_launcher_file; return 1; }
}

# Read only the two generated identity scalars. No YAML or shell evaluation.
# Explicit run flags below override any alternate config authentication source.
service_launcher_identity() {
	local yaml="$1" line value key count_uuid=0 count_creds=0
	unset CFTUNNEL_LAUNCH_UUID CFTUNNEL_LAUNCH_CREDENTIAL
	while IFS= read -r line || [[ -n "$line" ]]; do
		case "$line" in
		tunnel:* | credentials-file:*)
			key="${line%%:*}"; value="${line#*:}"
			value="${value#"${value%%[![:space:]]*}"}"
			value="${value%"${value##*[![:space:]]}"}"
			case "$value" in
			\"*\") value="${value:1:${#value}-2}" ;;
			\'*\') value="${value:1:${#value}-2}" ;;
			esac
			if [[ "$key" == tunnel ]]; then
				((count_uuid+=1))
				CFTUNNEL_LAUNCH_UUID="$(validate_tunnel_uuid "$value")" || { service_error invalid_tunnel_uuid; return 1; }
			else
				((count_creds+=1)); CFTUNNEL_LAUNCH_CREDENTIAL="$value"
			fi ;;
		esac
	done < "$yaml"
	[[ "$count_uuid" == 1 && "$count_creds" == 1 ]] || { service_error ambiguous_config_identity; return 1; }
}

service_launcher_credentials() {
	local path="$1" uuid="$2" data secret size owner_mode
	service_safe_directory "${path%/*}" >/dev/null || { service_error unsafe_tunnel_credential; return 1; }
	[[ -f "$path" && ! -L "$path" && "$(stat -c '%h' -- "$path")" == 1 ]] || { service_error unsafe_tunnel_credential; return 1; }
	owner_mode="$(stat -c '%u:%a' -- "$path")" || { service_error unsafe_tunnel_credential; return 1; }
	# cloudflared writes tunnel UUID credentials as mode 400; 600 is also private.
	[[ "$owner_mode" == "$EUID:600" || "$owner_mode" == "$EUID:400" ]] || { service_error unsafe_tunnel_credential; return 1; }
	data="$(jq -cs 'if length == 1 then .[0] else error("multiple credentials") end' "$path" 2>/dev/null)" || { service_error invalid_tunnel_credential; return 1; }
	jq -e --arg uuid "$uuid" '
		type == "object" and (.TunnelID | type == "string" and ascii_downcase == $uuid) and
		(.AccountTag | type == "string" and test("^[a-fA-F0-9]{32}$")) and
		(.TunnelSecret | type == "string" and length >= 44 and test("^([A-Za-z0-9+/]{4})*([A-Za-z0-9+/]{2}==|[A-Za-z0-9+/]{3}=)?$"))
	' <<< "$data" >/dev/null 2>&1 || { service_error invalid_tunnel_credential; return 1; }
	secret="$(jq -r .TunnelSecret <<< "$data")" || return 1
	size="$(printf '%s' "$secret" | base64 --decode 2>/dev/null | wc -c)" || { service_error invalid_tunnel_credential; return 1; }
	[[ "$size" =~ ^[0-9]+$ ]] && ((size >= 32)) || { service_error invalid_tunnel_credential; return 1; }
}

# Pure local readiness for one connector. Does not load account certificates,
# recover credentials, query systemd, resolve DNS or invoke cloudflared.
service_launcher_prepare() {
	local instance="${1:-}" root="${2:-}" record data unit zone yaml credential expected dependency ownership artifact state version file path
	unset CLOUDFLARED_BIN CFTUNNEL_LAUNCH_CONFIG CFTUNNEL_LAUNCH_UUID CFTUNNEL_LAUNCH_CREDENTIAL
	service_instance_parts "$instance" 2>/dev/null || { service_error invalid_instance; return 1; }
	zone="$CFTUNNEL_INSTANCE_ZONE"
	unit="$(service_unit_for "$zone" "$CFTUNNEL_INSTANCE_NAME")" || return 1
	record="$(service_install_record_path)" || return 1
	[[ ! -e "${record%/*}/transaction" && ! -L "${record%/*}/transaction" ]] || { service_error recovery_required; return 1; }
	service_install_record_validate "$record" || return 1
	data="$(cat "$record")" || return 1
	[[ "$root" == "$(jq -r .active_target <<< "$data")" ]] || { service_error inactive_launcher; return 1; }
	service_safe_directory "$root" >/dev/null || return 1
	for file in VERSION libexec/run-tunnel.sh lib/common.sh lib/zone.sh lib/service.sh lib/service-install.sh lib/service-launcher.sh; do
		path="$root/$file"
		service_safe_directory "${path%/*}" >/dev/null && service_launcher_safe_file "$path" || return 1
	done
	local SCRIPT_DIR="$root"
	version="$(print_cftunnel_version)" || return 1
	[[ "$version" == "cftunnel $(jq -r .application_version <<< "$data")" ]] || { service_error launcher_version_mismatch; return 1; }
	# An incomplete record is not a runnable installation. Both stable pointer
	# and template must be explicitly owned and unchanged.
	for file in "$CFTUNNEL_SERVICE_CURRENT" "$CFTUNNEL_SERVICE_TEMPLATE"; do
		artifact="$(jq -c --arg path "$file" '.artifacts[] | select(.path == $path)' <<< "$data")" || return 1
		[[ -n "$artifact" ]] || { service_error incomplete_installation; return 1; }
		state="$(service_install_artifact_state "$file" "$(jq -r .kind <<< "$artifact")" "$(jq -r .value <<< "$artifact")")" || return 1
		[[ "$state" == owned ]] || { service_error installation_conflict; return 1; }
	done
	yaml="$(service_existing_config_for_instance "$instance")" || return 1
	expected="$(jq -r --arg unit "$unit" '.units[] | select(.unit == $unit) | .config' <<< "$data")" || return 1
	[[ "$expected" == "$yaml" ]] || { service_error unowned_unit_config; return 1; }
	service_launcher_safe_file "$yaml" || return 1
	service_launcher_identity "$yaml" || return 1
	credential="$CFTUNNEL_LAUNCH_CREDENTIAL"
	expected="${yaml%/*}/$CFTUNNEL_LAUNCH_UUID.json"
	if [[ "$credential" != "$expected" ]]; then
		# A zoned flat fallback can already reference its canonical zone JSON.
		[[ -n "$zone" && "$yaml" == "$CFTUNNEL_SERVICE_HOME/.cloudflared/$instance.yml" && "$credential" == "$CFTUNNEL_SERVICE_HOME/.cloudflared/zones/$zone/$CFTUNNEL_LAUNCH_UUID.json" ]] || { service_error invalid_credential_path; return 1; }
	fi
	service_launcher_credentials "$credential" "$CFTUNNEL_LAUNCH_UUID" || return 1
	dependency="$(jq -r .dependency.path <<< "$data")" || return 1
	ownership="$(jq -r .dependency.ownership <<< "$data")" || return 1
	service_launcher_safe_file "$dependency" "$([[ "$ownership" == borrowed ]] && printf true || printf false)" || return 1
	[[ -x "$dependency" ]] || { service_error dependency_unavailable; return 1; }
	if [[ "$ownership" == managed ]]; then
		artifact="$(jq -c --arg path "$dependency" '.artifacts[] | select(.path == $path)' <<< "$data")" || return 1
		[[ -n "$artifact" ]] || { service_error incomplete_installation; return 1; }
		state="$(service_install_artifact_state "$dependency" file "$(jq -r .value <<< "$artifact")")" || return 1
		[[ "$state" == owned ]] || { service_error dependency_conflict; return 1; }
	fi
	CLOUDFLARED_BIN="$dependency"
	CFTUNNEL_LAUNCH_CONFIG="$yaml"
}


service_launcher_namespace_context() {
	unset CFTUNNEL_NAMESPACE_ROOT_PATHS
	service_self_uid_namespace || return 0
	local row user password uid gid gecos home shell state record component cursor="" data
	local -a parts=()
	row="$(getent passwd "$EUID")" || return 1
	[[ "$row" != *$'\n'* ]] || return 1
	IFS=: read -r user password uid gid gecos home shell <<< "$row"
	[[ "$uid" == "$EUID" && -n "$user" && -n "$shell" && "$home" == /* && -d "$home" && ! -L "$home" && "$(stat -c '%u' "$home")" == "$EUID" ]] || return 1
	state="${XDG_STATE_HOME:-$home/.local/state}"
	record="$state/cftunnel/install/ownership.json"
	local LC_ALL=C
	[[ "$record" == /* && "$record" != *[[:cntrl:]]* ]] || return 1
	IFS=/ read -r -a parts <<< "$record"
	# Bootstrap reads ONLY an own mode-600 record in an own private directory.
	# Do not trust or follow links before loading its root metadata proof.
	for component in "${parts[@]}"; do
		[[ -n "$component" ]] || continue
		[[ "$component" != . && "$component" != .. ]] || return 1
		cursor+="/$component"
		[[ ! -L "$cursor" ]] || return 1
	done
	[[ -d "${record%/*}" && "$(stat -c '%u:%a' "${record%/*}")" == "$EUID:700" && -f "$record" && "$(stat -c '%u:%a:%h' "$record")" == "$EUID:600:1" ]] || { service_error missing_namespace_metadata; return 1; }
	data="$(jq -cs --argjson uid "$EUID" 'if length == 1 and .[0].uid == $uid and .[0].schema_version == 1 then .[0].root_paths else error("invalid namespace record") end' "$record" 2>/dev/null)" || return 1
	service_root_paths_shape "$data" || { service_error invalid_root_metadata; return 1; }
	CFTUNNEL_NAMESPACE_ROOT_PATHS="$data"
}

service_launcher_run() {
	local instance="${1:-}" root="${2:-}" record lock fd
	[[ $# == 2 ]] || { service_error invalid_launcher_arguments; return 1; }
	service_instance_parts "$instance" 2>/dev/null || { service_error invalid_instance; return 1; }
	service_launcher_namespace_context || return 1
	service_resolve_paths || return 1
	record="$(service_install_record_path)" || return 1
	lock="${record%/*}/lock"
	service_install_private_file "$lock" || return 1
	exec {fd}< "$lock" || return 1
	[[ "$(stat -Lc '%d:%i' "/proc/$BASHPID/fd/$fd")" == "$(stat -c '%d:%i' "$lock")" ]] || { exec {fd}<&-; service_error unsafe_lock; return 1; }
	if ! flock --shared --nonblock "$fd"; then exec {fd}<&-; service_error installation_busy; return 75; fi
	if ! service_launcher_prepare "$instance" "$root"; then exec {fd}<&-; return 1; fi
	# Never retain an installation lock in a resident connector. Replacement is
	# atomic at the recorded path; it must contain a verified old/new executable.
	exec {fd}<&-
	exec /usr/bin/env -i HOME="$CFTUNNEL_SERVICE_HOME" USER="$CFTUNNEL_SERVICE_USER" LOGNAME="$CFTUNNEL_SERVICE_USER" \
		PATH=/usr/bin:/bin LANG=C.UTF-8 "$CLOUDFLARED_BIN" tunnel --no-autoupdate --config "$CFTUNNEL_LAUNCH_CONFIG" \
		run --credentials-file "$CFTUNNEL_LAUNCH_CREDENTIAL" --credentials-contents '' --token '' --token-file '' "$CFTUNNEL_LAUNCH_UUID"
}
