#!/usr/bin/env bash
set -euo pipefail
umask 077
source "$PROJECT_DIR/tests/test_service.sh"
source "$PROJECT_DIR/lib/service-probe.sh"
source "$PROJECT_DIR/lib/service-readiness.sh"

readiness_fixture() {
	service_test_context
	service_manager_state() { printf 'available\n'; }
	service_linger_state() { printf '%s\n' "${FIX_LINGER:-enabled}"; }
	service_readiness_template_state() { printf '%s\n' "${FIX_TEMPLATE:-owned}"; }
	service_readiness_launcher_state() { printf '%s\n' "${FIX_LAUNCHER:-present}"; }
	service_readiness_dependency_state() { printf '%s\n' "${FIX_DEP:-present}"; }
	service_probe_hardening_state_cached() { printf '%s\n' "${FIX_HARDENING:-supported}"; }
	service_probe_journal_state_cached() { printf '%s\n' "${FIX_JOURNAL:-available}"; }
	service_readiness_legacy_conflict_state() { printf '%s\n' "${FIX_LEGACY:-none}"; }
}

test_service_manager_state_requires_user_manager() {
	service_test_socket
	local bin="$HOME/bin"
	mkdir "$bin"
	cat > "$bin/systemctl" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$@" >> "$CFTUNNEL_TEST_LOG"
printf '257-fixture\n'
SH
	chmod 755 "$bin/systemctl"
	export CFTUNNEL_TEST_LOG="$HOME/systemctl.log"
	assert_eq available "$(PATH="$bin:$PATH" service_manager_state)"
	assert_contains "$(cat "$CFTUNNEL_TEST_LOG")" '--user'
	cat > "$bin/systemctl" <<'SH'
#!/usr/bin/env bash
exit 1
SH
	chmod 755 "$bin/systemctl"
	assert_eq unavailable "$(PATH="$bin:$PATH" service_manager_state)"
}

test_service_linger_state_reads_explicit_numeric_uid() {
	service_test_context
	local bin="$HOME/bin"
	mkdir "$bin"
	cat > "$bin/loginctl" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$@" >> "$CFTUNNEL_TEST_LOG"
printf '%s\n' "${FIX_LINGER_VALUE:-yes}"
SH
	chmod 755 "$bin/loginctl"
	export CFTUNNEL_TEST_LOG="$HOME/loginctl.log"
	assert_eq enabled "$(PATH="$bin:$PATH" service_linger_state)"
	assert_contains "$(cat "$CFTUNNEL_TEST_LOG")" '--no-ask-password'
	assert_contains "$(cat "$CFTUNNEL_TEST_LOG")" "$EUID"
	assert_not_contains "$(cat "$CFTUNNEL_TEST_LOG")" '--user'
	assert_not_contains "$(cat "$CFTUNNEL_TEST_LOG")" 'enable-linger'
	cat > "$bin/loginctl" <<'SH'
#!/usr/bin/env bash
printf 'no\n'
SH
	chmod 755 "$bin/loginctl"
	assert_eq disabled "$(PATH="$bin:$PATH" service_linger_state)"
	cat > "$bin/loginctl" <<'SH'
#!/usr/bin/env bash
printf 'garbage\n'
exit 1
SH
	chmod 755 "$bin/loginctl"
	assert_eq unknown "$(PATH="$bin:$PATH" service_linger_state)"
}

test_service_linger_enable_is_explicit_and_rechecks() {
	service_test_context
	local bin="$HOME/bin"
	mkdir "$bin"
	cat > "$bin/loginctl" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$@" >> "$CFTUNNEL_TEST_LOG"
case "$*" in
*enable-linger*) : > "$HOME/linger-state" ;;
esac
if [[ "$*" == *show-user* ]]; then
	if [[ -f "$HOME/linger-state" ]]; then printf 'yes\n'; else printf 'no\n'; fi
