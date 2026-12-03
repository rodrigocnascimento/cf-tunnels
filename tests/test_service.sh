#!/usr/bin/env bash
set -euo pipefail
umask 077

source "$PROJECT_DIR/tests/runner-lib.sh"
source "$PROJECT_DIR/lib/service.sh"

service_test_context() {
	unset RUN_USER XDG_DATA_HOME XDG_CONFIG_HOME XDG_STATE_HOME DBUS_SESSION_BUS_ADDRESS
	getent() {
		[[ "${1:-}" == passwd && "${2:-}" == "$EUID" ]] || return 1
		printf 'fixture:x:%s:%s::%s:/bin/bash\n' "$EUID" "$(id -g)" "$HOME"
	}
	service_resolve_paths
}

service_test_socket() {
	service_test_context
	command -v python3 >/dev/null 2>&1 || die 'python3 is required for isolated service socket fixtures'
	export XDG_RUNTIME_DIR="$HOME/runtime"
	mkdir -m 700 "$XDG_RUNTIME_DIR"
	python3 - "$XDG_RUNTIME_DIR/bus" <<'PY'
import socket
import sys
sock = socket.socket(socket.AF_UNIX)
sock.bind(sys.argv[1])
sock.close()
PY
}

test_service_runtime_rejects_wrong_uid_before_any_path_discovery() {
	CFTUNNEL_SERVICE_UID=0
	local log="$HOME/wrong-uid-effects"
	service_safe_directory() { printf 'path\n' >> "$log"; return 0; }
	if service_runtime_context >/dev/null 2>&1; then exit 1; fi
	assert_file_not_exists "$log"
}

test_service_source_has_no_external_effects() {
	local log="$HOME/source-effects"
	id() { printf 'id\n' >> "$log"; return 99; }
	getent() { printf 'getent\n' >> "$log"; return 99; }
	systemctl() { printf 'systemctl\n' >> "$log"; return 99; }
	loginctl() { printf 'loginctl\n' >> "$log"; return 99; }
	sudo() { printf 'sudo\n' >> "$log"; return 99; }
	unset _CFTUNNEL_SERVICE_LOADED
	source "$PROJECT_DIR/lib/service.sh"
	assert_file_not_exists "$log" 'module loading must be passive'
}

test_service_paths_use_login_home_not_untrusted_home_variable() {
	local fixture_login_home="$HOME/login home"
	mkdir -m 700 "$fixture_login_home"
	unset RUN_USER XDG_DATA_HOME XDG_CONFIG_HOME XDG_STATE_HOME
	getent() { printf 'fixture:x:%s:%s::%s:/bin/bash\n' "$EUID" "$(id -g)" "$fixture_login_home"; }
	service_resolve_paths
	assert_eq "$fixture_login_home" "$CFTUNNEL_SERVICE_HOME"
	assert_eq "$fixture_login_home/.local/bin" "$CFTUNNEL_SERVICE_BIN_DIR"
	assert_eq "$fixture_login_home/.config/systemd/user/cloudflared@.service" "$CFTUNNEL_SERVICE_TEMPLATE"
	assert_dir_not_exists "$fixture_login_home/.local" 'resolving paths is read-only'
}

test_service_paths_accept_absolute_owned_xdg_and_unicode() {
	service_test_context
	export XDG_DATA_HOME="$HOME/dados com espaço % + (á)"
	export XDG_CONFIG_HOME="$HOME/config"
	export XDG_STATE_HOME="$HOME/state"
	service_resolve_paths
	assert_eq "$XDG_DATA_HOME/cftunnel/current" "$CFTUNNEL_SERVICE_CURRENT"
	assert_eq "$XDG_STATE_HOME/cftunnel" "$CFTUNNEL_SERVICE_STATE_DIR"
	assert_dir_not_exists "$XDG_DATA_HOME"
}

test_service_paths_empty_xdg_uses_defaults() {
	service_test_context
	export XDG_DATA_HOME="" XDG_CONFIG_HOME="" XDG_STATE_HOME=""
	service_resolve_paths
	assert_eq "$HOME/.local/share/cftunnel" "$CFTUNNEL_SERVICE_DATA_DIR"
}

