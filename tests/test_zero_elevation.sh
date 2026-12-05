#!/usr/bin/env bash
set -euo pipefail
umask 077

# tests/test_zero_elevation.sh — Elevation-denial, clean-home lifecycle,
# scope-aware systemctl, activity failure logging, and cancellation regressions.
# Covers CFTUNNEL-020 ROOT-029, ROOT-045, ROOT-065–072.

source "$PROJECT_DIR/tests/test_service.sh"
CFTUNNEL_INSTALLER_LIBRARY_ONLY=true source "$PROJECT_DIR/install.sh"

zero_make_release_bundle() {
	local target="$1" version="$2" arch runtime manifest hash
	case "$(uname -m)" in
	x86_64 | amd64) arch=x64 ;;
	aarch64 | arm64) arch=arm64 ;;
	*) echo "unsupported arch" >&2; exit 1 ;;
	esac
	mkdir -p "$target/libexec" "$target/packages/tui/dist"
	printf '#!/bin/sh\necho "cftunnel %s"\n' "$version" > "$target/run.sh"
	printf '#!/bin/sh\nexit 0\n' > "$target/libexec/run-tunnel.sh"
	chmod 755 "$target/run.sh" "$target/libexec/run-tunnel.sh"
	printf '%s\n' "$version" > "$target/VERSION"
	runtime="$target/packages/tui/dist/cftunnel-runtime"
	printf '#!/bin/sh\necho runtime\n' > "$runtime"
	chmod 755 "$runtime"
	hash="$(sha256sum "$runtime" | awk '{print $1}')"
	manifest="$runtime.manifest.json"
	jq -cn --arg version "$version" --arg arch "$arch" --arg target "bun-linux-$arch" --arg hash "$hash" \
		'{schema_version:1,tui_version:$version,platform:"linux",target:$target,arch:$arch,cftunnel_contract_schema:1,sha256:$hash}' > "$manifest"
}

test_zero_elevation_across_all_cli_entry_points() {
	local shims="$HOME/denial-shims" denial_log="$HOME/denial.log"
	install_elevation_denial_shims "$shims" "$denial_log"
	setup_mock_home
	mkdir -p "$HOME/.cloudflared/zones/example.com"
	local uuid="12345678-1234-1234-1234-123456789012"
	printf '%s\n' \
		"tunnel: $uuid" \
		"credentials-file: $HOME/.cloudflared/zones/example.com/$uuid.json" \
		'ingress:' \
		'  - hostname: "app.example.com"' \
		'    service: "http://localhost:3000"' \
		'  - service: http_status:404' > "$HOME/.cloudflared/zones/example.com/web.yml"
	chmod 600 "$HOME/.cloudflared/zones/example.com/web.yml"

	local P="$shims:$PATH"
	PATH="$P" CFTUNNEL_SKIP_MAIN="" "$PROJECT_DIR/run.sh" --version >/dev/null
	PATH="$P" CFTUNNEL_SKIP_MAIN="" "$PROJECT_DIR/run.sh" --help >/dev/null
	PATH="$P" CFTUNNEL_SKIP_MAIN="" "$PROJECT_DIR/run.sh" capabilities --output json | jq -e '.data.privilege_escalation == false' >/dev/null
	PATH="$P" CFTUNNEL_SKIP_MAIN="" "$PROJECT_DIR/run.sh" service check --output json | jq -e '.operation == "service.check" and .data.manager == "user"' >/dev/null
	PATH="$P" CFTUNNEL_SKIP_MAIN="" "$PROJECT_DIR/run.sh" service check --output text >/dev/null
	if PATH="$P" CFTUNNEL_SKIP_MAIN="" "$PROJECT_DIR/run.sh" privilege check --output json >/dev/null 2>&1; then
		echo "removed privilege command must fail" >&2
		exit 1
	fi
	PATH="$P" CFTUNNEL_SKIP_MAIN="" "$PROJECT_DIR/run.sh" uninstall --help >/dev/null
	PATH="$P" CFTUNNEL_SKIP_MAIN="" "$PROJECT_DIR/run.sh" zone list --output json | jq -e '.operation == "zone.list"' >/dev/null
	PATH="$P" CFTUNNEL_SKIP_MAIN="" "$PROJECT_DIR/run.sh" --zone example.com list --output json | jq -e '.data.tunnels[0].manager == "user"' >/dev/null
	PATH="$P" CFTUNNEL_SKIP_MAIN="" "$PROJECT_DIR/run.sh" --zone example.com health --output json | jq -e '.data.tunnels[0].systemd.manager == "user"' >/dev/null
	PATH="$P" CFTUNNEL_SKIP_MAIN="" "$PROJECT_DIR/run.sh" --zone example.com status --name web --output json | jq -e '.data.manager == "user"' >/dev/null
	PATH="$P" CFTUNNEL_SKIP_MAIN="" "$PROJECT_DIR/run.sh" --zone example.com add --hostname new.example.com --type http --service http://localhost:4000 --plan --output json | jq -e '.data.privilege.sudo_required == false' >/dev/null
	PATH="$P" CFTUNNEL_SKIP_MAIN="" "$PROJECT_DIR/run.sh" --zone example.com hostname remove --hostname app.example.com --plan --output json | jq -e '.data.privilege.sudo_required == false' >/dev/null
	PATH="$P" CFTUNNEL_SKIP_MAIN="" "$PROJECT_DIR/run.sh" zone remove example.com --plan --output json | jq -e '.data.privilege.sudo_required == false' >/dev/null
	PATH="$P" bash "$PROJECT_DIR/install-cftunnel.sh" --help >/dev/null
	PATH="$P" bash "$PROJECT_DIR/uninstall.sh" --help >/dev/null

	assert_file_not_exists "$denial_log" "no shipped entry point may invoke sudo/su/doas/pkexec/run0"
}

