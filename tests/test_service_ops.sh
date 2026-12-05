#!/usr/bin/env bash
set -euo pipefail
umask 077

# tests/test_service_ops.sh — Operational CLI user-systemd & contract regressions
# Covers CFTUNNEL-020 Phase E (ROOT-030–038) and Phase F CLI contracts (ROOT-039–041).

source "$PROJECT_DIR/tests/test_service.sh"

ops_ready_json() {
	jq -cn '{
		manager:"user",ready:true,reason:"ready",blockers:[],checked_at:"2026-10-10T12:00:00Z",
		checks:{user_manager:true,linger:true,template:true,launcher:true,cloudflared:true,hardening:true,journal:true,legacy_conflict:false}
	}'
}

ops_blocked_json() {
	local reason="${1:-linger_required}"
	jq -cn --arg r "$reason" '{
		manager:"user",ready:false,reason:$r,blockers:[$r],checked_at:"2026-10-10T12:00:00Z",
		checks:{user_manager:true,linger:false,template:true,launcher:true,cloudflared:true,hardening:true,journal:true,legacy_conflict:false}
	}'
}

ops_seed_record() {
	service_test_context
	local record="$CFTUNNEL_SERVICE_STATE_DIR/install/ownership.json"
	mkdir -p -m 700 "${record%/*}" "$HOME/checkout" "$CFTUNNEL_SERVICE_CONFIG_DIR" "$CFTUNNEL_SERVICE_DATA_DIR" "$CFTUNNEL_SERVICE_BIN_DIR"
	printf 'template\n' > "$CFTUNNEL_SERVICE_TEMPLATE"
	chmod 600 "$CFTUNNEL_SERVICE_TEMPLATE"
	local thash
	thash="$(sha256sum "$CFTUNNEL_SERVICE_TEMPLATE" | awk '{print $1}')"
	ln -sfn "$HOME/checkout" "$CFTUNNEL_SERVICE_CURRENT"
	jq -n --argjson uid "$EUID" --arg target "$HOME/checkout" --arg template "$CFTUNNEL_SERVICE_TEMPLATE" \
		--arg current "$CFTUNNEL_SERVICE_CURRENT" --arg thash "$thash" \
		'{schema_version:1,uid:$uid,install_kind:"source",active_target:$target,application_version:"0.20.0",runtime_version:"0.20.0",template:$template,dependency:{path:"/usr/bin/true",ownership:"borrowed"},artifacts:[{path:$template,kind:"file",value:$thash},{path:$current,kind:"symlink",value:$target}],units:[]}' > "$record"
	chmod 600 "$record"
	service_install_record_validate "$record"
}

test_service_check_json_and_text_are_read_only_and_exit_zero() {
	local sudo_log="$HOME/sudo.log"
	sudo() { printf '%s\n' "$*" >> "$sudo_log"; return 99; }
	cloudflared() { printf 'cf %s\n' "$*" >> "$sudo_log"; return 99; }
	service_readiness_collect() { ops_blocked_json "linger_required"; }

	OUTPUT_FORMAT=json
	local out rc=0
	out="$(op_service_check)" || rc=$?
	assert_eq 0 "$rc" "service check query exit 0 even when not ready"
	assert_eq 1 "$(jq -r '.schema_version' <<< "$out")"
	assert_eq "service.check" "$(jq -r '.operation' <<< "$out")"
	assert_eq "true" "$(jq -r '.ok' <<< "$out")"
	assert_eq "user" "$(jq -r '.data.manager' <<< "$out")"
	assert_eq "false" "$(jq -r '.data.ready' <<< "$out")"
	assert_eq "linger_required" "$(jq -r '.data.reason' <<< "$out")"
	assert_eq "linger_required" "$(jq -r '.data.blockers[0]' <<< "$out")"
	assert_file_not_exists "$sudo_log" "service check must not call sudo or cloudflared"

	OUTPUT_FORMAT=text
	out="$(op_service_check)" || rc=$?
	assert_eq 0 "$rc" "text service check exit 0"
	assert_contains "$out" "Service manager : user"
	assert_contains "$out" "linger_required"
}