test_service_paths_reject_relative_xdg_and_clear_previous_context() {
	service_test_context
	export XDG_CONFIG_HOME=relative
	if service_resolve_paths >/dev/null 2>&1; then exit 1; fi
	assert_eq '' "${CFTUNNEL_SERVICE_HOME:-}" 'failed initialization cannot retain stale paths'
}

test_service_paths_reject_cross_user_run_user() {
	service_test_context
	RUN_USER=root
	if service_resolve_paths >/dev/null 2>&1; then exit 1; fi
	assert_eq '' "${CFTUNNEL_SERVICE_UID:-}"
}

test_service_paths_reject_symlink_in_derived_service_directory() {
	service_test_context
	export XDG_CONFIG_HOME="$HOME/config"
	mkdir "$XDG_CONFIG_HOME" "$HOME/foreign-target"
	ln -s "$HOME/foreign-target" "$XDG_CONFIG_HOME/systemd"
	if service_resolve_paths >/dev/null 2>&1; then exit 1; fi
	assert_eq '' "${CFTUNNEL_SERVICE_TEMPLATE:-}"
}

test_service_paths_reject_symlink_ancestor() {
	mkdir "$HOME/real"
	ln -s "$HOME/real" "$HOME/link"
	if service_safe_directory "$HOME/link/new" >/dev/null 2>&1; then exit 1; fi
}

test_service_paths_reject_non_directory_and_writable_ancestor() {
	: > "$HOME/file"
	if service_safe_directory "$HOME/file/new" >/dev/null 2>&1; then exit 1; fi
	mkdir "$HOME/shared"
	chmod 777 "$HOME/shared"
	if service_safe_directory "$HOME/shared/new" >/dev/null 2>&1; then exit 1; fi
}

test_service_paths_reject_control_and_traversal() {
	local path
	for path in relative "$HOME/../other" "$HOME/./other" "$HOME/"$'bad\npath'; do
		if service_safe_directory "$path" >/dev/null 2>&1; then exit 1; fi
	done
}

test_service_paths_reject_foreign_root_location() {
	if service_safe_directory /etc/cftunnel-unowned >/dev/null 2>&1; then exit 1; fi
}

test_service_unit_identity_preserves_canonical_zone_spelling() {
	assert_eq 'cloudflared@corterecorte.shop_corterecorte-shop-http.service' "$(service_unit_for corterecorte.shop corterecorte-shop-http)"
	assert_eq 'cloudflared@devmakers.space_devmakers-space-http.service' "$(service_unit_for devmakers.space devmakers-space-http)"
	assert_eq 'cloudflared@homelaberson.space_homelaberson-space-http.service' "$(service_unit_for homelaberson.space homelaberson-space-http)"
	assert_eq 'cloudflared@api.service' "$(service_unit_for '' api)"
}

test_service_instance_rejects_ambiguous_and_unsafe_names() {
	local instance
	for instance in '' _api example.com_api_extra example.com_../api 'example.com_api;id' 'example.com_api%20' example.com_-api Example.COM_api; do
		if service_instance_parts "$instance" >/dev/null 2>&1; then exit 1; fi
	done
}

test_service_config_mapping_is_explicit_and_has_no_zone_global_dependency() {
	CFTUNNEL_SERVICE_HOME="$HOME"
	ZONE=another.example
	assert_eq "$HOME/.cloudflared/zones/example.com/api.yml" "$(service_config_for_instance example.com_api)"
	assert_eq "$HOME/.cloudflared/api.yml" "$(service_config_for_instance api)"
}

test_service_units_reject_non_tunnel_options_and_templates() {
	local unit
	for unit in --system ssh.service cloudflared@.service cloudflared@example.com_api.service.service cloudflared@../api.service; do
		if service_validate_unit "$unit" >/dev/null 2>&1; then exit 1; fi
	done
}

test_service_existing_config_preserves_zoned_flat_fallback_and_precedence() {
	CFTUNNEL_SERVICE_HOME="$HOME"
	mkdir -p "$HOME/.cloudflared/zones/example.com"
	local flat="$HOME/.cloudflared/example.com_api.yml" zoned="$HOME/.cloudflared/zones/example.com/api.yml"
	: > "$flat"; chmod 600 "$flat"
	assert_eq "$flat" "$(service_existing_config_for_instance example.com_api)"
	: > "$zoned"; chmod 600 "$zoned"
	assert_eq "$zoned" "$(service_existing_config_for_instance example.com_api)"
}