# ROOT-029: Empty-home install and repeated upgrade/downgrade with no sudo, Bun, or Node.
test_empty_home_install_upgrade_and_downgrade_without_sudo_bun_or_node() {
	service_test_context
	unset RUN_USER
	local shims="$HOME/no-elev-or-js" denial_log="$HOME/denial.log"
	install_elevation_denial_shims "$shims" "$denial_log"
	local tool
	for tool in bun node; do
		cat > "$shims/$tool" <<SH
#!/usr/bin/env bash
printf '%s %s\n' "$tool" "\$*" >> "$denial_log"
exit 99
SH
		chmod 755 "$shims/$tool"
	done
	PATH="$shims:/usr/bin:/bin"
	export PATH

	install_download_cloudflared() {
		mkdir -p "${1%/*}"
		printf '#!/bin/sh\necho "cloudflared version 2026.9.3"\n' > "$1"
		chmod 755 "$1"
	}
	install_reload_user_manager() { :; }
	install_run_hardening_probe() { :; }
	service_manager_state() { printf 'available\n'; }
	service_linger_enable() { return 0; }
	service_stage_legacy_state() {
		jq -cn '{cftunnel_link:"absent",system_template:"absent",system_units:"absent",system_template_path:"/etc/systemd/system/cloudflared@.service",legacy_present:false}'
	}

	local rel19="$CFTUNNEL_SERVICE_DATA_DIR/releases/0.19.0-aaaaaaaaaaaa"
	local rel20="$CFTUNNEL_SERVICE_DATA_DIR/releases/0.20.0-bbbbbbbbbbbb"
	zero_make_release_bundle "$rel19" "0.19.0"
	zero_make_release_bundle "$rel20" "0.20.0"

	# 1. Fresh empty-home install of 0.19.0
	( SCRIPT_DIR="$rel19"; main ) >/dev/null 2>&1
	assert_eq "0.19.0" "$(jq -r .application_version "$(service_install_record_path)")"
	assert_eq "$rel19" "$(readlink "$CFTUNNEL_SERVICE_CURRENT")"
	assert_eq "release" "$(jq -r .install_kind "$(service_install_record_path)")"

	# 2. Upgrade to 0.20.0
	( SCRIPT_DIR="$rel20"; main ) >/dev/null 2>&1
	assert_eq "0.20.0" "$(jq -r .application_version "$(service_install_record_path)")"
	assert_eq "$rel20" "$(readlink "$CFTUNNEL_SERVICE_CURRENT")"

	# 3. Downgrade back to 0.19.0
	( SCRIPT_DIR="$rel19"; main ) >/dev/null 2>&1
	assert_eq "0.19.0" "$(jq -r .application_version "$(service_install_record_path)")"
	assert_eq "$rel19" "$(readlink "$CFTUNNEL_SERVICE_CURRENT")"

	assert_file_not_exists "$denial_log" "empty-home install/upgrade/downgrade must never invoke sudo, Bun, or Node"
}