fi
SH
	chmod 755 "$bin/loginctl"
	export CFTUNNEL_TEST_LOG="$HOME/loginctl.log"
	assert_eq disabled "$(PATH="$bin:$PATH" service_linger_state)"
	PATH="$bin:$PATH" service_linger_enable || exit 1
	assert_eq enabled "$(PATH="$bin:$PATH" service_linger_state)"
	assert_contains "$(cat "$CFTUNNEL_TEST_LOG")" 'enable-linger'
	assert_contains "$(cat "$CFTUNNEL_TEST_LOG")" "$EUID"
}

test_service_linger_enable_fails_closed_on_denied_policy() {
	service_test_context
	local bin="$HOME/bin"
	mkdir "$bin"
	cat > "$bin/loginctl" <<'SH'
#!/usr/bin/env bash
exit 1
SH
	chmod 755 "$bin/loginctl"
	if PATH="$bin:$PATH" service_linger_enable >/dev/null 2>&1; then exit 1; fi
	assert_eq unknown "$(PATH="$bin:$PATH" service_linger_state)"
}

test_service_readiness_reports_all_checks_when_ready() {
	readiness_fixture
	local out
	out="$(service_readiness_collect)"
	assert_eq true "$(jq -r .ready <<< "$out")"
	assert_eq ready "$(jq -r .reason <<< "$out")"
	assert_eq user "$(jq -r .manager <<< "$out")"
	assert_eq 0 "$(jq '.blockers | length' <<< "$out")"
	assert_eq 8 "$(jq '.checks | length' <<< "$out")"
	assert_eq true "$(jq -r '.checks.user_manager' <<< "$out")"
	assert_eq true "$(jq -r '.checks.linger' <<< "$out")"
	assert_eq true "$(jq -r '.checks.template' <<< "$out")"
	assert_eq true "$(jq -r '.checks.launcher' <<< "$out")"
	assert_eq true "$(jq -r '.checks.cloudflared' <<< "$out")"
	assert_eq true "$(jq -r '.checks.hardening' <<< "$out")"
	assert_eq true "$(jq -r '.checks.journal' <<< "$out")"
	assert_eq false "$(jq -r '.checks.legacy_conflict' <<< "$out")"
}

test_service_readiness_separates_manager_linger_and_enablement() {
	readiness_fixture
	local out
	FIX_LINGER=disabled
	out="$(service_readiness_collect)"
	assert_eq false "$(jq -r .ready <<< "$out")"
	assert_eq linger_required "$(jq -r .reason <<< "$out")"
	assert_eq true "$(jq -r '.checks.user_manager' <<< "$out")"
	assert_eq false "$(jq -r '.checks.linger' <<< "$out")"
	FIX_LINGER=unknown
	out="$(service_readiness_collect)"
	assert_eq linger_unknown "$(jq -r .reason <<< "$out")"
	assert_eq null "$(jq -r '.checks.linger' <<< "$out")"
}

test_service_readiness_reports_hardening_journal_and_legacy() {
	readiness_fixture
	local out
	FIX_HARDENING=unsupported
	out="$(service_readiness_collect)"
	assert_eq hardening_unsupported "$(jq -r .reason <<< "$out")"
	assert_eq false "$(jq -r '.checks.hardening' <<< "$out")"
	FIX_HARDENING=supported FIX_JOURNAL=unavailable
	out="$(service_readiness_collect)"
	assert_eq journal_unavailable "$(jq -r .reason <<< "$out")"
	assert_eq false "$(jq -r '.checks.journal' <<< "$out")"
	FIX_JOURNAL=available FIX_LEGACY=conflict
	out="$(service_readiness_collect)"
	assert_eq legacy_conflict "$(jq -r .reason <<< "$out")"
	assert_eq true "$(jq -r '.checks.legacy_conflict' <<< "$out")"
	FIX_LEGACY=unknown
	out="$(service_readiness_collect)"
	assert_eq legacy_state_unknown "$(jq -r .reason <<< "$out")"
	assert_eq null "$(jq -r '.checks.legacy_conflict' <<< "$out")"
}

