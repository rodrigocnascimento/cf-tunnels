#!/usr/bin/env bash
set -euo pipefail
umask 077
source "$PROJECT_DIR/tests/test_service.sh"
source "$PROJECT_DIR/lib/service-launcher.sh"
source "$PROJECT_DIR/lib/service-transaction.sh"
source "$PROJECT_DIR/lib/service-install-stage.sh"

stage_fake_cloudflared() {
	local path="$1"
	mkdir -p "${path%/*}"
	cat > "$path" <<'BIN'
#!/usr/bin/env bash
[[ "${1:-}" == "--version" ]] || exit 1
echo "cloudflared version 2026.1.1 (stage test)"
BIN
	chmod 755 "$path"
}

stage_fixture() {
	service_test_context
	mkdir -m 700 "$HOME/payloads" "$HOME/checkout"
	stage_fake_cloudflared "$HOME/src-bin/cloudflared"
}

stage_managed() {
	local output
	output="$(service_stage_dependency_managed "$HOME/src-bin/cloudflared" "$HOME/payloads")" || return 1
	STAGE_DEP="$(jq -c .dependency <<< "$output")"
	STAGE_BIN_HASH="$(jq -r .artifact.value <<< "$output")"
}

stage_candidate() {
	local candidate
	candidate="$(service_stage_candidate_path)" || return 1
	service_stage_candidate "$candidate" "$HOME/payloads" source "$HOME/checkout" 0.18.1 0.18.1 "$STAGE_DEP" "$1" "$2"
}

test_service_stage_managed_dependency_stages_private_payload() {
	stage_fixture
	stage_managed
	assert_eq managed "$(jq -r .ownership <<< "$STAGE_DEP")"
	assert_eq "$CFTUNNEL_SERVICE_BIN_DIR/cloudflared" "$(jq -r .path <<< "$STAGE_DEP")"
	[[ "$STAGE_BIN_HASH" =~ ^[a-f0-9]{64}$ ]] || { echo 'bad dependency hash' >&2; exit 1; }
	assert_file_exists "$HOME/payloads/$STAGE_BIN_HASH"
	assert_eq 600 "$(stat -c %a "$HOME/payloads/$STAGE_BIN_HASH")"
	assert_eq "$HOME/src-bin/cloudflared" "$(cmp -s "$HOME/src-bin/cloudflared" "$HOME/payloads/$STAGE_BIN_HASH" && echo "$HOME/src-bin/cloudflared")"
}

test_service_stage_dependency_rejects_invalid_executables() {
	stage_fixture
	local broken="$HOME/src-bin/broken" nonexe="$HOME/src-bin/nonexe"
	printf '#!/usr/bin/env bash\nexit 3\n' > "$broken"
	chmod 755 "$broken"
	if service_stage_dependency_managed "$broken" "$HOME/payloads" >/dev/null 2>&1; then exit 1; fi
	printf 'not executable\n' > "$nonexe"
	chmod 644 "$nonexe"
	if service_stage_dependency_managed "$nonexe" "$HOME/payloads" >/dev/null 2>&1; then exit 1; fi
	ln -s "$HOME/src-bin/cloudflared" "$HOME/src-bin/link"
	if service_stage_dependency_managed "$HOME/src-bin/link" "$HOME/payloads" >/dev/null 2>&1; then exit 1; fi
	if [[ -n "$(find "$HOME/payloads" -type f)" ]]; then echo 'no invalid dependency may be staged' >&2; exit 1; fi
}

test_service_stage_borrowed_dependency_is_validated_in_place() {
	stage_fixture
	stage_fake_cloudflared "$HOME/borrowed/cloudflared"
	local output
	output="$(service_stage_dependency_borrowed "$HOME/borrowed/cloudflared" "$HOME/payloads")"
	assert_eq borrowed "$(jq -r .dependency.ownership <<< "$output")"
	assert_eq "$HOME/borrowed/cloudflared" "$(jq -r .dependency.path <<< "$output")"
	[[ -z "$(find "$HOME/payloads" -type f)" ]]
	# A binary inside the owned bin directory must be managed, never borrowed.
	mkdir -p "$CFTUNNEL_SERVICE_BIN_DIR"
	stage_fake_cloudflared "$CFTUNNEL_SERVICE_BIN_DIR/cloudflared"
	if service_stage_dependency_borrowed "$CFTUNNEL_SERVICE_BIN_DIR/cloudflared" "$HOME/payloads" >/dev/null 2>&1; then exit 1; fi
}

