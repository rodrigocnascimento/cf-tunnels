#!/usr/bin/env bash
set -euo pipefail
umask 077
source "$PROJECT_DIR/tests/test_service.sh"
source "$PROJECT_DIR/lib/service-transaction.sh"

transaction_fixture() {
	service_test_context
	mkdir -m 700 "$HOME/payloads" "$HOME/checkout-one" "$HOME/checkout-two"
	transaction_candidate one
}

transaction_candidate() {
	local label="$1" hash
	printf 'template %s\n' "$label" > "$HOME/payloads/staged"
	hash="$(service_transaction_digest "$HOME/payloads/staged")"
	mv "$HOME/payloads/staged" "$HOME/payloads/$hash"
	jq -n --argjson uid "$EUID" --arg target "$HOME/checkout-$label" --arg template "$CFTUNNEL_SERVICE_TEMPLATE" --arg current "$CFTUNNEL_SERVICE_CURRENT" --arg link "$CFTUNNEL_SERVICE_BIN_DIR/cftunnel" --arg hash "$hash" --arg dep /usr/bin/cloudflared --arg label "$label" '
	{schema_version:1,uid:$uid,install_kind:"source",active_target:$target,application_version:$label,runtime_version:$label,template:$template,dependency:{path:$dep,ownership:"borrowed"},artifacts:[{path:$template,kind:"file",value:$hash},{path:$current,kind:"symlink",value:$target},{path:$link,kind:"symlink",value:($current+"/run.sh")}],units:[]}' > "$HOME/candidate.json"
}

transaction_assert_old() {
	assert_eq 'template one' "$(cat "$CFTUNNEL_SERVICE_TEMPLATE")"
	assert_eq "$HOME/checkout-one" "$(readlink "$CFTUNNEL_SERVICE_CURRENT")"
	assert_eq one "$(jq -r .application_version "$(service_install_record_path)")"
	assert_dir_not_exists "$CFTUNNEL_SERVICE_STATE_DIR/install/transaction"
}

test_service_transaction_fresh_install_and_update() {
	export HOME="$HOME/casa com espaço % "'$ (á)'
	mkdir -m 700 "$HOME"
	transaction_fixture
	service_install_publish "$HOME/candidate.json" "$HOME/payloads" > "$HOME/publication-output" 2>&1
	assert_not_contains "$(cat "$HOME/publication-output")" "unbound variable"
	transaction_assert_old
	transaction_candidate two
	service_install_publish "$HOME/candidate.json" "$HOME/payloads"
	assert_eq 'template two' "$(cat "$CFTUNNEL_SERVICE_TEMPLATE")"
	assert_eq "$HOME/checkout-two" "$(readlink "$CFTUNNEL_SERVICE_CURRENT")"
	assert_eq two "$(jq -r .application_version "$(service_install_record_path)")"
	assert_dir_not_exists "$CFTUNNEL_SERVICE_STATE_DIR/install/transaction"
	assert_eq 600 "$(stat -c %a "$CFTUNNEL_SERVICE_TEMPLATE")"
}

test_service_transaction_rejects_unmanaged_file_and_keeps_cli() {
	transaction_fixture
	mkdir -p "$CFTUNNEL_SERVICE_CONFIG_DIR"
	printf 'external\n' > "$CFTUNNEL_SERVICE_TEMPLATE"
	if service_install_publish "$HOME/candidate.json" "$HOME/payloads" >/dev/null 2>&1; then exit 1; fi
	assert_eq external "$(cat "$CFTUNNEL_SERVICE_TEMPLATE")"
	[[ ! -e "$CFTUNNEL_SERVICE_CURRENT" && ! -L "$CFTUNNEL_SERVICE_CURRENT" ]]
}

test_service_transaction_payload_hash_failure_has_no_live_writes() {
	transaction_fixture
	local hash; hash="$(jq -r '.artifacts[0].value' "$HOME/candidate.json")"
	printf 'damaged\n' > "$HOME/payloads/$hash"
	if service_install_publish "$HOME/candidate.json" "$HOME/payloads" >/dev/null 2>&1; then exit 1; fi
	assert_file_not_exists "$CFTUNNEL_SERVICE_TEMPLATE"
	assert_dir_not_exists "$CFTUNNEL_SERVICE_STATE_DIR/install/transaction"
}

