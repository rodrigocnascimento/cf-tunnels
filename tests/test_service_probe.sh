#!/usr/bin/env bash
set -euo pipefail
umask 077
source "$PROJECT_DIR/tests/test_service.sh"
source "$PROJECT_DIR/lib/service-launcher.sh"
source "$PROJECT_DIR/lib/service-probe.sh"

probe_good_facts() {
	jq -cn '{nnp:"1",nofile_soft:"65536",nofile_hard:"65536",uid_map_count:"1",memory_max:"268435456",
		tmp_isolated:"1",unix_disposition:"denied",inet_disposition:"allowed",rt_disposition:"denied",journal:"1"}'
}

test_service_probe_properties_cover_required_template_directives() {
	service_test_context
	local template property
	template="$(service_user_template)"
	while IFS= read -r property; do
		assert_contains "$template" "$property"
	done < <(service_probe_required_properties)
}

test_service_probe_hardening_state_classification() {
	assert_eq supported "$(service_probe_hardening_state "$(probe_good_facts)")"
	assert_eq unsupported "$(service_probe_hardening_state "$(jq -c '.nnp="0"' <<< "$(probe_good_facts)")")"
	assert_eq unsupported "$(service_probe_hardening_state "$(jq -c '.tmp_isolated="0"' <<< "$(probe_good_facts)")")"
	assert_eq unsupported "$(service_probe_hardening_state "$(jq -c '.memory_max="134217728"' <<< "$(probe_good_facts)")")"
	assert_eq unsupported "$(service_probe_hardening_state "$(jq -c '.unix_disposition="allowed"' <<< "$(probe_good_facts)")")"
	assert_eq unsupported "$(service_probe_hardening_state "$(jq -c '.nofile_hard="1024"' <<< "$(probe_good_facts)")")"
	# A value that could not be observed must never be treated as passing.
	assert_eq unknown "$(service_probe_hardening_state "$(jq -c '.rt_disposition="unknown"' <<< "$(probe_good_facts)")")"
	assert_eq unknown "$(service_probe_hardening_state "$(jq -c '.memory_max="unknown"' <<< "$(probe_good_facts)")")"
}

test_service_probe_evidence_missing_is_read_only_unknown() {
	service_test_context
	assert_eq unknown "$(service_probe_hardening_state_cached)"
	assert_eq unknown "$(service_probe_journal_state_cached)"
	assert_eq '{"hardening":"unknown","journal":"unknown","checked_at":null}' "$(service_probe_evidence | jq -c .)"
	assert_dir_not_exists "$CFTUNNEL_SERVICE_STATE_DIR"
}

test_service_probe_run_caches_and_revalidates_context() {
	service_test_context
	mkdir -p "${CFTUNNEL_SERVICE_TEMPLATE%/*}" "$CFTUNNEL_SERVICE_STATE_DIR"
	service_user_template > "$CFTUNNEL_SERVICE_TEMPLATE"
	service_manager_version() { printf '257-fixture\n'; }
	service_probe_execute() { probe_good_facts; }
	service_probe_run || exit 1
	local evidence
	evidence="$(service_probe_evidence_path)"
	assert_file_exists "$evidence"
	assert_eq 600 "$(stat -c '%a' "$evidence")"
	assert_eq supported "$(service_probe_hardening_state_cached)"
	assert_eq available "$(service_probe_journal_state_cached)"
	# Template drift invalidates cached evidence without running a probe.
	printf '# drift\n' >> "$CFTUNNEL_SERVICE_TEMPLATE"
	assert_eq unknown "$(service_probe_hardening_state_cached)"
	assert_eq unknown "$(service_probe_journal_state_cached)"
}

test_service_probe_corrupt_or_unsafe_cache_is_unknown() {
	service_test_context
	mkdir -p "${CFTUNNEL_SERVICE_TEMPLATE%/*}" "$CFTUNNEL_SERVICE_STATE_DIR"
	service_user_template > "$CFTUNNEL_SERVICE_TEMPLATE"
	service_manager_version() { printf '257-fixture\n'; }
	service_probe_execute() { probe_good_facts; }
	service_probe_run || exit 1
	local evidence
	evidence="$(service_probe_evidence_path)"
	# Multiple JSON documents are corrupt.
	printf '%s\n%s\n' "$(cat "$evidence")" "$(cat "$evidence")" > "$evidence"
	assert_eq unknown "$(service_probe_hardening_state_cached)"
	# A symlinked cache is refused even when its target looks valid.
	service_probe_run || exit 1
	mv "$evidence" "$evidence.saved"
	ln -s "$evidence.saved" "$evidence"
	assert_eq unknown "$(service_probe_hardening_state_cached)"
	# A public mode is refused.
	rm -f "$evidence"
	service_probe_run || exit 1
	chmod 644 "$evidence"
	assert_eq unknown "$(service_probe_hardening_state_cached)"
}

test_service_probe_execute_stops_units_on_failure() {
	service_test_context
	service_probe_start_unit() { service_error probe_start_failed; return 1; }
	service_probe_stop_unit() { printf '%s\n' "$1" >> "$HOME/stopped"; }
	if service_probe_execute >/dev/null 2>&1; then exit 1; fi
	assert_file_exists "$HOME/stopped"
	assert_contains "$(cat "$HOME/stopped")" 'cftunnel-probe-'
}

test_service_probe_behavior_unit_passes_code_as_argv_not_a_tmp_file() {
	# The probe unit runs with PrivateTmp=true, so a helper script written under
	# /tmp would be invisible. The behaviour code must travel as an argument.
	service_test_context
	service_probe_required_properties() { printf 'NoNewPrivileges=true\n'; }
	service_bounded() {
		printf '%s\n' "$@" >> "$HOME/bounded"
		printf 'CFTUNNEL_PROBE_UNIX=denied\nCFTUNNEL_PROBE_INET=allowed\nCFTUNNEL_PROBE_RT=denied\n'
	}
	local out
	out="$(service_probe_behavior_unit cftunnel-behavior.service "$(service_probe_behavior_script)")"
	assert_eq denied "$(jq -r .unix_disposition <<< "$out")"
	assert_eq allowed "$(jq -r .inet_disposition <<< "$out")"
	assert_eq denied "$(jq -r .rt_disposition <<< "$out")"
	assert_contains "$(cat "$HOME/bounded")" '-c'
	assert_contains "$(cat "$HOME/bounded")" 'CFTUNNEL_PROBE_UNIX'
	assert_not_contains "$(cat "$HOME/bounded")" '/tmp/'
}