test_service_stage_legacy_state_reports_without_writing() {
	stage_fixture
	export CFTUNNEL_SERVICE_GLOBAL_TEMPLATE="$HOME/legacy/cloudflared@.service"
	mkdir -p "${CFTUNNEL_SERVICE_GLOBAL_TEMPLATE%/*}"
	printf 'legacy template\n' > "$CFTUNNEL_SERVICE_GLOBAL_TEMPLATE"
	mkdir -p "$HOME/foreign"
	printf '#!/bin/sh\n' > "$HOME/foreign/cftunnel"
	chmod 755 "$HOME/foreign/cftunnel"
	export PATH="$HOME/foreign:$PATH"
	service_stage_system_unit_files() { printf 'cloudflared@example_web.service enabled\n'; }
	local state
	state="$(service_stage_legacy_state)"
	assert_eq foreign "$(jq -r .cftunnel_link <<< "$state")"
	assert_eq present "$(jq -r .system_template <<< "$state")"
	assert_eq present "$(jq -r .system_units <<< "$state")"
	assert_eq true "$(jq -r .legacy_present <<< "$state")"
	assert_eq 'legacy template' "$(cat "$CFTUNNEL_SERVICE_GLOBAL_TEMPLATE")"
}

test_service_stage_legacy_state_unknown_when_manager_unqueryable() {
	stage_fixture
	export CFTUNNEL_SERVICE_GLOBAL_TEMPLATE="$HOME/legacy/cloudflared@.service"
	service_stage_system_unit_files() { return 1; }
	local state
	state="$(service_stage_legacy_state)"
	assert_eq absent "$(jq -r .system_template <<< "$state")"
	assert_eq unknown "$(jq -r .system_units <<< "$state")"
}

test_service_stage_legacy_state_allows_owned_cftunnel_link_and_zero_unit_files() {
	stage_fixture
	export CFTUNNEL_SERVICE_GLOBAL_TEMPLATE="$HOME/legacy/cloudflared@.service"
	mkdir -p "$CFTUNNEL_SERVICE_BIN_DIR"
	printf '#!/bin/sh\n' > "$CFTUNNEL_SERVICE_BIN_DIR/cftunnel"
	chmod 755 "$CFTUNNEL_SERVICE_BIN_DIR/cftunnel"
	export PATH="$CFTUNNEL_SERVICE_BIN_DIR:$PATH"
	# systemd 255+ exits 1 with "0 unit files listed." when no unit matches the glob.
	service_stage_system_unit_files() {
		printf 'UNIT FILE STATE PRESET\n\n0 unit files listed.\n'
		return 1
	}
	local state
	state="$(service_stage_legacy_state)"
	assert_eq owned "$(jq -r .cftunnel_link <<< "$state")"
	assert_eq absent "$(jq -r .system_template <<< "$state")"
	assert_eq absent "$(jq -r .system_units <<< "$state")"
	assert_eq false "$(jq -r .legacy_present <<< "$state")"
}

test_service_stage_path_state_guides_without_editing() {
	stage_fixture
	local state
	state="$(service_stage_path_state)"
	assert_eq false "$(jq -r .on_path <<< "$state")"
	assert_contains "$(jq -r .guidance <<< "$state")" "add $CFTUNNEL_SERVICE_BIN_DIR to PATH"
	mkdir -p "$CFTUNNEL_SERVICE_BIN_DIR"
	stage_fake_cloudflared "$CFTUNNEL_SERVICE_BIN_DIR/cftunnel"
	export PATH="$CFTUNNEL_SERVICE_BIN_DIR:$PATH"
	state="$(service_stage_path_state)"
	assert_eq true "$(jq -r .on_path <<< "$state")"
	assert_eq owned "$(jq -r .resolution <<< "$state")"
	mkdir -p "$HOME/shadow"
	printf '#!/bin/sh\n' > "$HOME/shadow/cftunnel"
	chmod 755 "$HOME/shadow/cftunnel"
	export PATH="$HOME/shadow:$PATH"
	state="$(service_stage_path_state)"
	assert_eq foreign "$(jq -r .resolution <<< "$state")"
	assert_contains "$(jq -r .guidance <<< "$state")" 'resolves first'
}

test_service_stage_candidate_assembles_and_publishes() {
	stage_fixture
	stage_managed
	local candidate
	candidate="$(stage_candidate link "$STAGE_BIN_HASH")"
	assert_eq source "$(jq -r .install_kind "$candidate")"
	assert_eq "$HOME/checkout" "$(jq -r .active_target "$candidate")"
	assert_eq 0 "$(jq -r '.units | length' "$candidate")"
	local template_hash
	template_hash="$(jq -r --arg p "$CFTUNNEL_SERVICE_TEMPLATE" '.artifacts[] | select(.path == $p) | .value' "$candidate")"
	[[ "$template_hash" =~ ^[a-f0-9]{64}$ ]] || { echo 'bad template hash' >&2; exit 1; }
	service_install_publish "$candidate" "$HOME/payloads"
	assert_eq 600 "$(stat -c %a "$CFTUNNEL_SERVICE_TEMPLATE")"
	assert_eq "$HOME/checkout" "$(readlink "$CFTUNNEL_SERVICE_CURRENT")"
	assert_eq "$CFTUNNEL_SERVICE_CURRENT/run.sh" "$(readlink "$CFTUNNEL_SERVICE_BIN_DIR/cftunnel")"
	assert_eq 755 "$(stat -c %a "$CFTUNNEL_SERVICE_BIN_DIR/cloudflared")"
	assert_eq managed "$(jq -r .dependency.ownership "$(service_install_record_path)")"
	jq -e '(.root_paths | type == "array") and (.root_paths | length > 0)' "$(service_install_record_path)" >/dev/null || { echo "published record must include root_paths for PrivateUsers" >&2; exit 1; }
}

