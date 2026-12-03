#!/usr/bin/env bash
set -euo pipefail

[[ -z "${_CFTUNNEL_SERVICE_INSTALL_LOADED:-}" ]] || return 0
_CFTUNNEL_SERVICE_INSTALL_LOADED=1

# Internal CFTUNNEL-020 ownership boundary; not wired to the legacy installer.
# Call service_resolve_paths first. No discovery or writes at source time.
service_install_record_path() {
	[[ "${CFTUNNEL_SERVICE_UID:-}" == "$EUID" && "$EUID" != 0 && -n "${CFTUNNEL_SERVICE_STATE_DIR:-}" ]] || { service_error paths_uninitialized; return 1; }
	printf '%s/install/ownership.json\n' "$CFTUNNEL_SERVICE_STATE_DIR"
}

service_install_private_file() {
	local path="$1"
	service_safe_directory "${path%/*}" >/dev/null || return 1
	[[ -f "$path" && ! -L "$path" ]] || { service_error unsafe_record; return 1; }
	[[ "$(stat -c '%u:%a' -- "$path")" == "$EUID:600" && "$(stat -c '%h' -- "$path")" == 1 ]] || { service_error unsafe_record; return 1; }
}

# Only this small set of installation artifacts can be owned by the publisher.
# Release directory contents are verified by the runtime manifest separately.
service_install_artifact_allowed() {
	case "$1" in
	"$CFTUNNEL_SERVICE_TEMPLATE" | "$CFTUNNEL_SERVICE_CURRENT" | "$CFTUNNEL_SERVICE_BIN_DIR/cftunnel" | "$CFTUNNEL_SERVICE_BIN_DIR/cloudflared") return 0 ;;
	*) service_error unmanaged_path ;;
	esac
}