test_service_transaction_external_edit_blocks_update() {
	transaction_fixture
	service_install_publish "$HOME/candidate.json" "$HOME/payloads"
	transaction_candidate two
	printf 'external\n' > "$CFTUNNEL_SERVICE_TEMPLATE"
	if service_install_publish "$HOME/candidate.json" "$HOME/payloads" >/dev/null 2>&1; then exit 1; fi
	assert_eq external "$(cat "$CFTUNNEL_SERVICE_TEMPLATE")"
	assert_eq "$HOME/checkout-one" "$(readlink "$CFTUNNEL_SERVICE_CURRENT")"
}

# Failure injection is confined to test shell functions. No production failpoint
# switches or real services are used. Each rename of a live artifact is exercised.
test_service_transaction_failure_at_each_live_rename_restores_old() {
	transaction_fixture
	service_install_publish "$HOME/candidate.json" "$HOME/payloads"
	chmod 644 "$CFTUNNEL_SERVICE_TEMPLATE"
	transaction_candidate two
	local step
	for step in 1 2 3 4; do
		(
			local count=0 failed=0
			mv() {
				if [[ "${1:-}" == -fT ]]; then
					((count+=1))
					if [[ "$count" == "$step" && "$failed" == 0 ]]; then failed=1; return 1; fi
				fi
				command mv "$@"
			}
			if service_install_publish "$HOME/candidate.json" "$HOME/payloads"; then exit 1; fi
		)
		transaction_assert_old
		assert_eq 644 "$(stat -c %a "$CFTUNNEL_SERVICE_TEMPLATE")"
	done
}

test_service_transaction_sigkill_after_each_live_rename_is_recoverable() {
	transaction_fixture
	service_install_publish "$HOME/candidate.json" "$HOME/payloads"
	transaction_candidate two
	local step
	for step in 1 2 3 4; do
		(
			local count=0
			mv() {
				command mv "$@" || return 1
				if [[ "${1:-}" == -fT ]]; then
					((count+=1))
					if [[ "$count" == "$step" ]]; then kill -KILL "$BASHPID"; fi
				fi
			}
			if service_install_publish "$HOME/candidate.json" "$HOME/payloads"; then exit 1; fi
		)
		assert_dir_exists "$CFTUNNEL_SERVICE_STATE_DIR/install/transaction"
		service_install_recover
		service_install_recover
		transaction_assert_old
	done
}

test_service_transaction_recovery_preserves_external_edit_and_blocks_mutation() {
	transaction_fixture
	service_install_publish "$HOME/candidate.json" "$HOME/payloads"
	transaction_candidate two
	(
		mv() {
			command mv "$@" || return 1
			[[ "${1:-}" != -fT ]] || kill -KILL "$BASHPID"
		}
		service_install_publish "$HOME/candidate.json" "$HOME/payloads" || true
	)
	printf 'external\n' > "$CFTUNNEL_SERVICE_TEMPLATE"
	if service_install_recover >/dev/null 2>&1; then exit 1; fi
	assert_eq external "$(cat "$CFTUNNEL_SERVICE_TEMPLATE")"
	assert_dir_exists "$CFTUNNEL_SERVICE_STATE_DIR/install/transaction"
	if service_install_with_lock touch "$HOME/effect" >/dev/null 2>&1; then exit 1; fi
	assert_file_not_exists "$HOME/effect"
}

test_service_transaction_damaged_backup_prevents_any_rollback() {
	transaction_fixture
	service_install_publish "$HOME/candidate.json" "$HOME/payloads"
	transaction_candidate two
	(
		mv() { command mv "$@" || return 1; [[ "${1:-}" != -fT ]] || kill -KILL "$BASHPID"; }
		service_install_publish "$HOME/candidate.json" "$HOME/payloads" || true
	)
	printf 'damaged\n' > "$CFTUNNEL_SERVICE_STATE_DIR/install/transaction/0.before"
	if service_install_recover >/dev/null 2>&1; then exit 1; fi
	assert_eq 'template two' "$(cat "$CFTUNNEL_SERVICE_TEMPLATE")"
	assert_dir_exists "$CFTUNNEL_SERVICE_STATE_DIR/install/transaction"
}

