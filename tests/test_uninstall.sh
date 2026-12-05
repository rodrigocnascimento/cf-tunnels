#!/usr/bin/env bash
set -euo pipefail
umask 077

# tests/test_uninstall.sh — Ownership-aware per-user uninstaller regressions
# Covers CFTUNNEL-020 Phase G (ROOT-047–050).

source "$PROJECT_DIR/tests/test_service.sh"
source "$PROJECT_DIR/lib/service-install.sh"
source "$PROJECT_DIR/lib/service-probe.sh"
source "$PROJECT_DIR/lib/service-readiness.sh"
source "$PROJECT_DIR/lib/service-ops.sh"
CFTUNNEL_UNINSTALLER_LIBRARY_ONLY=true source "$PROJECT_DIR/uninstall.sh"

uninstall_seed_installation() {
	local dep_ownership="${1:-managed}" with_unit="${2:-false}"
	service_test_context
	unset RUN_USER
	local record="$CFTUNNEL_SERVICE_STATE_DIR/install/ownership.json"
	mkdir -p -m 700 "${record%/*}" "$HOME/checkout" "$CFTUNNEL_SERVICE_CONFIG_DIR" "$CFTUNNEL_SERVICE_DATA_DIR/releases/0.20.0-abc123" "$CFTUNNEL_SERVICE_BIN_DIR"
	printf 'template body\n' > "$CFTUNNEL_SERVICE_TEMPLATE"
	chmod 600 "$CFTUNNEL_SERVICE_TEMPLATE"
	local thash
	thash="$(sha256sum "$CFTUNNEL_SERVICE_TEMPLATE" | awk '{print $1}')"
	ln -sfn "$HOME/checkout" "$CFTUNNEL_SERVICE_CURRENT"
	ln -sfn "$CFTUNNEL_SERVICE_CURRENT/run.sh" "$CFTUNNEL_SERVICE_BIN_DIR/cftunnel"

	local dep_path artifacts units='[]'
	if [[ "$dep_ownership" == managed ]]; then
		dep_path="$CFTUNNEL_SERVICE_BIN_DIR/cloudflared"
		printf '#!/bin/sh\necho 2026.9.3\n' > "$dep_path"
		chmod 755 "$dep_path"
		local bhash
		bhash="$(sha256sum "$dep_path" | awk '{print $1}')"
		artifacts="$(jq -cn --arg t "$CFTUNNEL_SERVICE_TEMPLATE" --arg th "$thash" \
			--arg c "$CFTUNNEL_SERVICE_CURRENT" --arg tgt "$HOME/checkout" \
			--arg l "$CFTUNNEL_SERVICE_BIN_DIR/cftunnel" --arg b "$dep_path" --arg bh "$bhash" \
			'[{path:$t,kind:"file",value:$th},{path:$c,kind:"symlink",value:$tgt},{path:$l,kind:"symlink",value:($c+"/run.sh")},{path:$b,kind:"file",value:$bh}]')"
	else
		dep_path="$HOME/external-bin/cloudflared"
		mkdir -p "${dep_path%/*}"
		printf '#!/bin/sh\necho 2026.9.3\n' > "$dep_path"
		chmod 755 "$dep_path"
		artifacts="$(jq -cn --arg t "$CFTUNNEL_SERVICE_TEMPLATE" --arg th "$thash" \
			--arg c "$CFTUNNEL_SERVICE_CURRENT" --arg tgt "$HOME/checkout" \
			--arg l "$CFTUNNEL_SERVICE_BIN_DIR/cftunnel" \
			'[{path:$t,kind:"file",value:$th},{path:$c,kind:"symlink",value:$tgt},{path:$l,kind:"symlink",value:($c+"/run.sh")}]')"
	fi

	if [[ "$with_unit" == true ]]; then
		mkdir -p "$HOME/.cloudflared/zones/example.com"
		printf 'tunnel: 12345678-1234-1234-1234-123456789012\n' > "$HOME/.cloudflared/zones/example.com/web.yml"
		chmod 600 "$HOME/.cloudflared/zones/example.com/web.yml"
		units="$(jq -cn --arg cfg "$HOME/.cloudflared/zones/example.com/web.yml" \
			'[{manager:"user",unit:"cloudflared@example.com_web.service",config:$cfg}]')"
	fi

	jq -n --argjson uid "$EUID" --arg target "$HOME/checkout" --arg template "$CFTUNNEL_SERVICE_TEMPLATE" \
		--arg dep_path "$dep_path" --arg dep_own "$dep_ownership" --argjson artifacts "$artifacts" --argjson units "$units" \
		'{schema_version:1,uid:$uid,install_kind:"source",active_target:$target,application_version:"0.20.0",runtime_version:"0.20.0",template:$template,dependency:{path:$dep_path,ownership:$dep_own},artifacts:$artifacts,units:$units}' > "$record"
	chmod 600 "$record"
	service_install_record_validate "$record"
}

