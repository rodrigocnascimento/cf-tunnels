#!/usr/bin/env bash
set -euo pipefail
umask 077

source "$PROJECT_DIR/tests/test_service.sh"
source "$PROJECT_DIR/lib/service-install.sh"
source "$PROJECT_DIR/lib/service-launcher.sh"
source "$PROJECT_DIR/lib/service-transaction.sh"
source "$PROJECT_DIR/lib/service-install-stage.sh"
source "$PROJECT_DIR/lib/service-update.sh"

# ── Fixtures ──

update_fake_cloudflared() {
	local path="$1" version="${2:-2026.1.1}"
	mkdir -p "${path%/*}"
	cat > "$path" <<BIN
#!/bin/sh
if [ "\${1:-}" = "--version" ]; then
	echo "cloudflared version $version (update test)"
	exit 0
fi
exit 1
BIN
	chmod 755 "$path"
}

# Publish a minimal valid installation record so cli-update has something to
# update. A borrowed baseline references an external binary instead of a managed
# copy under ~/.local/bin.
update_publish_baseline() {
	local ownership="${1:-managed}" version="${2:-0.18.1}" target="$HOME/checkout"
	local work="$HOME/stage/work" payloads="$HOME/stage/payloads" output dep hash candidate
	update_harness
	mkdir -p "$target" "$work" "$payloads"
	chmod 700 "$work" "$payloads"
	if [[ "$ownership" == borrowed ]]; then
		update_fake_cloudflared "$HOME/borrowed/cloudflared" 2026.1.1
		output="$(service_stage_dependency_borrowed "$HOME/borrowed/cloudflared" "$payloads")" || return 1
		dep="$(jq -c .dependency <<< "$output")"
		hash=""
	else
		update_fake_cloudflared "$work/cloudflared" 2026.1.1
		output="$(service_stage_dependency_managed "$work/cloudflared" "$payloads")" || return 1
		dep="$(jq -c .dependency <<< "$output")"
		hash="$(jq -r .artifact.value <<< "$output")"
	fi
	candidate="$(service_stage_candidate_path)" || return 1
	service_stage_candidate "$candidate" "$payloads" source "$target" "$version" "$version" "$dep" link "$hash" >/dev/null || return 1
	service_install_publish "$candidate" "$payloads" || return 1
}

update_harness() {
	service_test_context
	unset RUN_USER
	PATH="/usr/bin:/bin"
	export PATH
	service_update_fetch_latest() { update_fake_cloudflared "$1" "${UPDATE_TEST_VERSION:-2026.2.0}"; }
}

# Run cli-update in a nested subshell so an unexpected failure does not abort.
update_main() {
	( op_cli_update )
}

update_record() {
	jq -c . "$(service_install_record_path)"
}

update_cloudflared_hash() {
	jq -r --arg p "$CFTUNNEL_SERVICE_BIN_DIR/cloudflared" '(.artifacts[] | select(.path == $p) | .value) // ""' -- "$(service_install_record_path)"
}

# ── Tests ──

test_update_replaces_managed_binary_atomically() {
	update_publish_baseline
	local record old_hash template_before
	record="$(service_install_record_path)"
	old_hash="$(jq -r --arg p "$CFTUNNEL_SERVICE_BIN_DIR/cloudflared" '.artifacts[] | select(.path == $p) | .value' -- "$record")"
	template_before="$(jq -r --arg p "$CFTUNNEL_SERVICE_TEMPLATE" '.artifacts[] | select(.path == $p) | .value' -- "$record")"

	UPDATE_TEST_VERSION=2026.2.0 op_cli_update

	local new_hash template_after
	new_hash="$(jq -r --arg p "$CFTUNNEL_SERVICE_BIN_DIR/cloudflared" '.artifacts[] | select(.path == $p) | .value' -- "$(service_install_record_path)")"
	template_after="$(jq -r --arg p "$CFTUNNEL_SERVICE_TEMPLATE" '.artifacts[] | select(.path == $p) | .value' -- "$(service_install_record_path)")"
	[[ "$new_hash" =~ ^[a-f0-9]{64}$ ]] || { echo "managed artifact is not hashed" >&2; exit 1; }
	assert_ne "$old_hash" "$new_hash" "cli-update must replace the managed binary"

	assert_eq "$new_hash" "$(sha256sum "$CFTUNNEL_SERVICE_BIN_DIR/cloudflared" | cut -d' ' -f1)"
	"$CFTUNNEL_SERVICE_BIN_DIR/cloudflared" --version | grep -q '2026.2.0' || { echo "live binary is not the new version" >&2; exit 1; }

	# A binary-only change must leave the template, pointers and link untouched.
	assert_eq "$template_before" "$template_after" "the template must not change on cli-update"
	assert_eq "$HOME/checkout" "$(readlink "$CFTUNNEL_SERVICE_CURRENT")"
	assert_eq "$CFTUNNEL_SERVICE_CURRENT/run.sh" "$(readlink "$CFTUNNEL_SERVICE_BIN_DIR/cftunnel")"
	assert_eq managed "$(jq -r .dependency.ownership "$(service_install_record_path)")"
}