# ROOT-066: Scope-aware systemctl fixture confirms --user is always used.
test_scope_aware_systemctl_enforces_user_scope() {
	service_test_socket
	local mock_bin="$HOME/mock-bin" sc_log="$HOME/systemctl.log"
	install_scope_aware_systemctl "$mock_bin" "$sc_log"

	local snap
	snap="$(PATH="$mock_bin:$PATH" MOCK_ACTIVE_STATE=active MOCK_BOOT_STATE=enabled-runtime service_unit_snapshot "cloudflared@example.com_web.service")"
	assert_eq "user" "$(jq -r .manager <<< "$snap")"
	assert_eq "active" "$(jq -r .status <<< "$snap")"
	assert_eq "enabled-runtime" "$(jq -r .boot_state <<< "$snap")"
	assert_contains "$(cat "$sc_log")" "--user"
	# Calling without --user must fail the scope check
	local rc=0
	PATH="$mock_bin:$PATH" systemctl is-active cloudflared@example.com_web.service >/dev/null 2>&1 || rc=$?
	assert_eq 98 "$rc" "scope-aware fixture rejects bare system systemctl"
}

# ROOT-045 & ROOT-069: Real readiness blocker prevents any remote/local mutation and emits non-fatal activity event.
test_op_add_real_readiness_blocker_prevents_mutation_and_emits_activity_event() {
	setup_mock_home
	ZONE="example.com"
	NAME="web"
	TUNNEL_HOSTNAME="web.example.com"
	TYPE="http"
	SERVICE="http://localhost:3000"
	NO_DNS=true
	ADD_YES=true
	local calls="$HOME/calls.log" event_log="$HOME/events.log"
	need() { return 0; }
	cloudflared() {
		printf 'cf %s\n' "$*" >> "$calls"
		printf '[]\n'
	}
	service_readiness_collect() {
		jq -cn '{manager:"user",ready:false,reason:"hardening_unsupported",blockers:["hardening_unsupported"],checked_at:"2026-10-10T12:00:00Z",checks:{user_manager:true,linger:true,template:true,launcher:true,cloudflared:true,hardening:false,journal:true,legacy_conflict:false}}'
	}
	service_ops_emit_failure_event() {
		printf 'event:%s:%s\n' "$1" "$2" >> "$event_log"
	}

	local out rc=0
	out="$(cmd=add op_add 2>&1)" || rc=$?
	assert_ne 0 "$rc" "hardening_unsupported must block op_add"
	assert_contains "$out" "hardening_unsupported"
	assert_not_contains "$(cat "$calls")" "tunnel create" "must not create remote tunnel when readiness fails"
	assert_file_not_exists "$HOME/.cloudflared/zones/example.com/web.yml" "must not write YAML when readiness fails"
	assert_contains "$(cat "$event_log")" "event:hardening_unsupported:add" "safe prerequisite failure activity event emitted"
}

# ROOT-071: op_logs propagates stream cancellation status (e.g. SIGINT -> 130) cleanly.
test_op_logs_propagates_stream_cancellation_exit_status() {
	service_test_socket
	ZONE="example.com"
	NAME="web"
	local bin="$HOME/fake-bin"
	mkdir -p "$bin"
	cat > "$bin/journalctl" <<'SH'
#!/usr/bin/env bash
if [[ "$*" == *"-n 0"* ]]; then exit 0; fi
exit 130
SH
	chmod 755 "$bin/journalctl"
	service_probe_journal_state_cached() { printf 'available\n'; }

	local rc=0
	( PATH="$bin:$PATH" op_logs ) >/dev/null 2>&1 || rc=$?
	assert_eq 130 "$rc" "stream cancellation exit status must propagate"
}