test_service_transaction_committed_sigkill_finishes_new_installation() {
	transaction_fixture
	service_install_publish "$HOME/candidate.json" "$HOME/payloads"
	transaction_candidate two
	(
		sync() {
			command sync "$@" || return 1
			local txn="$CFTUNNEL_SERVICE_STATE_DIR/install/transaction"
			if [[ "${2:-}" == "$txn" && -f "$txn/committed" ]]; then kill -KILL "$BASHPID"; fi
		}
		service_install_publish "$HOME/candidate.json" "$HOME/payloads" || true
	)
	assert_dir_exists "$CFTUNNEL_SERVICE_STATE_DIR/install/transaction"
	service_install_recover
	assert_eq 'template two' "$(cat "$CFTUNNEL_SERVICE_TEMPLATE")"
	assert_eq "$HOME/checkout-two" "$(readlink "$CFTUNNEL_SERVICE_CURRENT")"
	assert_eq two "$(jq -r .application_version "$(service_install_record_path)")"
	assert_dir_not_exists "$CFTUNNEL_SERVICE_STATE_DIR/install/transaction"
}

test_service_transaction_initial_sigkill_restores_absence() {
	transaction_fixture
	(
		mv() { command mv "$@" || return 1; [[ "${1:-}" != -fT ]] || kill -KILL "$BASHPID"; }
		service_install_publish "$HOME/candidate.json" "$HOME/payloads" || true
	)
	service_install_recover
	assert_file_not_exists "$CFTUNNEL_SERVICE_TEMPLATE"
	assert_file_not_exists "$(service_install_record_path)"
	[[ ! -e "$CFTUNNEL_SERVICE_CURRENT" && ! -L "$CFTUNNEL_SERVICE_CURRENT" ]]
	assert_dir_not_exists "$CFTUNNEL_SERVICE_STATE_DIR/install/transaction"
}

test_service_transaction_corrupt_global_path_in_manifest_is_not_executed() {
	transaction_fixture
	service_install_publish "$HOME/candidate.json" "$HOME/payloads"
	transaction_candidate two
	(
		mv() { command mv "$@" || return 1; [[ "${1:-}" != -fT ]] || kill -KILL "$BASHPID"; }
		service_install_publish "$HOME/candidate.json" "$HOME/payloads" || true
	)
	local manifest="$CFTUNNEL_SERVICE_STATE_DIR/install/transaction/manifest.json" data
	data="$(jq '.entries[0].path="/etc/systemd/system/cloudflared@.service"' "$manifest")"
	printf '%s\n' "$data" > "$manifest"
	if service_install_recover >/dev/null 2>&1; then exit 1; fi
	assert_eq 'template two' "$(cat "$CFTUNNEL_SERVICE_TEMPLATE")"
	assert_dir_exists "$CFTUNNEL_SERVICE_STATE_DIR/install/transaction"
}

test_service_transaction_interrupted_rollback_is_idempotent() {
	transaction_fixture
	service_install_publish "$HOME/candidate.json" "$HOME/payloads"
	transaction_candidate two
	(
		local count=0
		mv() {
			command mv "$@" || return 1
			if [[ "${1:-}" == -fT ]]; then ((count+=1)); [[ "$count" != 2 ]] || kill -KILL "$BASHPID"; fi
		}
		service_install_publish "$HOME/candidate.json" "$HOME/payloads" || true
	)
	(
		mv() { command mv "$@" || return 1; [[ "${1:-}" != -fT ]] || kill -KILL "$BASHPID"; }
		service_install_recover || true
	)
	assert_dir_exists "$CFTUNNEL_SERVICE_STATE_DIR/install/transaction"
	service_install_recover
	transaction_assert_old
}