service_install_record_validate() {
	local path="${1:-}" data unit config expected artifact kind target
	service_install_record_path >/dev/null || return 1
	service_install_private_file "$path" || return 1
	data="$(jq -cs 'if length == 1 then .[0] else error("multiple records") end' -- "$path" 2>/dev/null)" || { service_error corrupt_record; return 1; }
	# Reject unknown fields: this record is authority to mutate, not extensible
	# account metadata. Duplicate identities and unsupported revisions fail closed.
	jq -e --argjson uid "$EUID" --arg template "$CFTUNNEL_SERVICE_TEMPLATE" '
		def keys_are($k): (keys | sort) == ($k | sort);
		def text: type == "string" and length > 0 and (test("[\u0000-\u001f\u007f]") | not);
		(del(.root_paths) | keys_are(["schema_version","uid","install_kind","active_target","application_version","runtime_version","template","dependency","artifacts","units"])) and
		.schema_version == 1 and .uid == $uid and
		(.install_kind == "source" or .install_kind == "release") and
		(.active_target | text) and (.application_version | text) and (.runtime_version | text) and
		.template == $template and
		(.dependency | keys_are(["path","ownership"]) and (.path | text) and (.ownership == "managed" or .ownership == "borrowed")) and
		(.artifacts | type == "array" and length > 0 and all(.[];
			keys_are(["path","kind","value"]) and (.path | text) and
			((.kind == "file" and (.value | type == "string" and test("^[a-f0-9]{64}$"))) or (.kind == "symlink" and (.value | text))))) and
		([.artifacts[].path] | length == (unique | length)) and
		(.units | type == "array" and all(.[]; keys_are(["manager","unit","config"]) and .manager == "user" and (.unit | text) and (.config | text))) and
		([.units[].unit] | length == (unique | length))
	' <<< "$data" >/dev/null 2>&1 || { service_error corrupt_record; return 1; }
	if jq -e 'has("root_paths")' <<< "$data" >/dev/null; then
		service_root_paths_validate "$(jq -c .root_paths <<< "$data")" || return 1
	fi
	target="$(jq -r .active_target <<< "$data")"
	[[ "$target" == /* ]] || { service_error corrupt_record; return 1; }
	service_safe_directory "$target" >/dev/null || return 1
	if [[ "$(jq -r .install_kind <<< "$data")" == release ]]; then
		[[ "$target" == "$CFTUNNEL_SERVICE_DATA_DIR/releases/"* && "${target#"$CFTUNNEL_SERVICE_DATA_DIR/releases/"}" != */* ]] || { service_error corrupt_record; return 1; }
	fi
	target="$(jq -r .dependency.path <<< "$data")"
	[[ "$target" == /* && "$target" != */../* && "$target" != */./* && "$target" != */.. && "$target" != */. ]] || { service_error corrupt_record; return 1; }
	if [[ "$(jq -r .dependency.ownership <<< "$data")" == borrowed ]]; then
		# A borrowed system binary is read-only; permit root-owned ancestors,
		# but never grant publication authority over its path.
		service_safe_directory "${target%/*}" >/dev/null 2>&1 || service_safe_directory "${target%/*}" 0 >/dev/null || return 1
	else
		service_safe_directory "${target%/*}" >/dev/null || return 1
	fi
	if [[ "$(jq -r .dependency.ownership <<< "$data")" == managed ]]; then
		[[ "$target" == "$CFTUNNEL_SERVICE_BIN_DIR/cloudflared" ]] || { service_error corrupt_record; return 1; }
	fi
	while IFS= read -r artifact; do
		target="$(jq -r .path <<< "$artifact")"
		service_install_artifact_allowed "$target" || return 1
		kind="$(jq -r .kind <<< "$artifact")"
		if [[ "$kind" == symlink ]]; then
			[[ "$target" != "$CFTUNNEL_SERVICE_TEMPLATE" && "$target" != "$CFTUNNEL_SERVICE_BIN_DIR/cloudflared" ]] || { service_error corrupt_record; return 1; }
			expected="$(jq -r .value <<< "$artifact")"
			if [[ "$target" == "$CFTUNNEL_SERVICE_CURRENT" ]]; then
				[[ "$expected" == "$(jq -r .active_target <<< "$data")" ]] || { service_error corrupt_record; return 1; }
			else
				[[ "$expected" == "$CFTUNNEL_SERVICE_CURRENT/run.sh" ]] || { service_error corrupt_record; return 1; }
			fi
		elif [[ "$target" == "$CFTUNNEL_SERVICE_CURRENT" ]]; then
			service_error corrupt_record; return 1
		fi
		if [[ "$target" == "$CFTUNNEL_SERVICE_BIN_DIR/cloudflared" ]]; then
			[[ "$(jq -r .dependency.ownership <<< "$data")" == managed ]] || { service_error corrupt_record; return 1; }
		fi
	done < <(jq -c '.artifacts[]' <<< "$data")
	while IFS= read -r artifact; do
		unit="$(jq -r .unit <<< "$artifact")"
		service_validate_unit "$unit" || return 1
		config="$(jq -r .config <<< "$artifact")"
		# Strip the unit suffix before mapping; never consult a global zone.
		target="${unit#cloudflared@}"
		service_config_path_allowed "${target%.service}" "$config" || { service_error corrupt_record; return 1; }
	done < <(jq -c '.units[]' <<< "$data")
}