test_service_existing_config_does_not_fall_back_from_unsafe_primary() {
	CFTUNNEL_SERVICE_HOME="$HOME"
	mkdir -p "$HOME/.cloudflared/zones/example.com"
	local flat="$HOME/.cloudflared/example.com_api.yml" zoned="$HOME/.cloudflared/zones/example.com/api.yml"
	: > "$flat"; chmod 600 "$flat"
	ln -s "$flat" "$zoned"
	if service_existing_config_for_instance example.com_api >/dev/null 2>&1; then exit 1; fi
}

test_service_existing_config_rejects_public_mode() {
	CFTUNNEL_SERVICE_HOME="$HOME"
	mkdir "$HOME/.cloudflared"
	: > "$HOME/.cloudflared/api.yml"; chmod 644 "$HOME/.cloudflared/api.yml"
	if service_existing_config_for_instance api >/dev/null 2>&1; then exit 1; fi
}

test_service_existing_config_rejects_symlinked_zone_directory() {
	CFTUNNEL_SERVICE_HOME="$HOME"
	mkdir -p "$HOME/.cloudflared/zones" "$HOME/outside"
	: > "$HOME/outside/api.yml"; chmod 600 "$HOME/outside/api.yml"
	ln -s "$HOME/outside" "$HOME/.cloudflared/zones/example.com"
	if service_existing_config_for_instance example.com_api >/dev/null 2>&1; then exit 1; fi
}

test_service_missing_runtime_does_not_create_it() {
	service_test_context
	XDG_RUNTIME_DIR="$HOME/missing-runtime"
	if service_runtime_context >/dev/null 2>&1; then exit 1; fi
	assert_dir_not_exists "$XDG_RUNTIME_DIR"
}

test_service_runtime_accepts_owned_socket_and_exact_guid() {
	service_test_socket
	service_runtime_context
	assert_eq "unix:path=$XDG_RUNTIME_DIR/bus" "$CFTUNNEL_SERVICE_BUS"
	DBUS_SESSION_BUS_ADDRESS="unix:path=$XDG_RUNTIME_DIR/bus,guid=0123456789abcdef0123456789abcdef"
	service_runtime_context
	assert_eq "$DBUS_SESSION_BUS_ADDRESS" "$CFTUNNEL_SERVICE_BUS"
}

test_service_runtime_rejects_foreign_address_lists_and_invalid_guid() {
	service_test_socket
	local address
	for address in unix:path=/run/user/0/bus tcp:host=localhost,port=1234 "unix:path=$XDG_RUNTIME_DIR/bus;unix:path=/other/bus" "unix:path=$XDG_RUNTIME_DIR/bus,guid=bad"; do
		DBUS_SESSION_BUS_ADDRESS="$address"
		if service_runtime_context >/dev/null 2>&1; then exit 1; fi
		assert_eq '' "${CFTUNNEL_SERVICE_BUS:-}"
	done
}

test_service_runtime_rejects_writable_directory_and_fake_bus() {
	service_test_context
	XDG_RUNTIME_DIR="$HOME/runtime"
	mkdir -m 755 "$XDG_RUNTIME_DIR"
	: > "$XDG_RUNTIME_DIR/bus"
	if service_runtime_context >/dev/null 2>&1; then exit 1; fi
	chmod 700 "$XDG_RUNTIME_DIR"
	if service_runtime_context >/dev/null 2>&1; then exit 1; fi
}