test_uninstall_stops_exact_units_removes_owned_artifacts_and_preserves_data_and_linger() {
	uninstall_seed_installation managed true
	local log="$HOME/uninstall.log"
	mkdir -p "$HOME/.cloudflared/zones/example.com"
	printf 'cert\n' > "$HOME/.cloudflared/zones/example.com/cert.pem"
	chmod 600 "$HOME/.cloudflared/zones/example.com/cert.pem"

	local stopped=0
	service_manager_state() { printf 'available\n'; }
	service_linger_state() { printf 'disabled\n'; }
	service_install_unit_effective_state() { printf 'owned\n'; }
	service_user_command() {
		printf 'systemctl --user %s\n' "$*" >> "$log"
		case "${1:-}" in
		disable) stopped=1; return 0 ;;
		show)
			if [[ "$stopped" == 0 ]]; then
				printf 'LoadState=loaded\nActiveState=active\nSubState=running\nUnitFileState=enabled\nMainPID=321\n'
			else
				printf 'LoadState=loaded\nActiveState=inactive\nSubState=dead\nUnitFileState=disabled\nMainPID=0\n'
			fi ;;
		esac
	}
	sudo() { printf 'sudo %s\n' "$*" >> "$log"; return 99; }
	loginctl() { printf 'loginctl %s\n' "$*" >> "$log"; return 99; }

	( main --yes ) > "$HOME/out.log" 2>&1

	assert_file_not_exists "$CFTUNNEL_SERVICE_TEMPLATE" "template removed"
	[[ ! -L "$CFTUNNEL_SERVICE_CURRENT" ]] || { echo "current pointer still exists" >&2; exit 1; }
	[[ ! -L "$CFTUNNEL_SERVICE_BIN_DIR/cftunnel" ]] || { echo "entry link still exists" >&2; exit 1; }
	assert_file_not_exists "$(service_install_record_path)" "ownership record retired"

	# Defaults preserved: managed cloudflared, configs, auth, release dirs, lingering
	assert_file_exists "$CFTUNNEL_SERVICE_BIN_DIR/cloudflared" "managed cloudflared kept by default"
	assert_file_exists "$HOME/.cloudflared/zones/example.com/web.yml" "configs kept by default"
	assert_file_exists "$HOME/.cloudflared/zones/example.com/cert.pem" "auth kept by default"
	assert_dir_exists "$CFTUNNEL_SERVICE_DATA_DIR/releases/0.20.0-abc123" "release dir retained"
	assert_contains "$(cat "$log")" "disable --now -- cloudflared@example.com_web.service"
	assert_not_contains "$(cat "$log")" 'cloudflared@*'
	assert_not_contains "$(cat "$log")" 'sudo'
	assert_not_contains "$(cat "$log")" 'loginctl'
}

test_uninstall_blocks_cleanup_when_unit_stop_fails_or_manager_unavailable() {
	uninstall_seed_installation managed true
	service_manager_state() { printf 'unavailable\n'; }

	local rc=0
	( main --yes ) >/dev/null 2>&1 || rc=$?
	assert_ne 0 "$rc" "unavailable manager must fail uninstall"
	assert_file_exists "$CFTUNNEL_SERVICE_TEMPLATE" "template preserved when manager unavailable"
	assert_file_exists "$(service_install_record_path)" "record preserved when manager unavailable"

	# Manager available, but unit refuses to stop
	service_manager_state() { printf 'available\n'; }
	service_install_unit_effective_state() { printf 'owned\n'; }
	service_user_command() {
		if [[ "${1:-}" == show ]]; then
			printf 'LoadState=loaded\nActiveState=active\nSubState=running\nUnitFileState=enabled\nMainPID=999\n'
			return 0
		fi
		return 1
	}
	rc=0
	( main --yes ) >/dev/null 2>&1 || rc=$?
	assert_ne 0 "$rc" "failed stop must fail uninstall"
	assert_file_exists "$CFTUNNEL_SERVICE_TEMPLATE" "template preserved on failed stop"
	assert_file_exists "$CFTUNNEL_SERVICE_BIN_DIR/cloudflared" "managed binary preserved on failed stop"
	assert_file_exists "$(service_install_record_path)" "ownership record preserved on failed stop"
}

test_uninstall_preserves_borrowed_cloudflared_and_conflicting_files() {
	uninstall_seed_installation borrowed false
	service_manager_state() { printf 'available\n'; }
	service_user_command() { return 0; }
	# Externally tamper with the template so it becomes conflicting
	printf 'hand-edited template\n' > "$CFTUNNEL_SERVICE_TEMPLATE"

	local out rc=0
	out="$( ( main --yes --remove-cloudflared ) 2>&1 )" || rc=$?
	assert_ne 0 "$rc" "conflicting artifact produces partial nonzero result"
	assert_file_exists "$HOME/external-bin/cloudflared" "borrowed binary must never be deleted"
	assert_file_exists "$CFTUNNEL_SERVICE_TEMPLATE" "externally edited template must be preserved"
	assert_contains "$out" "preserving borrowed external cloudflared"
	assert_contains "$out" "preserving conflicting/modified artifact"
}