test_update_is_a_noop_when_already_latest() {
	update_publish_baseline
	local before after
	before="$(jq -r --arg p "$CFTUNNEL_SERVICE_BIN_DIR/cloudflared" '.artifacts[]|select(.path==$p)|.value' "$(service_install_record_path)")"
	UPDATE_TEST_VERSION=2026.1.1 op_cli_update > "$HOME/update.log" 2>&1
	after="$(jq -r --arg p "$CFTUNNEL_SERVICE_BIN_DIR/cloudflared" '.artifacts[]|select(.path==$p)|.value' "$(service_install_record_path)")"
	assert_eq "$before" "$after" "an unchanged dependency must not be republished"
	assert_contains "$(cat "$HOME/update.log")" "already the latest"
}

test_update_refuses_a_borrowed_dependency() {
	update_publish_baseline borrowed
	local before
	before="$(cat "$(service_install_record_path)")"
	if (
		service_test_context
		UPDATE_TEST_VERSION=2026.2.0
		op_cli_update
	) >"$HOME/update.log" 2>&1; then
		echo "cli-update updated a borrowed dependency" >&2
		exit 1
	fi
	assert_eq "$before" "$(cat "$(service_install_record_path)")"
	assert_file_not_exists "$CFTUNNEL_SERVICE_BIN_DIR/cloudflared"
}

test_update_refuses_without_an_installation_record() {
	service_test_context
	if (
		service_update_fetch_latest() { return 1; }
		op_cli_update
	) >/dev/null 2>&1; then
		echo "cli-update proceeded without an ownership record" >&2
		exit 1
	fi
	assert_file_not_exists "$(service_install_record_path)"
}

test_update_reports_pending_restart_for_active_units() {
	update_publish_baseline
	local record config
	record="$(service_install_record_path)"
	config="$CFTUNNEL_SERVICE_HOME/.cloudflared/demo.yml"
	jq --arg u cloudflared@demo.service --arg c "$config" \
		'.units = [{manager:"user",unit:$u,config:$c}]' -- "$record" > "$record.next"
	chmod 600 "$record.next"
	mv -T -- "$record.next" "$record"
	service_install_record_validate "$record"

	service_user_command() {
		[[ "$*" == *ActiveState* ]] || return 1
		printf 'active\n'
	}
	UPDATE_TEST_VERSION=2026.3.0 op_cli_update > "$HOME/update.log" 2>&1
	assert_contains "$(cat "$HOME/update.log")" "systemctl --user restart cloudflared@demo.service"
}

test_update_tolerates_an_unqueryable_manager() {
	update_publish_baseline
	local record config
	record="$(service_install_record_path)"
	config="$CFTUNNEL_SERVICE_HOME/.cloudflared/demo.yml"
	jq --arg u cloudflared@demo.service --arg c "$config" \
		'.units = [{manager:"user",unit:"cloudflared@demo.service",config:$c}]' -- "$record" > "$record.next"
	chmod 600 "$record.next"
	mv -T -- "$record.next" "$record"

	service_user_command() { return 1; }
	UPDATE_TEST_VERSION=2026.3.0 op_cli_update > "$HOME/update.log" 2>&1
	assert_contains "$(cat "$HOME/update.log")" "could not query the user manager"
	assert_eq managed "$(jq -r .dependency.ownership "$(service_install_record_path)")"
}

test_update_rejects_partial_download_without_touching_the_installation() {
	update_publish_baseline
	local before
	before="$(jq -r --arg p "$CFTUNNEL_SERVICE_BIN_DIR/cloudflared" '.artifacts[]|select(.path==$p)|.value' -- "$(service_install_record_path)")"

	if (
		# Restore the real downloader over the harness stub, then exercise it
		# with a curl that only ever writes a partial file and fails, as a
		# truncated transfer would.
		unset _CFTUNNEL_SERVICE_UPDATE_LOADED
		source "$PROJECT_DIR/lib/service-update.sh"
		curl() {
			local destination=""
			while [[ $# -gt 0 ]]; do
				[[ "$1" == -o ]] && { destination="$2"; shift; }
				shift
			done
			[[ -z "$destination" ]] || printf 'partial download\n' > "$destination"
			return 1
		}
		op_cli_update
	) >/dev/null 2>&1; then
		echo "cli-update accepted a partial download" >&2
		exit 1
	fi
	assert_eq "$before" "$(jq -r --arg p "$CFTUNNEL_SERVICE_BIN_DIR/cloudflared" '.artifacts[]|select(.path==$p)|.value' -- "$(service_install_record_path)")"
	assert_eq managed "$(jq -r .dependency.ownership "$(service_install_record_path)")"
}