test_service_query_always_uses_user_scope_and_no_password() {
	service_test_socket
	local fixture_bin="$HOME/query-bin"
	mkdir "$fixture_bin"
	export CFTUNNEL_SERVICE_TEST_LOG="$HOME/query.log"
	cat > "$fixture_bin/systemctl" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$@" > "$CFTUNNEL_SERVICE_TEST_LOG"
printf 'LoadState=loaded\nActiveState=active\nSubState=running\nUnitFileState=enabled\nMainPID=123\n'
SH
	bash -n "$fixture_bin/systemctl"
	chmod 755 "$fixture_bin/systemctl"
	local output
	output="$(PATH="$fixture_bin:$PATH" service_unit_snapshot cloudflared@example.com_api.service)"
	assert_eq user "$(jq -r .manager <<< "$output")"
	assert_eq active "$(jq -r .status <<< "$output")"
	assert_eq 123 "$(jq -r .main_pid <<< "$output")"
	assert_contains "$(cat "$CFTUNNEL_SERVICE_TEST_LOG")" '--user'
	assert_contains "$(cat "$CFTUNNEL_SERVICE_TEST_LOG")" '--no-ask-password'
	assert_not_contains "$(cat "$CFTUNNEL_SERVICE_TEST_LOG")" '--system'
}

test_service_query_rejects_unsafe_unit_before_runtime_or_subprocess() {
	local log="$HOME/query-effects"
	service_runtime_context() { printf 'runtime\n' >> "$log"; return 0; }
	if service_user_query '--system' >/dev/null 2>&1; then exit 1; fi
	assert_file_not_exists "$log"
}

test_service_query_timeout_cannot_report_stopped_service() {
	service_test_socket
	local fixture_bin="$HOME/timeout-bin"
	mkdir "$fixture_bin"
	cat > "$fixture_bin/systemctl" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
exec sleep 30
SH
	bash -n "$fixture_bin/systemctl"
	chmod 755 "$fixture_bin/systemctl"
	local output
	output="$(PATH="$fixture_bin:$PATH" service_unit_snapshot cloudflared@api.service)"
	assert_eq unavailable "$(jq -r .status <<< "$output")"
	assert_eq unknown "$(jq -r .boot_state <<< "$output")"
}

test_service_snapshot_distinguishes_bus_failure_from_inactive() {
	service_user_query() { return 70; }
	local output
	output="$(service_unit_snapshot cloudflared@api.service)"
	assert_eq unavailable "$(jq -r .status <<< "$output")"
	assert_eq unknown "$(jq -r .boot_state <<< "$output")"
	assert_eq null "$(jq -r .main_pid <<< "$output")"
}

test_service_snapshot_preserves_failed_and_masked_states() {
	service_user_query() { printf 'LoadState=masked\nActiveState=failed\nSubState=failed\nUnitFileState=masked\nMainPID=0\n'; }
	local output
	output="$(service_unit_snapshot cloudflared@api.service)"
	assert_eq failed "$(jq -r .status <<< "$output")"
	assert_eq masked "$(jq -r .boot_state <<< "$output")"
}

test_service_snapshot_preserves_inactive_and_runtime_enablement() {
	service_user_query() { printf 'LoadState=loaded\nActiveState=inactive\nSubState=dead\nUnitFileState=enabled-runtime\nMainPID=0\n'; }
	local output
	output="$(service_unit_snapshot cloudflared@api.service)"
	assert_eq inactive "$(jq -r .status <<< "$output")"
	assert_eq enabled-runtime "$(jq -r .boot_state <<< "$output")"
}

test_service_snapshot_distinguishes_missing_unit_and_invalid_response() {
	service_user_query() { printf 'LoadState=not-found\nActiveState=inactive\n'; }
	local output
	output="$(service_unit_snapshot cloudflared@api.service)"
	assert_eq not-found "$(jq -r .status <<< "$output")"
	service_user_query() { printf 'garbage\n'; }
	output="$(service_unit_snapshot cloudflared@api.service)"
	assert_eq unknown "$(jq -r .status <<< "$output")"
	assert_eq invalid_manager_response "$(jq -r .reason <<< "$output")"
}

source "$PROJECT_DIR/lib/service-install.sh"

service_install_fixture() {
	service_test_context
	mkdir -p "$CFTUNNEL_SERVICE_STATE_DIR/install" "$HOME/checkout"
	chmod 700 "$CFTUNNEL_SERVICE_STATE_DIR/install"
	local record
	record="$(service_install_record_path)"
	jq -n --argjson uid "$EUID" --arg target "$HOME/checkout" --arg template "$CFTUNNEL_SERVICE_TEMPLATE" --arg current "$CFTUNNEL_SERVICE_CURRENT" --arg dep "$HOME/.local/bin/cloudflared" --arg config "$HOME/.cloudflared/zones/example.com/web.yml" '
	{schema_version:1,uid:$uid,install_kind:"source",active_target:$target,application_version:"0.18.1",runtime_version:"0.18.1",template:$template,dependency:{path:$dep,ownership:"borrowed"},artifacts:[{path:$current,kind:"symlink",value:$target}],units:[{manager:"user",unit:"cloudflared@example.com_web.service",config:$config}]}' > "$record"
	chmod 600 "$record"
}