test_capabilities_declares_user_backend_and_omits_removed_privilege_check() {
	OUTPUT_FORMAT=json
	local out
	out="$(op_capabilities)"
	assert_eq "user" "$(jq -r '.data.service_manager' <<< "$out")"
	assert_eq "false" "$(jq -r '.data.privilege_escalation' <<< "$out")"
	assert_eq "true" "$(jq -r '.data.operations["service.check"].json' <<< "$out")"
	assert_eq "true" "$(jq -r '.data.operations["service.check"].text' <<< "$out")"
	assert_eq "false" "$(jq -r '.data.operations | has("privilege.check")' <<< "$out")"
}

test_op_add_records_unit_and_activates_user_service_without_sudo() {
	ops_seed_record
	HOME_DIR="$HOME"
	BASE_DIR="$HOME/.cloudflared"
	DEFAULT_ZONE_FILE="$HOME/.cloudflared/.default_zone"
	ZONE="example.com"
	NAME="app-http"
	TUNNEL_HOSTNAME="app.example.com"
	TYPE="http"
	SERVICE="http://localhost:8080"
	NO_DNS=true
	ADD_YES=true
	local uuid="12345678-1234-1234-1234-123456789012"
	local log="$HOME/ops.log"
	mkdir -p "$HOME/.cloudflared/zones/example.com"
	printf '{"TunnelID":"%s"}\n' "$uuid" > "$HOME/.cloudflared/zones/example.com/$uuid.json"
	chmod 600 "$HOME/.cloudflared/zones/example.com/$uuid.json"

	need() { return 0; }
	sudo() { printf 'sudo %s\n' "$*" >> "$log"; return 99; }
	service_readiness_collect() { ops_ready_json; }
	cloudflared() {
		case "$*" in
		"tunnel list --name app-http --output json")
			printf '[{"id":"%s","name":"app-http"}]\n' "$uuid" ;;
		"tunnel --config "*" ingress validate") return 0 ;;
		*) return 0 ;;
		esac
	}
	service_user_command() {
		printf 'systemctl --user %s\n' "$*" >> "$log"
		if [[ "${1:-}" == show ]]; then
			printf 'LoadState=loaded\nActiveState=active\nSubState=running\nUnitFileState=enabled\nMainPID=1234\n'
		fi
		return 0
	}

	local out rc=0
	out="$(op_add 2>&1)" || rc=$?
	assert_eq 0 "$rc" "op_add should succeed: $out"
	assert_contains "$out" "journalctl --user -fu cloudflared@example.com_app-http.service"
	assert_not_contains "$out" "sudo"
	assert_contains "$(cat "$log")" "systemctl --user enable --now -- cloudflared@example.com_app-http.service"
	assert_not_contains "$(cat "$log")" "sudo"
	assert_eq "cloudflared@example.com_app-http.service" "$(jq -r '.units[0].unit' "$(service_install_record_path)")"
	assert_eq "$HOME/.cloudflared/zones/example.com/app-http.yml" "$(jq -r '.units[0].config' "$(service_install_record_path)")"
}

test_op_hostname_remove_rolls_back_and_reports_rollback_failure() {
	setup_mock_home
	ZONE="example.com"
	REMOVE_HOSTNAME="drop.example.com"
	REMOVE_YES=true
	local yaml="$HOME/.cloudflared/zones/example.com/web.yml"
	mkdir -p "${yaml%/*}"
	printf '%s\n' \
		'tunnel: 12345678-1234-1234-1234-123456789012' \
		"credentials-file: ${yaml%/*}/12345678-1234-1234-1234-123456789012.json" \
		'ingress:' \
		'  - hostname: "drop.example.com"' \
		'    service: "http://localhost:8080"' \
		'  - hostname: "keep.example.com"' \
		'    service: "http://localhost:8081"' \
		'  - service: http_status:404' > "$yaml"
	chmod 600 "$yaml"

	need() { return 0; }
	cloudflared() { return 0; }
	service_ops_require_start_readiness() { return 0; }
	service_ops_restart_unit() { return 1; }

	local out rc=0
	out="$(op_hostname_remove 2>&1)" || rc=$?
	assert_ne 0 "$rc" "failed restart must fail hostname removal"
	assert_contains "$out" "rollback restart also failed" "rollback failure must not be suppressed"
	assert_contains "$(cat "$yaml")" 'hostname: "drop.example.com"' "original YAML must be restored"
	assert_eq 600 "$(stat -c %a "$yaml")" "restored YAML remains mode 600"
}