test_service_stage_candidate_no_link_omits_or_preserves_entry_link() {
	stage_fixture
	stage_managed
	local candidate
	candidate="$(stage_candidate no-link "$STAGE_BIN_HASH")"
	assert_eq 0 "$(jq -r --arg p "$CFTUNNEL_SERVICE_BIN_DIR/cftunnel" '[.artifacts[] | select(.path == $p)] | length' "$candidate")"
	service_install_publish "$candidate" "$HOME/payloads"
	[[ ! -e "$CFTUNNEL_SERVICE_BIN_DIR/cftunnel" && ! -L "$CFTUNNEL_SERVICE_BIN_DIR/cftunnel" ]]
	candidate="$(stage_candidate link "$STAGE_BIN_HASH")"
	service_install_publish "$candidate" "$HOME/payloads"
	assert_eq "$CFTUNNEL_SERVICE_CURRENT/run.sh" "$(readlink "$CFTUNNEL_SERVICE_BIN_DIR/cftunnel")"
	# Skipping the link on reinstall must preserve, not drop, the existing entry.
	candidate="$(stage_candidate no-link "$STAGE_BIN_HASH")"
	assert_eq 1 "$(jq -r --arg p "$CFTUNNEL_SERVICE_BIN_DIR/cftunnel" '[.artifacts[] | select(.path == $p)] | length' "$candidate")"
}

test_service_stage_candidate_preserves_units_on_update() {
	stage_fixture
	stage_managed
	local candidate
	candidate="$(stage_candidate link "$STAGE_BIN_HASH")"
	service_install_publish "$candidate" "$HOME/payloads"
	local record yaml uuid=aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa
	record="$(service_install_record_path)"
	yaml="$HOME/.cloudflared/zones/example.com/web.yml"
	mkdir -p "${yaml%/*}"
	printf 'tunnel: %s\ncredentials-file: "%s"\ningress:\n  - service: http_status:404\n' "$uuid" "${yaml%/*}/$uuid.json" > "$yaml"
	jq --arg y "$yaml" '.units = [{manager:"user",unit:"cloudflared@example.com_web.service",config:$y}]' "$record" > "$record.tmp"
	mv "$record.tmp" "$record"
	chmod 600 "$record"
	candidate="$(stage_candidate link "$STAGE_BIN_HASH")"
	assert_eq 1 "$(jq -r '.units | length' "$candidate")"
	assert_eq "$yaml" "$(jq -r '.units[0].config' "$candidate")"
	service_install_publish "$candidate" "$HOME/payloads"
	assert_eq 1 "$(jq -r '.units | length' "$(service_install_record_path)")"
}

test_service_stage_candidate_rejects_managed_to_borrowed_downgrade() {
	stage_fixture
	stage_managed
	local candidate
	candidate="$(stage_candidate link "$STAGE_BIN_HASH")"
	service_install_publish "$candidate" "$HOME/payloads"
	stage_fake_cloudflared "$HOME/borrowed/cloudflared"
	local dep
	dep="$(jq -c .dependency <<< "$(service_stage_dependency_borrowed "$HOME/borrowed/cloudflared" "$HOME/payloads")")"
	candidate="$(service_stage_candidate_path)"
	if service_stage_candidate "$candidate" "$HOME/payloads" source "$HOME/checkout" 0.18.1 0.18.1 "$dep" link '' >/dev/null 2>&1; then exit 1; fi
	assert_eq managed "$(jq -r .dependency.ownership "$(service_install_record_path)")"
	jq -e '(.root_paths | type == "array") and (.root_paths | length > 0)' "$(service_install_record_path)" >/dev/null || { echo "published record must include root_paths for PrivateUsers" >&2; exit 1; }
}

test_service_stage_candidate_rejects_unsafe_inputs() {
	stage_fixture
	stage_managed
	if service_stage_candidate "$HOME/elsewhere.json" "$HOME/payloads" source "$HOME/checkout" 0.18.1 0.18.1 "$STAGE_DEP" link "$STAGE_BIN_HASH" >/dev/null 2>&1; then exit 1; fi
	local candidate
	candidate="$(service_stage_candidate_path)"
	if service_stage_candidate "$candidate" "$HOME/payloads" bogus "$HOME/checkout" 0.18.1 0.18.1 "$STAGE_DEP" link "$STAGE_BIN_HASH" >/dev/null 2>&1; then exit 1; fi
	if service_stage_candidate "$candidate" "$HOME/payloads" release "$HOME/checkout" 0.18.1 0.18.1 "$STAGE_DEP" link "$STAGE_BIN_HASH" >/dev/null 2>&1; then exit 1; fi
	assert_file_not_exists "$HOME/elsewhere.json"
}

test_service_stage_requires_resolved_paths() {
	unset CFTUNNEL_SERVICE_STATE_DIR
	if service_stage_install_directory >/dev/null 2>&1; then exit 1; fi
	if service_stage_candidate_path >/dev/null 2>&1; then exit 1; fi
}