test_service_transaction_symlinked_state_never_gets_deleted() {
	transaction_fixture
	service_install_with_lock true
	mkdir "$HOME/foreign"
	printf 'preserve\n' > "$HOME/foreign/data"
	ln -s "$HOME/foreign" "$CFTUNNEL_SERVICE_STATE_DIR/install/transaction"
	if service_install_recover >/dev/null 2>&1; then exit 1; fi
	assert_eq preserve "$(cat "$HOME/foreign/data")"
	[[ -L "$CFTUNNEL_SERVICE_STATE_DIR/install/transaction" ]]
}

test_service_transaction_unlocked_internal_mutation_is_rejected() {
	transaction_fixture
	if service_install_publish_locked "$HOME/candidate.json" "$HOME/payloads" >/dev/null 2>&1; then exit 1; fi
	if service_install_recover_locked >/dev/null 2>&1; then exit 1; fi
	assert_dir_not_exists "$CFTUNNEL_SERVICE_STATE_DIR"
}

test_service_transaction_failure_before_intent_preserves_installation() {
	transaction_fixture
	service_install_publish "$HOME/candidate.json" "$HOME/payloads"
	transaction_candidate two
	(
		mv() {
			[[ "${1:-}" != -T || "${4:-}" != "$CFTUNNEL_SERVICE_STATE_DIR/install/transaction" ]] || return 1
			command mv "$@"
		}
		if service_install_publish "$HOME/candidate.json" "$HOME/payloads"; then exit 1; fi
	)
	transaction_assert_old
}

test_service_transaction_recovery_rejects_record_manifest_mismatch() {
	transaction_fixture
	service_install_publish "$HOME/candidate.json" "$HOME/payloads"
	transaction_candidate two
	(
		mv() { command mv "$@" || return 1; [[ "${1:-}" != -fT ]] || kill -KILL "$BASHPID"; }
		service_install_publish "$HOME/candidate.json" "$HOME/payloads" || true
	)
	local manifest="$CFTUNNEL_SERVICE_STATE_DIR/install/transaction/manifest.json" data
	# Keep the manifest structurally valid and the observed live image matching;
	# the recorded next ownership still names checkout-two, so this must fail.
	data="$(jq --arg old "$HOME/checkout-one" '.entries[1].after.value=$old' "$manifest")"
	printf '%s\n' "$data" > "$manifest"
	if service_install_recover >/dev/null 2>&1; then exit 1; fi
	assert_eq 'template two' "$(cat "$CFTUNNEL_SERVICE_TEMPLATE")"
	assert_dir_exists "$CFTUNNEL_SERVICE_STATE_DIR/install/transaction"
}

test_service_transaction_unknown_backup_is_preserved() {
	transaction_fixture
	service_install_publish "$HOME/candidate.json" "$HOME/payloads"
	transaction_candidate two
	(
		mv() { command mv "$@" || return 1; [[ "${1:-}" != -fT ]] || kill -KILL "$BASHPID"; }
		service_install_publish "$HOME/candidate.json" "$HOME/payloads" || true
	)
	local txn="$CFTUNNEL_SERVICE_STATE_DIR/install/transaction"
	# The corresponding image is a symlink: this extra regular file is not owned.
	printf 'preserve\n' > "$txn/1.before"
	if service_install_recover >/dev/null 2>&1; then exit 1; fi
	assert_eq preserve "$(cat "$txn/1.before")"
	assert_eq 'template two' "$(cat "$CFTUNNEL_SERVICE_TEMPLATE")"
	assert_dir_exists "$txn"
}

test_service_transaction_sigkill_during_scratch_copy_is_recoverable() {
	transaction_fixture
	service_install_publish "$HOME/candidate.json" "$HOME/payloads"
	transaction_candidate two
	(
		cp() {
			if [[ "${3:-}" == */.cftunnel-publish-*/value ]]; then
				printf 'partial\n' > "$3"
				kill -KILL "$BASHPID"
			fi
			command cp "$@"
		}
		service_install_publish "$HOME/candidate.json" "$HOME/payloads" || true
	)
	service_install_recover
	transaction_assert_old
	local -a scratch=()
	shopt -s nullglob
	scratch=("$CFTUNNEL_SERVICE_CONFIG_DIR"/.cftunnel-publish-*)
	assert_eq 0 "${#scratch[@]}"
}