test_op_hostname_remove_initializes_service_paths_before_restart() {
	service_test_socket
	HOME_DIR="$HOME"
	BASE_DIR="$HOME/.cloudflared"
	DEFAULT_ZONE_FILE="$HOME/.cloudflared/.default_zone"
	ZONE="example.com"
	REMOVE_HOSTNAME="drop.example.com"
	REMOVE_YES=true
	local yaml="$HOME/.cloudflared/zones/example.com/web.yml"
	mkdir -p "${yaml%/*}"
	printf '%s\n' \
		'tunnel: 12345678-1234-1234-1234-123456789012' \
		"credentials-file: ${yaml%/*}/12345678-1234-1234-1234-123456789012.json" \
		'ingress:' \
		'  - hostname: "drop.example.com"' \
		'    service: "http://localhost:8080"' \
		'  - hostname: "keep.example.com"' \
		'    service: "http://localhost:8081"' \
		'  - service: http_status:404' > "$yaml"
	chmod 600 "$yaml"

	# Simulate a fresh CLI process where parent-shell service path globals are unset.
	unset CFTUNNEL_SERVICE_UID CFTUNNEL_SERVICE_STATE_DIR CFTUNNEL_SERVICE_TEMPLATE
	local mock_bin="$HOME/mock-bin" sc_log="$HOME/systemctl.log"
	install_scope_aware_systemctl "$mock_bin" "$sc_log"
	PATH="$mock_bin:$PATH"
	need() { return 0; }
	cloudflared() { return 0; }
	service_readiness_collect() { ops_ready_json; }

	local out rc=0
	out="$(op_hostname_remove 2>&1)" || rc=$?
	assert_eq 0 "$rc" "op_hostname_remove must not fail with wrong_user: $out"
	assert_not_contains "$out" "wrong_user"
	assert_not_contains "$(cat "$yaml")" 'hostname: "drop.example.com"' "removed hostname must stay removed"
	assert_contains "$(cat "$sc_log")" "--user"
}

test_op_remove_stops_unit_without_linger_and_fails_closed_on_stop_error() {
	ops_seed_record
	HOME_DIR="$HOME"
	BASE_DIR="$HOME/.cloudflared"
	DEFAULT_ZONE_FILE="$HOME/.cloudflared/.default_zone"
	ZONE="example.com"
	NAME="web"
	local dir="$HOME/.cloudflared/zones/example.com"
	local uuid="12345678-1234-1234-1234-123456789012"
	mkdir -p "$dir"
	printf 'tunnel: %s\n' "$uuid" > "$dir/web.yml"
	printf '{"TunnelID":"%s"}\n' "$uuid" > "$dir/$uuid.json"
	chmod 600 "$dir/web.yml" "$dir/$uuid.json"

	need() { return 0; }
	verify_zone_credential_binding() { return 0; }
	service_manager_state() { printf 'available\n'; }
	service_linger_state() { printf 'disabled\n'; }
	service_install_unit_effective_state() { printf 'owned\n'; }
	local cf_log="$HOME/cf.log"
	cloudflared() { printf '%s\n' "$*" >> "$cf_log"; return 0; }

	# Case 1: Stop fails (unit stays active) -> must NOT delete remote tunnel or local files
	service_user_command() {
		if [[ "${1:-}" == show ]]; then
			printf 'LoadState=loaded\nActiveState=active\nSubState=running\nUnitFileState=enabled\nMainPID=777\n'
			return 0
		fi
		return 1
	}
	local out rc=0
	out="$(printf 'y' | op_remove 2>&1)" || rc=$?
	assert_ne 0 "$rc" "failed stop must block removal"
	assert_contains "$out" "Cloudflare tunnel and local files were preserved"
	assert_file_not_exists "$cf_log" "must not call cloudflared delete after failed stop"
	assert_file_exists "$dir/web.yml" "local YAML preserved on stop failure"
	assert_file_exists "$dir/$uuid.json" "local credential preserved on stop failure"

	# Case 2: Stop succeeds even with linger=disabled -> removal proceeds and unrecords unit
	service_ops_record_unit "cloudflared@example.com_web.service" "$dir/web.yml"
	local stopped=0
	service_user_command() {
		case "${1:-}" in
		disable) stopped=1; return 0 ;;
		show)
			if [[ "$stopped" == 0 ]]; then
				printf 'LoadState=loaded\nActiveState=active\nSubState=running\nUnitFileState=enabled\nMainPID=777\n'
			else
				printf 'LoadState=loaded\nActiveState=inactive\nSubState=dead\nUnitFileState=disabled\nMainPID=0\n'
			fi ;;
		esac
	}
	rc=0
	out="$(printf 'y' | op_remove 2>&1)" || rc=$?
	assert_eq 0 "$rc" "removal must succeed when linger is disabled: $out"
	assert_file_not_exists "$dir/web.yml" "YAML cleaned up"
	assert_file_not_exists "$dir/$uuid.json" "credential cleaned up"
	assert_eq 0 "$(jq '.units | length' "$(service_install_record_path)")" "unit unrecorded from ownership.json"
}