test_service_install_record_exact_inventory() {
	service_install_fixture
	assert_eq 'cloudflared@example.com_web.service' "$(service_install_owned_units)"
	assert_dir_not_exists "$HOME/.cloudflared"
}

test_service_install_record_rejects_unknown_account_fields() {
	service_install_fixture
	local record; record="$(service_install_record_path)"
	local data; data="$(jq '. + {token:"forbidden"}' "$record")"
	printf '%s\n' "$data" > "$record"
	if service_install_owned_units >/dev/null 2>&1; then exit 1; fi
}

test_service_install_record_rejects_duplicate_units() {
	service_install_fixture
	local record; record="$(service_install_record_path)"
	local data; data="$(jq '.units += .units' "$record")"
	printf '%s\n' "$data" > "$record"
	if service_install_owned_units >/dev/null 2>&1; then exit 1; fi
}

test_service_install_record_rejects_cross_zone_config() {
	service_install_fixture
	local record; record="$(service_install_record_path)"
	local data; data="$(jq '.units[0].config |= sub("example.com";"other.com")' "$record")"
	printf '%s\n' "$data" > "$record"
	if service_install_owned_units >/dev/null 2>&1; then exit 1; fi
}

test_service_install_record_rejects_global_artifact() {
	service_install_fixture
	local record; record="$(service_install_record_path)"
	local data; data="$(jq '.artifacts[0].path="/etc/systemd/system/cloudflared@.service"' "$record")"
	printf '%s\n' "$data" > "$record"
	if service_install_owned_units >/dev/null 2>&1; then exit 1; fi
}

test_service_install_record_rejects_public_mode_and_symlink() {
	service_install_fixture
	local record; record="$(service_install_record_path)"
	chmod 644 "$record"
	if service_install_owned_units >/dev/null 2>&1; then exit 1; fi
	chmod 600 "$record"
	mv "$record" "$record.saved"
	ln -s "$record.saved" "$record"
	if service_install_owned_units >/dev/null 2>&1; then exit 1; fi
}

test_service_install_record_missing_does_not_create_state() {
	service_test_context
	if service_install_owned_units >/dev/null 2>&1; then exit 1; fi
	assert_dir_not_exists "$CFTUNNEL_SERVICE_STATE_DIR"
}

test_service_install_artifact_detects_external_edit_and_symlink() {
	service_test_context
	local path="$CFTUNNEL_SERVICE_TEMPLATE" hash
	mkdir -p "${path%/*}"
	printf 'template\n' > "$path"
	hash="$(sha256sum "$path")"; hash="${hash%% *}"
	assert_eq owned "$(service_install_artifact_state "$path" file "$hash")"
	printf 'changed\n' > "$path"
	assert_eq conflicting "$(service_install_artifact_state "$path" file "$hash")"
	mv "$path" "$path.saved"
	ln -s "$path.saved" "$path"
	assert_eq conflicting "$(service_install_artifact_state "$path" file "$hash")"
}

test_service_install_artifact_missing_and_pointer_drift() {
	service_test_context
	local path="$CFTUNNEL_SERVICE_CURRENT"
	assert_eq missing "$(service_install_artifact_state "$path" symlink "$HOME/checkout")"
	mkdir -p "${path%/*}"
	ln -s "$HOME/checkout" "$path"
	assert_eq owned "$(service_install_artifact_state "$path" symlink "$HOME/checkout")"
	assert_eq conflicting "$(service_install_artifact_state "$path" symlink "$HOME/other")"
}

test_service_install_lock_rejects_pending_recovery() {
	service_install_fixture
	mkdir "$CFTUNNEL_SERVICE_STATE_DIR/install/transaction"
	if service_install_with_lock touch "$HOME/unsafe-effect" >/dev/null 2>&1; then exit 1; fi
	assert_file_not_exists "$HOME/unsafe-effect"
}