# Read-only classification. A matching digest is necessary but not sufficient:
# unsafe parents, symlinks, foreign ownership and unexpected file types conflict.
service_install_artifact_state() {
	local path="$1" kind="$2" value="$3" actual mode
	service_install_artifact_allowed "$path" || return 1
	service_safe_directory "${path%/*}" >/dev/null || return 1
	if [[ ! -e "$path" && ! -L "$path" ]]; then printf 'missing\n'; return 0; fi
	if [[ "$(stat -c '%u' -- "$path")" != "$EUID" ]]; then printf 'conflicting\n'; return 0; fi
	case "$kind" in
	symlink) [[ -L "$path" && "$(readlink -- "$path")" == "$value" ]] || { printf 'conflicting\n'; return 0; } ;;
	file)
		[[ -f "$path" && ! -L "$path" ]] || { printf 'conflicting\n'; return 0; }
		mode="$(stat -c '%a' -- "$path")" || return 1
		(( (8#$mode & 0022) == 0 )) || { printf 'conflicting\n'; return 0; }
		actual="$(sha256sum -- "$path")" || return 1
		[[ "${actual%% *}" == "$value" ]] || { printf 'conflicting\n'; return 0; } ;;
	*) service_error corrupt_record; return 1 ;;
	esac
	printf 'owned\n'
}

service_install_owned_units() {
	local path
	path="$(service_install_record_path)" || return 1
	[[ -e "$path" || -L "$path" ]] || { service_error missing_record; return 1; }
	service_install_record_validate "$path" || return 1
	jq -r '.units[].unit' -- "$path"
}

# Effective user-manager view of a recorded unit. A unit is "owned" only when
# the manager loads it from our recorded template with no drop-ins, no generator
# source and no transient shadow, and the template is a regular own file that
# group/other cannot write. This separates the unit we installed from a
# same-named foreign or modified unit. Read-only query + filesystem ownership.
service_install_unit_effective_state() {
	local unit="${1:-}" template="${2:-}"
	local properties load fragment source dropins transient mode
	[[ -n "${CFTUNNEL_SERVICE_TEMPLATE:-}" && "${CFTUNNEL_SERVICE_UID:-}" == "$EUID" && "$EUID" != 0 ]] || { service_error paths_uninitialized; return 1; }
	service_validate_unit "$unit" || return 1
	[[ "$template" == "$CFTUNNEL_SERVICE_TEMPLATE" ]] || { service_error corrupt_record; return 1; }
	if ! properties="$(service_user_command show \
		--property=LoadState,FragmentPath,SourcePath,DropInPaths,Transient -- "$unit" 2>/dev/null)"; then
		printf 'unknown\n'; return 0
	fi
	load=""; fragment=""; source=""; dropins=""; transient=""
	while IFS='=' read -r name value; do
		case "$name" in
		LoadState) load="$value" ;;
		FragmentPath) fragment="$value" ;;
		SourcePath) source="$value" ;;
		DropInPaths) dropins="$value" ;;
		Transient) transient="$value" ;;
		esac
	done <<< "$properties"
	[[ -n "$load" ]] || { printf 'unknown\n'; return 0; }
	if [[ "$load" == not-found ]]; then
		# A not-found unit whose template still exists is a stale or masked
		# manager view, not a missing installation; never report it as absence.
		[[ -e "$template" ]] && { printf 'unknown\n'; return 0; }
		printf 'missing\n'; return 0
	fi
	[[ "$transient" == yes ]] && { printf 'conflicting\n'; return 0; }
	[[ -z "$dropins" ]] || { printf 'conflicting\n'; return 0; }
	[[ -z "$source" ]] || { printf 'conflicting\n'; return 0; }
	[[ "$fragment" == "$template" ]] || { printf 'unmanaged\n'; return 0; }
	[[ -f "$template" && ! -L "$template" ]] || { printf 'conflicting\n'; return 0; }
	[[ "$(stat -c '%u' -- "$template")" == "$EUID" ]] || { printf 'conflicting\n'; return 0; }
	mode="$(stat -c '%a' -- "$template")" || return 1
	(( (8#$mode & 0022) == 0 )) || { printf 'conflicting\n'; return 0; }
	printf 'owned\n'
}

# Boot enablement is a separate fact from ownership. `enabled` means a
# default.target wants link exists, is owned by us and resolves to our template.
# A foreign, misdirected or unreadable link is `conflicting`; absence is
# `disabled`. Read-only.
service_install_unit_enablement_state() {
	local unit="${1:-}" link target
	[[ -n "${CFTUNNEL_SERVICE_CONFIG_DIR:-}" && "${CFTUNNEL_SERVICE_UID:-}" == "$EUID" && "$EUID" != 0 ]] || { service_error paths_uninitialized; return 1; }
	service_validate_unit "$unit" || return 1
	link="$CFTUNNEL_SERVICE_CONFIG_DIR/default.target.wants/$unit"
	if [[ ! -e "$link" && ! -L "$link" ]]; then printf 'disabled\n'; return 0; fi
	service_safe_directory "${link%/*}" >/dev/null || { printf 'conflicting\n'; return 0; }
	[[ -L "$link" && "$(stat -c '%u' -- "$link")" == "$EUID" ]] || { printf 'conflicting\n'; return 0; }
	[[ -e "$CFTUNNEL_SERVICE_TEMPLATE" ]] || { printf 'conflicting\n'; return 0; }
	target="$(readlink -f -- "$link" 2>/dev/null)" || { printf 'conflicting\n'; return 0; }
	[[ "$target" == "$(readlink -f -- "$CFTUNNEL_SERVICE_TEMPLATE")" ]] || { printf 'conflicting\n'; return 0; }
	printf 'enabled\n'
}

# Aggregate effective ownership for every recorded unit. Requires a valid
# record; prints {"units":[{"unit","state"}],"owned":bool}. `owned` is true only
# when every recorded unit is owned. An unqueryable manager yields `unknown`
# per unit and `owned:false`; it is never treated as absence or success.
service_install_verify_units() {
	local record unit state result='[]' owned=true
	[[ -n "${CFTUNNEL_SERVICE_TEMPLATE:-}" && "${CFTUNNEL_SERVICE_UID:-}" == "$EUID" && "$EUID" != 0 ]] || { service_error paths_uninitialized; return 1; }
	record="$(service_install_record_path)" || return 1
	service_install_record_validate "$record" || return 1
	while IFS= read -r unit; do
		[[ -n "$unit" ]] || continue
		state="$(service_install_unit_effective_state "$unit" "$CFTUNNEL_SERVICE_TEMPLATE")" || state=unknown
		[[ "$state" == owned ]] || owned=false
		result="$(jq -c --arg unit "$unit" --arg state "$state" '. + [{unit:$unit,state:$state}]' <<< "$result")" || return 1
	done < <(jq -r '.units[].unit' "$record")
	jq -cn --argjson units "$result" --argjson owned "$owned" '{units:$units,owned:$owned}'
}

# Execute a mutation under the shared installation lock. The descriptor belongs
# to a subshell, so returns/signals release it without closing caller descriptors.
# flock is an explicit runtime dependency. No waiting or password interaction.
service_install_with_lock() (
	local record directory lock fd
	record="$(service_install_record_path)" || exit 1
	directory="${record%/*}"
	service_safe_directory "$directory" >/dev/null || exit 1
	command -v flock >/dev/null 2>&1 || { service_error locking_unavailable; exit 1; }
	umask 077
	mkdir -p -- "$directory" || exit 1
	[[ "$(stat -c '%u:%a' -- "$directory")" == "$EUID:700" ]] || { service_error unsafe_install_state; exit 1; }
	lock="$directory/lock"
	if [[ -e "$lock" || -L "$lock" ]]; then
		service_install_private_file "$lock" || exit 1
		[[ "$(stat -c '%h' -- "$lock")" == 1 ]] || { service_error unsafe_lock; exit 1; }
	fi
	exec {fd}>> "$lock" || exit 1
	service_install_private_file "$lock" || exit 1
	[[ "$(stat -c '%h' -- "$lock")" == 1 && "$(stat -Lc '%d:%i' -- "/proc/$BASHPID/fd/$fd")" == "$(stat -c '%d:%i' -- "$lock")" ]] || { service_error unsafe_lock; exit 1; }
	flock --exclusive --nonblock "$fd" || { service_error installation_busy; exit 1; }
	# Only the fixed recovery callback may enter while durable state exists.
	if [[ "${1:-}" != service_install_recover_locked || "$#" != 1 ]]; then
		[[ ! -e "$directory/transaction" && ! -L "$directory/transaction" ]] || { service_error recovery_required; exit 1; }
	fi
	CFTUNNEL_INSTALL_LOCK_PID="$BASHPID"
	"$@"
)
