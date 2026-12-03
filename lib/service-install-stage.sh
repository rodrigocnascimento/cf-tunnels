#!/usr/bin/env bash
set -euo pipefail

[[ -z "${_CFTUNNEL_SERVICE_INSTALL_STAGE_LOADED:-}" ]] || return 0
_CFTUNNEL_SERVICE_INSTALL_STAGE_LOADED=1

# Internal CFTUNNEL-020 installation staging boundary. Not wired to the legacy
# installer yet. Call service_resolve_paths first. Sourcing performs no
# discovery, write or service call. The staged candidate record and payloads are
# handed to service_install_publish, which owns the transaction and the lock.

service_stage_digest() {
	local hash
	hash="$(sha256sum -- "$1")" || return 1
	printf '%s\n' "${hash%% *}"
}

service_stage_private_directory() {
	local path="${1:-}"
	service_safe_directory "$path" >/dev/null || return 1
	[[ -d "$path" && "$(stat -c '%u:%a' -- "$path")" == "$EUID:700" ]] || { service_error unsafe_stage_directory; return 1; }
}

# Private install directory plus the candidate-record location. The directory is
# created mode 700 on first use; every later call revalidates ownership/mode.
service_stage_install_directory() {
	local directory
	[[ -n "${CFTUNNEL_SERVICE_STATE_DIR:-}" && "${CFTUNNEL_SERVICE_UID:-}" == "$EUID" && "$EUID" != 0 ]] || { service_error paths_uninitialized; return 1; }
	directory="$CFTUNNEL_SERVICE_STATE_DIR/install"
	if [[ ! -e "$directory" ]]; then
		service_safe_directory "$CFTUNNEL_SERVICE_STATE_DIR" >/dev/null || return 1
		umask 077
		mkdir -p -- "$directory" || return 1
	fi
	service_stage_private_directory "$directory" || return 1
	printf '%s\n' "$directory"
}

service_stage_candidate_path() {
	local directory
	directory="$(service_stage_install_directory)" || return 1
	printf '%s/candidate.json\n' "$directory"
}