test_service_install_lock_releases_after_callback_failure() {
	service_test_context
	if service_install_with_lock false; then exit 1; fi
	service_install_with_lock touch "$HOME/second"
	assert_file_exists "$HOME/second"
}

test_service_install_lock_contention_is_fail_closed() {
	service_test_context
	local holder
	service_install_hold() {
		touch "$HOME/ready"
		while [[ ! -e "$HOME/release" ]]; do sleep 0.05; done
	}
	service_install_with_lock service_install_hold &
	holder=$!
	local i
	for i in {1..100}; do [[ ! -e "$HOME/ready" ]] || break; sleep 0.05; done
	if [[ ! -e "$HOME/ready" ]]; then kill "$holder"; wait "$holder" || true; exit 1; fi
	local failed=0
	service_install_with_lock touch "$HOME/contending-effect" >/dev/null 2>&1 || failed=1
	touch "$HOME/release"
	wait "$holder"
	assert_eq 1 "$failed"
	assert_file_not_exists "$HOME/contending-effect"
	service_install_with_lock touch "$HOME/after-release"
	assert_file_exists "$HOME/after-release"
}

test_service_install_lock_rejects_symlink_without_touching_target() {
	service_install_fixture
	printf 'preserve\n' > "$HOME/target"
	ln -s "$HOME/target" "$CFTUNNEL_SERVICE_STATE_DIR/install/lock"
	if service_install_with_lock touch "$HOME/effect" >/dev/null 2>&1; then exit 1; fi
	assert_eq preserve "$(cat "$HOME/target")"
	assert_file_not_exists "$HOME/effect"
}

test_service_install_record_borrowed_system_binary_is_not_owned() {
	service_install_fixture
	local record data; record="$(service_install_record_path)"
	data="$(jq '.dependency.path="/usr/bin/cloudflared"' "$record")"
	printf '%s\n' "$data" > "$record"
	service_install_record_validate "$record"
	if service_install_artifact_allowed /usr/bin/cloudflared >/dev/null 2>&1; then exit 1; fi
}

test_service_install_record_rejects_multiple_json_documents() {
	service_install_fixture
	local record data; record="$(service_install_record_path)"
	data="$(cat "$record")"
	printf '%s\n%s\n' "$data" "$data" > "$record"
	if service_install_owned_units >/dev/null 2>&1; then exit 1; fi
}

# ── Effective unit/drop-in ownership (ROOT-010) ──

service_install_template_fixture() {
	service_test_context
	mkdir -p "${CFTUNNEL_SERVICE_TEMPLATE%/*}"
	printf 'unit\n' > "$CFTUNNEL_SERVICE_TEMPLATE"
	chmod 600 "$CFTUNNEL_SERVICE_TEMPLATE"
}

service_install_show() {
	printf 'LoadState=%s\nFragmentPath=%s\nSourcePath=%s\nDropInPaths=%s\nTransient=%s\n' \
		"$1" "$2" "$3" "$4" "$5"
}

test_service_install_unit_effective_state_classifies() {
	service_install_template_fixture
	local unit='cloudflared@example.com_web.service' template="$CFTUNNEL_SERVICE_TEMPLATE"
	service_user_command() { service_install_show loaded "$template" "" "" no; }
	assert_eq owned "$(service_install_unit_effective_state "$unit" "$template")"
	service_user_command() { service_install_show not-found "" "" "" no; }
	assert_eq unknown "$(service_install_unit_effective_state "$unit" "$template")"
	rm "$template"
	assert_eq missing "$(service_install_unit_effective_state "$unit" "$template")"
	printf 'unit\n' > "$template"; chmod 600 "$template"
	service_user_command() { service_install_show loaded "$HOME/.config/systemd/user/cloudflared@example.com_web.service" "" "" no; }
	assert_eq unmanaged "$(service_install_unit_effective_state "$unit" "$template")"
	service_user_command() { service_install_show loaded "$template" "" "$HOME/.config/systemd/user/cftunnel.conf" no; }
	assert_eq conflicting "$(service_install_unit_effective_state "$unit" "$template")"
	service_user_command() { service_install_show loaded "$template" "" "" yes; }
	assert_eq conflicting "$(service_install_unit_effective_state "$unit" "$template")"
	service_user_command() { service_install_show loaded "$template" /run/systemd/generator/cloudflared.service "" no; }
	assert_eq conflicting "$(service_install_unit_effective_state "$unit" "$template")"
	service_user_command() { return 1; }
	assert_eq unknown "$(service_install_unit_effective_state "$unit" "$template")"
}