test_op_stop_propagates_failure_and_works_when_linger_disabled() {
	ops_seed_record
	ZONE="example.com"
	NAME="web"
	service_manager_state() { printf 'available\n'; }
	service_linger_state() { printf 'disabled\n'; }
	service_install_unit_effective_state() { printf 'owned\n'; }
	service_user_command() {
		if [[ "${1:-}" == show ]]; then
			printf 'LoadState=loaded\nActiveState=active\nSubState=running\nUnitFileState=enabled\nMainPID=99\n'
			return 0
		fi
		return 1
	}
	local rc=0
	( op_stop ) >/dev/null 2>&1 || rc=$?
	assert_ne 0 "$rc" "op_stop must not treat failed stop/disable as success"
}

test_boot_warnings_distinguish_lingering_and_runtime_enablement() {
	service_ops_ensure_paths() { return 0; }
	service_linger_state() { printf 'disabled\n'; }
	local warnings
	warnings="$(service_ops_boot_warnings_json enabled)"
	assert_contains "$warnings" "User lingering is disabled"
	assert_not_contains "$warnings" "runtime-only"

	service_linger_state() { printf 'enabled\n'; }
	warnings="$(service_ops_boot_warnings_json enabled-runtime)"
	assert_not_contains "$warnings" "User lingering"
	assert_contains "$warnings" "runtime-only"

	warnings="$(service_ops_boot_warnings_json enabled)"
	assert_eq '[]' "$warnings" "no warnings when linger=enabled and boot_state=enabled"
}

test_op_logs_uses_own_user_journal_and_never_escalates() {
	service_test_socket
	ZONE="example.com"
	NAME="web"
	local bin="$HOME/fake-bin" log="$HOME/journal.log" sudo_log="$HOME/sudo.log"
	mkdir -p "$bin"
	cat > "$bin/journalctl" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$CFTUNNEL_JOURNAL_LOG"
exit 0
SH
	chmod 755 "$bin/journalctl"
	sudo() { printf '%s\n' "$*" >> "$sudo_log"; return 99; }
	service_probe_journal_state_cached() { printf 'available\n'; }

	local rc=0
	PATH="$bin:$PATH" CFTUNNEL_JOURNAL_LOG="$log" op_logs || rc=$?
	assert_eq 0 "$rc" "logs must succeed via own-user journalctl"
	assert_contains "$(cat "$log")" "--user --no-pager -fu cloudflared@example.com_web.service"
	assert_file_not_exists "$sudo_log" "logs must never invoke sudo"

	# Denied/unavailable journal must fail with actionable guidance and no group advice
	service_probe_journal_state_cached() { printf 'unavailable\n'; }
	local out
	rc=0
	out="$(PATH="$bin:$PATH" op_logs 2>&1)" || rc=$?
	assert_ne 0 "$rc" "unavailable journal must fail"
	assert_contains "$out" "persistent user journal storage"
	assert_not_contains "$out" "usermod"
}
