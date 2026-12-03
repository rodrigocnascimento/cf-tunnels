#!/usr/bin/env bash
set -euo pipefail

[[ -z "${_CFTUNNEL_SERVICE_LOADED:-}" ]] || return 0
_CFTUNNEL_SERVICE_LOADED=1

# CFTUNNEL-020 foundation. Sourcing this module performs no discovery, writes
# or service calls. Existing commands are switched only after install ownership
# and supported-host hardening are verified. Requires common.sh and zone.sh.
service_error() {
	printf 'service: %s\n' "$1" >&2
	return 1
}

service_safe_directory() {
	local path="${1:-}" uid="${2:-$EUID}" component cursor="" owner mode nearest_owner=""
	local -a components=()
	local LC_ALL=C
	[[ "$path" == /* && "$path" != *[[:cntrl:]]* ]] || { service_error unsafe_path; return 1; }
	IFS=/ read -r -a components <<< "$path"
	for component in "${components[@]}"; do
		[[ -n "$component" ]] || continue
		[[ "$component" != . && "$component" != .. ]] || { service_error unsafe_path; return 1; }
		cursor+="/$component"
		[[ ! -L "$cursor" ]] || { service_error symlink_path; return 1; }
		if [[ -e "$cursor" ]]; then
			[[ -d "$cursor" ]] || { service_error non_directory_path; return 1; }
			owner="$(stat -c '%u' -- "$cursor")" || return 1
			mode="$(stat -c '%a' -- "$cursor")" || return 1
			if [[ "$owner" != "$uid" && "$owner" != 0 ]]; then
				service_namespace_root_matches "$cursor" "$owner" "$mode" || { service_error foreign_path; return 1; }
				owner=0
			fi
			[[ "$mode" =~ ^[0-7]{3,4}$ ]] || { service_error unsafe_path; return 1; }
			# A root-owned sticky ancestor such as /tmp is permitted. The actual
			# home/XDG root (or its closest existing ancestor) must be owned by UID.
			if (( (8#$mode & 0022) != 0 )); then
				[[ "$owner" == 0 ]] && (( (8#$mode & 01000) != 0 )) || { service_error writable_path; return 1; }
			fi
			nearest_owner="$owner"
		fi
	done
	[[ "$nearest_owner" == "$uid" ]] || { service_error foreign_path; return 1; }
	readlink -m -- "$path"
}

service_resolve_paths() {
	local uid user password passwd_uid gid gecos login_home shell row
	local bin_dir data_root config_root state_root
	unset CFTUNNEL_SERVICE_UID CFTUNNEL_SERVICE_USER CFTUNNEL_SERVICE_HOME CFTUNNEL_SERVICE_BIN_DIR \
		CFTUNNEL_SERVICE_DATA_DIR CFTUNNEL_SERVICE_CONFIG_DIR CFTUNNEL_SERVICE_STATE_DIR \
		CFTUNNEL_SERVICE_TEMPLATE CFTUNNEL_SERVICE_CURRENT CFTUNNEL_SERVICE_RUNTIME CFTUNNEL_SERVICE_BUS \
		CFTUNNEL_SERVICE_GLOBAL_BIN_DIR CFTUNNEL_SERVICE_GLOBAL_TEMPLATE
	uid="$(id -u)" || return 1
	[[ "$uid" == "$EUID" && "$uid" != 0 ]] || { service_error wrong_user; return 1; }
	if [[ -n "${RUN_USER:-}" ]]; then
		local selected_uid
		selected_uid="$(id -u -- "$RUN_USER" 2>/dev/null)" || { service_error wrong_user; return 1; }
		[[ "$selected_uid" == "$uid" ]] || { service_error wrong_user; return 1; }
	fi
	row="$(getent passwd "$uid")" || { service_error home_unavailable; return 1; }
	[[ "$row" != *$'\n'* ]] || { service_error home_unavailable; return 1; }
	IFS=: read -r user password passwd_uid gid gecos login_home shell <<< "$row"
	[[ -n "$user" && "$passwd_uid" == "$uid" && -n "$shell" ]] || { service_error home_unavailable; return 1; }
	login_home="$(service_safe_directory "$login_home" "$uid")" || return 1
	[[ -d "$login_home" ]] || { service_error home_unavailable; return 1; }
	bin_dir="$(service_safe_directory "$login_home/.local/bin" "$uid")" || return 1
	data_root="$(service_safe_directory "${XDG_DATA_HOME:-$login_home/.local/share}" "$uid")" || return 1
	config_root="$(service_safe_directory "${XDG_CONFIG_HOME:-$login_home/.config}" "$uid")" || return 1
	state_root="$(service_safe_directory "${XDG_STATE_HOME:-$login_home/.local/state}" "$uid")" || return 1
	data_root="$(service_safe_directory "$data_root/cftunnel" "$uid")" || return 1
	config_root="$(service_safe_directory "$config_root/systemd/user" "$uid")" || return 1
	state_root="$(service_safe_directory "$state_root/cftunnel" "$uid")" || return 1
	# Publish only a fully validated set. Consumers must propagate failure and
	# never reuse values from a prior successful initialization after failure.
	CFTUNNEL_SERVICE_UID="$uid"
	CFTUNNEL_SERVICE_USER="$user"
	CFTUNNEL_SERVICE_HOME="$login_home"
	CFTUNNEL_SERVICE_BIN_DIR="$bin_dir"
	CFTUNNEL_SERVICE_DATA_DIR="$data_root"
	CFTUNNEL_SERVICE_CONFIG_DIR="$config_root"
	CFTUNNEL_SERVICE_STATE_DIR="$state_root"
	CFTUNNEL_SERVICE_TEMPLATE="$config_root/cloudflared@.service"
	CFTUNNEL_SERVICE_CURRENT="$data_root/current"
	# Fixed global paths. These identify a legacy system installation for
	# read-only detection; the user backend never writes them.
	CFTUNNEL_SERVICE_GLOBAL_BIN_DIR="/usr/local/bin"
	CFTUNNEL_SERVICE_GLOBAL_TEMPLATE="/etc/systemd/system/cloudflared@.service"
}

service_unit_for() {
	local zone="${1:-}" name="${2:-}" canonical
	[[ "$name" =~ ^[a-z0-9]+(-[a-z0-9]+)*$ ]] || { service_error invalid_instance; return 1; }
	if [[ -n "$zone" ]]; then
		canonical="$(validate_zone_name "$zone")" || return 1
		[[ "$canonical" == "$zone" ]] || { service_error noncanonical_zone; return 1; }
		printf 'cloudflared@%s_%s.service\n' "$zone" "$name"
	else
		printf 'cloudflared@%s.service\n' "$name"
	fi
}

service_instance_parts() {
	local instance="${1:-}" zone="" name
	name="$instance"
	unset CFTUNNEL_INSTANCE_ZONE CFTUNNEL_INSTANCE_NAME
	if [[ "$instance" == *_* ]]; then
		zone="${instance%%_*}"
		name="${instance#*_}"
		[[ -n "$zone" ]] || { service_error invalid_instance; return 1; }
	fi
	service_unit_for "$zone" "$name" >/dev/null || return 1
	CFTUNNEL_INSTANCE_ZONE="$zone"
	CFTUNNEL_INSTANCE_NAME="$name"
}

service_config_for_instance() {
	service_instance_parts "${1:-}" || return 1
	[[ -n "${CFTUNNEL_SERVICE_HOME:-}" ]] || { service_error paths_uninitialized; return 1; }
	if [[ -n "$CFTUNNEL_INSTANCE_ZONE" ]]; then
		printf '%s/.cloudflared/zones/%s/%s.yml\n' "$CFTUNNEL_SERVICE_HOME" "$CFTUNNEL_INSTANCE_ZONE" "$CFTUNNEL_INSTANCE_NAME"
	else
		printf '%s/.cloudflared/%s.yml\n' "$CFTUNNEL_SERVICE_HOME" "$CFTUNNEL_INSTANCE_NAME"
	fi
}


# Structural record validation permits the historical flat fallback explicitly.
# Runtime lookup still prefers an existing zoned file and rejects unsafe primaries.
service_config_path_allowed() {
	local instance="$1" path="$2" canonical
	canonical="$(service_config_for_instance "$instance")" || return 1
	[[ "$path" == "$canonical" ]] && return 0
	[[ "$instance" == *_* && "$path" == "$CFTUNNEL_SERVICE_HOME/.cloudflared/$instance.yml" ]] || { service_error invalid_config_path; return 1; }
}

service_existing_config_for_instance() {
	local instance="${1:-}" yaml
	yaml="$(service_config_for_instance "$instance")" || return 1
	# Legacy zoned instances can reference a flat <zone>_<name>.yml. Prefer
	# the zoned file exactly as the existing template does. An unsafe existing
	# primary file blocks lookup rather than silently selecting its fallback.
	if [[ ! -e "$yaml" && ! -L "$yaml" && "$instance" == *_* ]]; then
		yaml="$CFTUNNEL_SERVICE_HOME/.cloudflared/$instance.yml"
	fi
	service_safe_directory "${yaml%/*}" "$EUID" >/dev/null || return 1
	[[ -f "$yaml" && ! -L "$yaml" ]] || { service_error config_unavailable; return 1; }
	[[ "$(stat -c '%u' -- "$yaml")" == "$EUID" && "$(stat -c '%a' -- "$yaml")" == 600 ]] || { service_error unsafe_config; return 1; }
	printf '%s\n' "$yaml"
}

service_validate_unit() {
	local unit="${1:-}"
	[[ "$unit" == cloudflared@*.service && "$unit" != cloudflared@.service ]] || { service_error invalid_unit; return 1; }
	local instance="${unit#cloudflared@}"
	service_instance_parts "${instance%.service}"
}

service_runtime_context() {
	local uid="${CFTUNNEL_SERVICE_UID:-}" runtime bus address mode owner guid
	unset CFTUNNEL_SERVICE_RUNTIME CFTUNNEL_SERVICE_BUS
	[[ "$uid" == "$EUID" && "$uid" != 0 ]] || { service_error wrong_user; return 1; }
	runtime="$(service_safe_directory "${XDG_RUNTIME_DIR:-/run/user/$uid}" "$uid")" || return 1
	[[ -d "$runtime" ]] || { service_error user_manager_unavailable; return 1; }
	mode="$(stat -c '%a' -- "$runtime")" || return 1
	owner="$(stat -c '%u' -- "$runtime")" || return 1
	[[ "$owner" == "$uid" && "$mode" == 700 ]] || { service_error unsafe_runtime; return 1; }
	bus="$runtime/bus"
	[[ -S "$bus" && ! -L "$bus" && "$(stat -c '%u' -- "$bus")" == "$uid" ]] || { service_error user_manager_unavailable; return 1; }
	address="${DBUS_SESSION_BUS_ADDRESS:-unix:path=$bus}"
	# Accept the usual inherited address, optionally with its validated GUID.
	# Never select TCP, a foreign runtime, or an address fallback list.
	if [[ "$address" != "unix:path=$bus" ]]; then
		[[ "$address" == "unix:path=$bus,guid="* ]] || { service_error foreign_bus; return 1; }
		guid="${address#"unix:path=$bus,guid="}"
		[[ "$guid" =~ ^[a-fA-F0-9]{32}$ ]] || { service_error foreign_bus; return 1; }
	fi
	CFTUNNEL_SERVICE_RUNTIME="$runtime"
	CFTUNNEL_SERVICE_BUS="$address"
}

# Bounded invocation inside the current user's manager/session. Every normal
# manager command is explicitly --user; there is never a system-manager
# fallback and never a password/elevation agent. Callers pass an argument array.
service_bounded() {
	local uid="${CFTUNNEL_SERVICE_UID:-}"
	[[ "$uid" == "$EUID" && "$uid" != 0 ]] || { service_error wrong_user; return 1; }
	service_runtime_context || return 1
	command -v timeout >/dev/null 2>&1 || { service_error dependency_missing; return 1; }
	timeout --kill-after=1s "${CFTUNNEL_SERVICE_BOUNDED_SECONDS:-5}s" env LC_ALL=C \
		XDG_RUNTIME_DIR="$CFTUNNEL_SERVICE_RUNTIME" DBUS_SESSION_BUS_ADDRESS="$CFTUNNEL_SERVICE_BUS" "$@"
}

service_user_command() {
	command -v systemctl >/dev/null 2>&1 || { service_error user_manager_unavailable; return 1; }
	service_bounded systemctl --user --no-ask-password --no-pager "$@"
}

service_manager_version() {
	local version
	version="$(service_user_command show --property=Version --value)" || return 1
	[[ -n "$version" ]] || { service_error user_manager_unavailable; return 1; }
	printf '%s\n' "$version"
}

service_user_query() {
	local unit="${1:-}"
	service_validate_unit "$unit" || return 1
	service_user_command show --property=LoadState,ActiveState,SubState,UnitFileState,MainPID -- "$unit"
}

service_unit_snapshot() {
	local unit="${1:-}" properties line key value load="" active="" sub="" boot="" pid="" status reason=""
	service_validate_unit "$unit" || return 1
	command -v jq >/dev/null 2>&1 || { service_error dependency_missing; return 1; }
	if properties="$(service_user_query "$unit" 2>/dev/null)"; then
		while IFS= read -r line; do
			key="${line%%=*}"; value="${line#*=}"
			case "$key" in
			LoadState) load="$value" ;;
			ActiveState) active="$value" ;;
			SubState) sub="$value" ;;
			UnitFileState) boot="$value" ;;
			MainPID) pid="$value" ;;
			esac
		done <<< "$properties"
		case "$load" in
		not-found) status=not-found ;;
		loaded | masked | error | bad-setting | merged | stub)
			case "$active" in
			active | inactive | failed | activating | deactivating | reloading | maintenance | refreshing) status="$active" ;;
			*) status=unknown; reason=invalid_manager_response ;;
			esac ;;
		*) status=unknown; reason=invalid_manager_response ;;
		esac
	else
		status=unavailable; reason=user_manager_unavailable
	fi
	case "$boot" in
	enabled | enabled-runtime | disabled | static | indirect | masked | masked-runtime | generated | transient | linked | linked-runtime | alias | bad-setting | not-found) ;;
	*) boot=unknown ;;
	esac
	[[ "$pid" =~ ^[0-9]+$ ]] || pid=null
	# Keep PID as a string until validated by jq to avoid shell/octal and JSON
	# numeric parsing surprises. A failed query cannot become "inactive".
	jq -cn --arg unit "$unit" --arg status "$status" --arg load "$load" \
		--arg active "$active" --arg sub "$sub" --arg boot "$boot" --arg pid "$pid" --arg reason "$reason" \
		'{manager: "user", unit: $unit, status: $status, load_state: (if $load == "" then null else $load end), active_state: (if $active == "" then null else $active end), sub_state: (if $sub == "" then null else $sub end), boot_state: $boot, main_pid: (if $pid == "null" then null else ($pid | tonumber) end), reason: (if $reason == "" then null else $reason end)}'
}

# PrivateUsers in user managers maps only the service UID. Root ancestors then
# have overflow ownership. Accept them ONLY in the exact self UID namespace and
# against private root metadata captured/validated outside that namespace.
service_self_uid_namespace() {
	local inside outside count extra
	local -a rows=()
	mapfile -t rows < /proc/self/uid_map || return 1
	[[ "${#rows[@]}" == 1 ]] || return 1
	read -r inside outside count extra <<< "${rows[0]}"
	[[ "$inside" == "$EUID" && "$outside" == "$EUID" && "$count" == 1 && -z "$extra" && "$EUID" != 0 ]]
}

service_root_paths_shape() {
	jq -e '
	 type == "array" and ([.[].path] | length == (unique | length)) and all(.[];
	 (keys|sort) == (["path","mode","device","inode"]|sort) and
	 (.path | type == "string" and startswith("/") and (test("[\u0000-\u001f\u007f]")|not) and (split("/") | all(.[]; . != "." and . != ".."))) and
	 (.mode | type == "string" and test("^[0-7]{3,4}$")) and
	 (.device | type == "string" and test("^[0-9]+$")) and
	 (.inode | type == "string" and test("^[0-9]+$")))
	' <<< "$1" >/dev/null 2>&1
}

service_namespace_root_matches() {
	local path="$1" owner="$2" mode="$3" identity device inode overflow
	[[ -n "${CFTUNNEL_NAMESPACE_ROOT_PATHS:-}" ]] && service_self_uid_namespace || return 1
	overflow="$(cat /proc/sys/kernel/overflowuid)" || return 1
	[[ "$owner" == "$overflow" ]] || return 1
	identity="$(stat -c '%d:%i' -- "$path")" || return 1
	device="${identity%%:*}"; inode="${identity#*:}"
	jq -e --arg path "$path" --arg mode "$mode" --arg device "$device" --arg inode "$inode" \
		'any(.[]; .path == $path and .mode == $mode and .device == $device and .inode == $inode)' \
		<<< "$CFTUNNEL_NAMESPACE_ROOT_PATHS" >/dev/null 2>&1
}

service_root_paths_snapshot() {
	local path component cursor owner mode metadata result='[]'
	local -a parts=()
	[[ "${CFTUNNEL_SERVICE_UID:-}" == "$EUID" && "$EUID" != 0 ]] || return 1
	if service_self_uid_namespace; then service_error namespace_metadata_capture; return 1; fi
	for path in "$@"; do
		if [[ -f "$path" ]]; then
			[[ ! -L "$path" ]] || return 1
			service_safe_directory "${path%/*}" >/dev/null 2>&1 || service_safe_directory "${path%/*}" 0 >/dev/null || return 1
		else
			service_safe_directory "$path" >/dev/null || return 1
		fi
		IFS=/ read -r -a parts <<< "$path"
		cursor=""
		for component in "${parts[@]}"; do
			[[ -n "$component" ]] || continue
			cursor+="/$component"
			[[ -e "$cursor" && ! -L "$cursor" ]] || continue
			owner="$(stat -c '%u' -- "$cursor")" || return 1
			[[ "$owner" == 0 ]] || continue
			mode="$(stat -c '%a' -- "$cursor")" || return 1
			metadata="$(stat -c '%d:%i' -- "$cursor")" || return 1
			result="$(jq -c --arg path "$cursor" --arg mode "$mode" --arg device "${metadata%%:*}" --arg inode "${metadata#*:}" \
				'. + [{path:$path,mode:$mode,device:$device,inode:$inode}] | unique_by(.path)' <<< "$result")" || return 1
		done
	done
	printf '%s\n' "$result"
}

service_root_paths_validate() {
	local data="$1" entry path owner mode identity
	service_root_paths_shape "$data" || { service_error invalid_root_metadata; return 1; }
	while IFS= read -r entry; do
		path="$(jq -r .path <<< "$entry")" || return 1
		[[ ( -d "$path" || -f "$path" ) && ! -L "$path" ]] || { service_error changed_root_metadata; return 1; }
		owner="$(stat -c '%u' -- "$path")" || return 1
		mode="$(stat -c '%a' -- "$path")" || return 1
		identity="$(stat -c '%d:%i' -- "$path")" || return 1
		[[ "$owner" == 0 ]] || service_namespace_root_matches "$path" "$owner" "$mode" || { service_error changed_root_metadata; return 1; }
		jq -e --arg mode "$mode" --arg device "${identity%%:*}" --arg inode "${identity#*:}" \
			'.mode == $mode and .device == $device and .inode == $inode' <<< "$entry" >/dev/null || { service_error changed_root_metadata; return 1; }
	done < <(jq -c '.[]' <<< "$data")
}