# A dependency executable must be an absolute readable regular file with a
# single hard link, executable by us, not world-writable, and it must actually
# run and report a version. Root-owned global binaries are permitted as copy
# sources; the source is never modified.
service_stage_validate_executable() {
	local path="${1:-}" owner mode output
	[[ "$path" == /* && "$path" != *[[:cntrl:]]* ]] || { service_error unsafe_dependency; return 1; }
	service_safe_directory "${path%/*}" >/dev/null 2>&1 || service_safe_directory "${path%/*}" 0 >/dev/null || return 1
	[[ -f "$path" && ! -L "$path" && -r "$path" && -x "$path" ]] || { service_error unsafe_dependency; return 1; }
	[[ "$(stat -c '%h' -- "$path")" == 1 ]] || { service_error unsafe_dependency; return 1; }
	owner="$(stat -c '%u' -- "$path")" || return 1
	mode="$(stat -c '%a' -- "$path")" || return 1
	[[ "$owner" == "$EUID" || "$owner" == 0 ]] || { service_error foreign_dependency; return 1; }
	(( (8#$mode & 0002) == 0 )) || { service_error unsafe_dependency; return 1; }
	output="$("$path" --version 2>/dev/null)" || { service_error invalid_dependency; return 1; }
	[[ -n "$output" ]] || { service_error invalid_dependency; return 1; }
}

# Stage a managed dependency into the payload directory. Payloads are mode 600
# (content-addressed private files for the publication boundary); the copy is
# validated by digest, and the source is validated by execution before copying.
service_stage_dependency_managed() {
	local source="${1:-}" payloads="${2:-}" hash
	service_stage_validate_executable "$source" || return 1
	service_stage_private_directory "$payloads" || return 1
	hash="$(service_stage_digest "$source")" || return 1
	if [[ -e "$payloads/$hash" ]]; then
		[[ "$(service_stage_digest "$payloads/$hash")" == "$hash" ]] || { service_error damaged_payload; return 1; }
	else
		cp -- "$source" "$payloads/$hash" || return 1
	fi
	chmod 600 "$payloads/$hash" || return 1
	jq -cn --arg path "$CFTUNNEL_SERVICE_BIN_DIR/cloudflared" --arg value "$hash" \
		'{dependency:{path:$path,ownership:"managed"},artifact:{path:$path,kind:"file",value:$value}}'
}

# A borrowed dependency is validated and referenced in place; it is never copied
# or published, and no artifact grants publication authority over its path.
service_stage_dependency_borrowed() {
	local path="${1:-}" payloads="${2:-}"
	service_stage_validate_executable "$path" || return 1
	service_stage_private_directory "$payloads" || return 1
	[[ "$path" != "$CFTUNNEL_SERVICE_BIN_DIR/cloudflared" ]] || { service_error invalid_dependency; return 1; }
	jq -cn --arg path "$path" '{dependency:{path:$path,ownership:"borrowed"}}'
}

# Bounded read-only system-manager inventory. This is the only permitted
# system-manager read (explicit legacy inventory); it never enables, starts or
# mutates anything. Overridable seam for tests.
service_stage_system_unit_files() {
	command -v systemctl >/dev/null 2>&1 || return 1
	command -v timeout >/dev/null 2>&1 || return 1
	timeout --kill-after=1s "${CFTUNNEL_SERVICE_BOUNDED_SECONDS:-5}s" env LC_ALL=C \
		systemctl --no-pager --no-ask-password list-unit-files 'cloudflared@*.service'
}

# Read-only legacy inventory. A global command link, a global system template or
# system-manager cloudflared instances must never be overwritten by a user
# install; they route the operator to explicit migration instead. System-manager
# unavailability is reported as unknown, never as absence.
service_stage_legacy_state() {
	local link_state template_state units_state resolved listing rc=0
	resolved="$(command -v cftunnel 2>/dev/null || true)"
	if [[ -z "$resolved" ]]; then
		link_state=absent
	elif [[ "$resolved" == "$CFTUNNEL_SERVICE_BIN_DIR/cftunnel" ]]; then
		link_state=owned
	elif [[ "$(readlink -f -- "$resolved" 2>/dev/null || true)" == "$CFTUNNEL_SERVICE_BIN_DIR/cftunnel" ]]; then
		link_state=owned
	else
		link_state=foreign
	fi
	if [[ -e "$CFTUNNEL_SERVICE_GLOBAL_TEMPLATE" || -L "$CFTUNNEL_SERVICE_GLOBAL_TEMPLATE" ]]; then
		template_state=present
	else
		template_state=absent
	fi
	units_state=unknown
	listing="$(service_stage_system_unit_files 2>/dev/null)" || rc=$?
	if [[ "$rc" -eq 0 ]]; then
		if [[ "$listing" == *"cloudflared@"* ]]; then units_state=present; else units_state=absent; fi
	elif [[ "$rc" -eq 1 && "$listing" == *"0 unit files listed."* ]]; then
		# systemd 255+ exits 1 when a pattern matches zero unit files.
		units_state=absent
	fi
	jq -cn --arg link "$link_state" --arg template "$template_state" --arg units "$units_state" --arg global_template "$CFTUNNEL_SERVICE_GLOBAL_TEMPLATE" \
		'{cftunnel_link:$link,system_template:$template,system_units:$units,system_template_path:$global_template,
		  legacy_present:($link == "foreign" or $template == "present" or $units == "present")}'
}

# Read-only PATH/resolution state. Reports whether the owned bin directory is on
# PATH and what the current shell resolves, so the installer can issue precise
# guidance without editing startup files or the system PATH.
service_stage_path_state() {
	local directory="$CFTUNNEL_SERVICE_BIN_DIR" resolved resolution=absent on_path=false guidance=""
	case ":$PATH:" in *":$directory:"*) on_path=true ;; esac
	resolved="$(command -v cftunnel 2>/dev/null || true)"
	if [[ -n "$resolved" ]]; then
		if [[ "$resolved" == "$directory/cftunnel" || "$(readlink -f -- "$resolved" 2>/dev/null || true)" == "$directory/cftunnel" ]]; then
			resolution=owned
		else
			resolution=foreign
		fi
	fi
	if [[ "$on_path" == false ]]; then
		guidance="add $directory to PATH (for example, export PATH=\"$directory:\$PATH\")"
	elif [[ "$resolution" == foreign ]]; then
		guidance="another cftunnel resolves first ($resolved); reorder PATH so $directory wins"
	elif [[ "$resolution" == absent ]]; then
		guidance="no cftunnel on PATH yet; open a new shell after installation"
	fi
	jq -cn --arg directory "$directory" --argjson on_path "$on_path" --arg resolution "$resolution" \
		--arg resolved "$resolved" --arg guidance "$guidance" \
		'{bin_dir:$directory,on_path:$on_path,resolution:$resolution,resolved_path:$resolved,guidance:$guidance}'
}

# Write a private content-addressed payload from stdin; prints its SHA-256.
service_stage_put_payload() {
	local payloads="${1:-}" tmp hash
	service_stage_private_directory "$payloads" || return 1
	umask 077
	tmp="$(mktemp "$payloads/.stage.XXXXXX")" || return 1
	if ! cat > "$tmp"; then rm -f -- "$tmp"; return 1; fi
	chmod 600 "$tmp" || { rm -f -- "$tmp"; return 1; }
	hash="$(service_stage_digest "$tmp")" || { rm -f -- "$tmp"; return 1; }
	mv -fT -- "$tmp" "$payloads/$hash" || { rm -f -- "$tmp"; return 1; }
	printf '%s\n' "$hash"
}

# Assemble the candidate ownership record and its payloads. The candidate always
# carries the template, the active pointer and (unless link_mode is no-link) the
# CLI entry link; a managed dependency also carries the owned binary. Existing
# units and any old artifact not replaced here are preserved, so publication
# never silently drops ownership. Replacing a managed binary with a borrowed one
# is a separate explicit adoption workflow and fails closed here.
service_stage_candidate() {
	local candidate="${1:-}" payloads="${2:-}" kind="${3:-}" target="${4:-}" app_version="${5:-}" runtime_version="${6:-}"
	local dependency="${7:-}" link_mode="${8:-link}" bin_hash="${9:-}"
	local template_hash artifacts units old='null' dep_path dep_ownership directory artifact path
	umask 077
	[[ -n "${CFTUNNEL_SERVICE_TEMPLATE:-}" && "${CFTUNNEL_SERVICE_UID:-}" == "$EUID" && "$EUID" != 0 ]] || { service_error paths_uninitialized; return 1; }
	case "$kind" in source | release) : ;; *) service_error invalid_install_kind; return 1 ;; esac
	[[ "$target" == /* && "$target" != *[[:cntrl:]]* ]] || { service_error invalid_target; return 1; }
	service_safe_directory "$target" >/dev/null 2>&1 || { service_error invalid_target; return 1; }
	[[ -n "$app_version" && -n "$runtime_version" ]] || { service_error invalid_version; return 1; }
	[[ "$link_mode" == link || "$link_mode" == no-link ]] || { service_error invalid_link_mode; return 1; }
	case "$kind" in
	release)
		[[ "$target" == "$CFTUNNEL_SERVICE_DATA_DIR/releases/"* && "${target#"$CFTUNNEL_SERVICE_DATA_DIR/releases/"}" != */* ]] || { service_error invalid_target; return 1; }
		;;
	esac
	jq -e 'type == "object" and (keys | sort) == ["ownership","path"] and (.path | type == "string" and startswith("/")) and (.ownership == "managed" or .ownership == "borrowed")' <<< "$dependency" >/dev/null 2>&1 || { service_error invalid_dependency; return 1; }
	dep_path="$(jq -r .path <<< "$dependency")"
	dep_ownership="$(jq -r .ownership <<< "$dependency")"
	directory="$(service_stage_install_directory)" || return 1
	[[ "$candidate" == "$directory/"* && "${candidate#"$directory/"}" != */* ]] || { service_error unsafe_candidate_path; return 1; }
	service_stage_private_directory "$payloads" || return 1
	if [[ "$dep_ownership" == managed ]]; then
		[[ -n "$bin_hash" && "$dep_path" == "$CFTUNNEL_SERVICE_BIN_DIR/cloudflared" ]] || { service_error invalid_dependency; return 1; }
		[[ -f "$payloads/$bin_hash" && "$(service_stage_digest "$payloads/$bin_hash")" == "$bin_hash" ]] || { service_error damaged_payload; return 1; }
	elif [[ -n "$bin_hash" ]]; then
		service_error invalid_dependency; return 1
	fi

	template_hash="$(service_user_template | service_stage_put_payload "$payloads")" || return 1
	artifacts="$(jq -cn --arg path "$CFTUNNEL_SERVICE_TEMPLATE" --arg value "$template_hash" '[{path:$path,kind:"file",value:$value}]')" || return 1
	artifacts="$(jq -c --arg path "$CFTUNNEL_SERVICE_CURRENT" --arg value "$target" '. + [{path:$path,kind:"symlink",value:$value}]' <<< "$artifacts")" || return 1
	if [[ "$link_mode" == link ]]; then
		artifacts="$(jq -c --arg path "$CFTUNNEL_SERVICE_BIN_DIR/cftunnel" --arg value "$CFTUNNEL_SERVICE_CURRENT/run.sh" '. + [{path:$path,kind:"symlink",value:$value}]' <<< "$artifacts")" || return 1
	fi
	if [[ "$dep_ownership" == managed ]]; then
		artifacts="$(jq -c --arg path "$CFTUNNEL_SERVICE_BIN_DIR/cloudflared" --arg value "$bin_hash" '. + [{path:$path,kind:"file",value:$value}]' <<< "$artifacts")" || return 1
	fi

	local record
	record="$(service_install_record_path)" || return 1
	if [[ -e "$record" || -L "$record" ]]; then
		service_install_record_validate "$record" || return 1
		old="$(cat -- "$record")" || return 1
	fi
	if [[ "$old" != null ]]; then
		while IFS= read -r artifact; do
			path="$(jq -r .path <<< "$artifact")"
			if jq -e --arg path "$path" 'any(.[]; .path == $path)' <<< "$artifacts" >/dev/null; then continue; fi
			if [[ "$path" == "$CFTUNNEL_SERVICE_BIN_DIR/cloudflared" ]]; then
				service_error dependency_adoption_required; return 1
			fi
			artifacts="$(jq -c --argjson artifact "$artifact" '. + [$artifact]' <<< "$artifacts")" || return 1
		done < <(jq -c '.artifacts[]' <<< "$old")
	fi

	if [[ "$old" == null ]]; then
		units='[]'
	else
		units="$(jq -c '.units' <<< "$old")" || return 1
	fi
	jq -cn --argjson uid "$EUID" --arg kind "$kind" --arg target "$target" --arg app "$app_version" --arg runtime "$runtime_version" \
		--arg template "$CFTUNNEL_SERVICE_TEMPLATE" --argjson dependency "$dependency" --argjson artifacts "$artifacts" --argjson units "$units" '
		{schema_version:1,uid:$uid,install_kind:$kind,active_target:$target,application_version:$app,runtime_version:$runtime,
		 template:$template,dependency:$dependency,artifacts:$artifacts,units:$units}' > "$candidate" || return 1
	chmod 600 "$candidate" || return 1
	local -a root_inputs=("$CFTUNNEL_SERVICE_HOME" "$CFTUNNEL_SERVICE_BIN_DIR" "$CFTUNNEL_SERVICE_DATA_DIR" "$CFTUNNEL_SERVICE_CONFIG_DIR" "$CFTUNNEL_SERVICE_STATE_DIR" "$target")
	[[ "$dep_ownership" != borrowed ]] || root_inputs+=("$dep_path")
	local root_paths=""
	if root_paths="$(service_root_paths_snapshot "${root_inputs[@]}" 2>/dev/null)"; then
		local data
		data="$(jq --argjson rp "$root_paths" '. + {root_paths:$rp}' "$candidate")" || return 1
		printf '%s\n' "$data" > "$candidate" || return 1
		chmod 600 "$candidate" || return 1
	elif [[ "$old" != null ]] && jq -e 'has("root_paths")' <<< "$old" >/dev/null; then
		local data
		data="$(jq --argjson rp "$(jq -c .root_paths <<< "$old")" '. + {root_paths:$rp}' "$candidate")" || return 1
		printf '%s\n' "$data" > "$candidate" || return 1
		chmod 600 "$candidate" || return 1
	fi
	service_install_record_validate "$candidate" || return 1
	printf '%s\n' "$candidate"
}