test_service_install_unit_effective_rejects_template_drift() {
	service_install_template_fixture
	local unit='cloudflared@example.com_web.service' template="$CFTUNNEL_SERVICE_TEMPLATE"
	service_user_command() { service_install_show loaded "$template" "" "" no; }
	chmod 666 "$template"
	assert_eq conflicting "$(service_install_unit_effective_state "$unit" "$template")"
	chmod 600 "$template"
	mv "$template" "$template.saved"
	ln -s "$template.saved" "$template"
	assert_eq conflicting "$(service_install_unit_effective_state "$unit" "$template")"
}

test_service_install_unit_effective_rejects_foreign_template_argument() {
	service_install_template_fixture
	if service_install_unit_effective_state 'cloudflared@example.com_web.service' "$HOME/evil.service" >/dev/null 2>&1; then exit 1; fi
}

test_service_install_unit_enablement_state_classifies() {
	service_install_template_fixture
	local unit='cloudflared@example.com_web.service' wants="$CFTUNNEL_SERVICE_CONFIG_DIR/default.target.wants"
	assert_eq disabled "$(service_install_unit_enablement_state "$unit")"
	mkdir -p "$wants"
	ln -s ../cloudflared@.service "$wants/$unit"
	assert_eq enabled "$(service_install_unit_enablement_state "$unit")"
	rm "$wants/$unit"
	ln -s ../cloudflared@other.service "$wants/$unit"
	assert_eq conflicting "$(service_install_unit_enablement_state "$unit")"
	rm "$wants/$unit"
	ln -s ../cloudflared@.service "$wants/$unit"
	rm "$CFTUNNEL_SERVICE_TEMPLATE"
	assert_eq conflicting "$(service_install_unit_enablement_state "$unit")"
}

test_service_install_verify_units_aggregates_effective_ownership() {
	service_install_fixture
	mkdir -p "${CFTUNNEL_SERVICE_TEMPLATE%/*}"
	printf 'unit\n' > "$CFTUNNEL_SERVICE_TEMPLATE"
	chmod 600 "$CFTUNNEL_SERVICE_TEMPLATE"
	service_user_command() { service_install_show loaded "$CFTUNNEL_SERVICE_TEMPLATE" "" "" no; }
	local output; output="$(service_install_verify_units)"
	assert_eq true "$(jq -r .owned <<< "$output")"
	assert_eq 'cloudflared@example.com_web.service' "$(jq -r '.units[0].unit' <<< "$output")"
	assert_eq owned "$(jq -r '.units[0].state' <<< "$output")"
	service_user_command() { service_install_show loaded "$CFTUNNEL_SERVICE_TEMPLATE" "" "" yes; }
	output="$(service_install_verify_units)"
	assert_eq false "$(jq -r .owned <<< "$output")"
	assert_eq conflicting "$(jq -r '.units[0].state' <<< "$output")"
}

test_service_install_verify_units_requires_valid_record() {
	service_test_context
	if service_install_verify_units >/dev/null 2>&1; then exit 1; fi
	assert_dir_not_exists "$CFTUNNEL_SERVICE_STATE_DIR"
}

test_service_install_unit_ownership_requires_resolved_paths() {
	service_test_context
	local log="$HOME/manager-effects" unit='cloudflared@example.com_web.service'
	service_user_command() { printf 'systemctl\n' >> "$log"; return 1; }
	unset CFTUNNEL_SERVICE_TEMPLATE CFTUNNEL_SERVICE_CONFIG_DIR CFTUNNEL_SERVICE_UID
	if service_install_unit_effective_state "$unit" "" >/dev/null 2>&1; then exit 1; fi
	if service_install_unit_enablement_state "$unit" >/dev/null 2>&1; then exit 1; fi
	if service_install_verify_units >/dev/null 2>&1; then exit 1; fi
	assert_file_not_exists "$log"
}