test_service_readiness_reason_precedence_is_canonical() {
	readiness_fixture
	FIX_LEGACY=conflict FIX_JOURNAL=unavailable FIX_HARDENING=unknown
	local out
	out="$(service_readiness_collect)"
	assert_eq hardening_unknown "$(jq -r .reason <<< "$out")"
	assert_eq 3 "$(jq '.blockers | length' <<< "$out")"
	assert_contains "$(jq -r '.blockers | join(",")' <<< "$out")" journal_unavailable
	assert_contains "$(jq -r '.blockers | join(",")' <<< "$out")" legacy_conflict
}

test_service_readiness_blocks_wrong_user() {
	service_test_context
	RUN_USER=root
	local out
	out="$(service_readiness_collect)"
	assert_eq false "$(jq -r .ready <<< "$out")"
	assert_eq wrong_user "$(jq -r .reason <<< "$out")"
	assert_contains "$(jq -r '.blockers | join(",")' <<< "$out")" wrong_user
}

test_service_readiness_blocks_pending_publication() {
	readiness_fixture
	mkdir -p "$CFTUNNEL_SERVICE_STATE_DIR/install/transaction"
	local out
	out="$(service_readiness_collect)"
	assert_eq false "$(jq -r .ready <<< "$out")"
	assert_eq migration_incomplete "$(jq -r .reason <<< "$out")"
}

test_service_readiness_never_enables_linger() {
	service_test_context
	local bin="$HOME/bin"
	mkdir "$bin"
	cat > "$bin/loginctl" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$@" >> "$CFTUNNEL_TEST_LOG"
printf 'no\n'
SH
	chmod 755 "$bin/loginctl"
	export CFTUNNEL_TEST_LOG="$HOME/loginctl.log"
	service_manager_state() { printf 'available\n'; }
	service_readiness_template_state() { printf 'missing\n'; }
	service_readiness_launcher_state() { printf 'missing\n'; }
	service_readiness_dependency_state() { printf 'missing\n'; }
	service_probe_hardening_state_cached() { printf 'unknown\n'; }
	service_probe_journal_state_cached() { printf 'unknown\n'; }
	service_readiness_legacy_conflict_state() { printf 'none\n'; }
	PATH="$bin:$PATH" service_readiness_collect >/dev/null
	assert_not_contains "$(cat "$CFTUNNEL_TEST_LOG")" 'enable-linger'
}

test_service_readiness_legacy_conflict_detection() {
	service_test_context
	mkdir -p "$CFTUNNEL_SERVICE_STATE_DIR/install" "$HOME/checkout"
	chmod 700 "$CFTUNNEL_SERVICE_STATE_DIR/install"
	jq -n --argjson uid "$EUID" --arg target "$HOME/checkout" --arg template "$CFTUNNEL_SERVICE_TEMPLATE" \
		--arg current "$CFTUNNEL_SERVICE_CURRENT" --arg dep "$HOME/.local/bin/cloudflared" \
		--arg config "$HOME/.cloudflared/zones/example.com/web.yml" '
		{schema_version:1,uid:$uid,install_kind:"source",active_target:$target,application_version:"0.18.1",
		 runtime_version:"0.18.1",template:$template,dependency:{path:$dep,ownership:"borrowed"},
		 artifacts:[{path:$current,kind:"symlink",value:$target}],
		 units:[{manager:"user",unit:"cloudflared@example.com_web.service",config:$config}]}' > "$(service_install_record_path)"
	chmod 600 "$(service_install_record_path)"
	service_readiness_system_unit() { printf 'LoadState=loaded\nActiveState=inactive\nUnitFileState=enabled\n'; }
	assert_eq conflict "$(service_readiness_legacy_conflict_state)"
	service_readiness_system_unit() { printf 'LoadState=loaded\nActiveState=active\nUnitFileState=disabled\n'; }
	assert_eq conflict "$(service_readiness_legacy_conflict_state)"
	service_readiness_system_unit() { printf 'LoadState=loaded\nActiveState=inactive\nUnitFileState=disabled\n'; }
	assert_eq none "$(service_readiness_legacy_conflict_state)"
	service_readiness_system_unit() { printf 'LoadState=not-found\nActiveState=inactive\n'; }
	assert_eq none "$(service_readiness_legacy_conflict_state)"
	service_readiness_system_unit() { return 1; }
	assert_eq unknown "$(service_readiness_legacy_conflict_state)"
}