test_uninstall_remove_auth_cleans_complete_zone_credential_pairs() {
	uninstall_seed_installation managed false
	service_manager_state() { printf 'available\n'; }
	service_user_command() { return 0; }
	mkdir -p "$HOME/.cloudflared/zones/example.com/.credential-transaction"
	printf 'root\n' > "$HOME/.cloudflared/cert.pem"
	printf 'zone\n' > "$HOME/.cloudflared/zones/example.com/cert.pem"
	printf '{}\n' > "$HOME/.cloudflared/zones/example.com/zone.json"
	printf 'yaml\n' > "$HOME/.cloudflared/zones/example.com/web.yml"
	chmod 600 "$HOME/.cloudflared/cert.pem" "$HOME/.cloudflared/zones/example.com/cert.pem" "$HOME/.cloudflared/zones/example.com/zone.json"

	( main --yes --remove-auth --remove-cloudflared ) >/dev/null 2>&1

	assert_file_not_exists "$CFTUNNEL_SERVICE_BIN_DIR/cloudflared" "managed cloudflared removed when requested"
	assert_file_not_exists "$HOME/.cloudflared/cert.pem" "root cert removed"
	assert_file_not_exists "$HOME/.cloudflared/zones/example.com/cert.pem" "zone cert removed"
	assert_file_not_exists "$HOME/.cloudflared/zones/example.com/zone.json" "zone metadata removed"
	assert_dir_not_exists "$HOME/.cloudflared/zones/example.com/.credential-transaction" "zone txn cleaned"
	assert_file_exists "$HOME/.cloudflared/zones/example.com/web.yml" "tunnel YAML kept when only --remove-auth was given"
}

test_uninstall_all_flag_removes_everything_and_prints_remote_guidance() {
	uninstall_seed_installation managed true
	mkdir -p "$CFTUNNEL_SERVICE_STATE_DIR/probe" "$CFTUNNEL_SERVICE_STATE_DIR/logs"
	printf '{} \n' > "$CFTUNNEL_SERVICE_STATE_DIR/probe/hardening.json"
	printf 'cert\n' > "$HOME/.cloudflared/zones/example.com/cert.pem"
	chmod 600 "$HOME/.cloudflared/zones/example.com/cert.pem"

	local stopped=0
	service_manager_state() { printf 'available\n'; }
	service_install_unit_effective_state() { printf 'owned\n'; }
	service_user_command() {
		case "${1:-}" in
		disable) stopped=1; return 0 ;;
		show)
			if [[ "$stopped" == 0 ]]; then
				printf 'LoadState=loaded\nActiveState=active\nSubState=running\nUnitFileState=enabled\nMainPID=321\n'
			else
				printf 'LoadState=loaded\nActiveState=inactive\nSubState=dead\nUnitFileState=disabled\nMainPID=0\n'
			fi ;;
		esac
	}

	local out
	out="$( ( main --all --yes ) 2>&1 )"

	assert_file_not_exists "$CFTUNNEL_SERVICE_TEMPLATE" "template removed"
	assert_file_not_exists "$CFTUNNEL_SERVICE_BIN_DIR/cloudflared" "managed cloudflared removed by --all"
	assert_dir_not_exists "$HOME/.cloudflared" "local ~/.cloudflared removed by --all"
	assert_dir_not_exists "$CFTUNNEL_SERVICE_DATA_DIR/releases" "release bundles removed by --all"
	assert_dir_not_exists "$CFTUNNEL_SERVICE_STATE_DIR/probe" "probe state removed by --all"
	assert_contains "$out" "Remote Cloudflare tunnels and DNS records were NOT deleted"
	assert_contains "$out" "loginctl disable-linger"
}

test_uninstall_only_cftunnel_prints_direct_cloudflared_run_guidance() {
	uninstall_seed_installation managed true
	local stopped=0
	service_manager_state() { printf 'available\n'; }
	service_install_unit_effective_state() { printf 'owned\n'; }
	service_user_command() {
		case "${1:-}" in
		disable) stopped=1; return 0 ;;
		show)
			if [[ "$stopped" == 0 ]]; then
				printf 'LoadState=loaded\nActiveState=active\nSubState=running\nUnitFileState=enabled\nMainPID=321\n'
			else
				printf 'LoadState=loaded\nActiveState=inactive\nSubState=dead\nUnitFileState=disabled\nMainPID=0\n'
			fi ;;
		esac
	}

	local out
	out="$( ( main --yes ) 2>&1 )"
	assert_file_exists "$HOME/.cloudflared/zones/example.com/web.yml" "configs kept by default"
	assert_contains "$out" "cloudflared tunnel --config"
	assert_contains "$out" "example.com/web.yml"
	assert_contains "$out" "Managed cloudflared was preserved"
}

test_uninstall_interactive_cancel_makes_no_changes() {
	uninstall_seed_installation managed false
	service_manager_state() { printf 'available\n'; }
	local out
	out="$(printf '4\n' | ( main ) 2>&1)"
	assert_contains "$out" "Uninstall aborted"
	assert_file_exists "$CFTUNNEL_SERVICE_TEMPLATE" "cancel must keep template"
	assert_file_exists "$(service_install_record_path)" "cancel must keep ownership record"
}
