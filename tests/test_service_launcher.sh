#!/usr/bin/env bash
set -euo pipefail
umask 077
source "$PROJECT_DIR/tests/test_service.sh"
source "$PROJECT_DIR/lib/service-launcher.sh"

launcher_fixture() {
	service_test_context
	local root="$HOME/source" yaml uuid=aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa template_hash dependency_hash
	mkdir -p "$root/lib" "$root/libexec" "$CFTUNNEL_SERVICE_STATE_DIR/install" "$CFTUNNEL_SERVICE_DATA_DIR" "$CFTUNNEL_SERVICE_CONFIG_DIR" "$CFTUNNEL_SERVICE_BIN_DIR" "$HOME/.cloudflared/zones/example.com"
	cp "$PROJECT_DIR"/lib/{common,zone,service,service-install,service-launcher}.sh "$root/lib/"
	cp "$PROJECT_DIR/libexec/run-tunnel.sh" "$root/libexec/"
	printf '0.18.1\n' > "$root/VERSION"
	ln -s "$root" "$CFTUNNEL_SERVICE_CURRENT"
	service_user_template > "$CFTUNNEL_SERVICE_TEMPLATE"
	yaml="$HOME/.cloudflared/zones/example.com/web.yml"
	printf 'tunnel: %s\ncredentials-file: "%s"\ningress:\n  - service: http_status:404\n' "$uuid" "${yaml%/*}/$uuid.json" > "$yaml"
	jq -n --arg uuid "$uuid" '{AccountTag:"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",TunnelID:$uuid,TunnelSecret:"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA="}' > "${yaml%/*}/$uuid.json"
	cat > "$CFTUNNEL_SERVICE_BIN_DIR/cloudflared" <<'BIN'
#!/bin/bash
set -euo pipefail
printf '%s\n' "$@" > "$HOME/connector-args"
/usr/bin/env > "$HOME/connector-env"
flock --exclusive --nonblock "$HOME/.local/state/cftunnel/install/lock" /bin/true
BIN
	chmod 755 "$CFTUNNEL_SERVICE_BIN_DIR/cloudflared"
	template_hash="$(sha256sum "$CFTUNNEL_SERVICE_TEMPLATE")"; template_hash="${template_hash%% *}"
	dependency_hash="$(sha256sum "$CFTUNNEL_SERVICE_BIN_DIR/cloudflared")"; dependency_hash="${dependency_hash%% *}"
	jq -n --argjson uid "$EUID" --arg root "$root" --arg template "$CFTUNNEL_SERVICE_TEMPLATE" --arg current "$CFTUNNEL_SERVICE_CURRENT" --arg dependency "$CFTUNNEL_SERVICE_BIN_DIR/cloudflared" --arg template_hash "$template_hash" --arg dependency_hash "$dependency_hash" --arg yaml "$yaml" '
	{schema_version:1,uid:$uid,install_kind:"source",active_target:$root,application_version:"0.18.1",runtime_version:"0.18.1",template:$template,dependency:{path:$dependency,ownership:"managed"},artifacts:[{path:$template,kind:"file",value:$template_hash},{path:$current,kind:"symlink",value:$root},{path:$dependency,kind:"file",value:$dependency_hash}],units:[{manager:"user",unit:"cloudflared@example.com_web.service",config:$yaml}]}' > "$(service_install_record_path)"
	: > "$CFTUNNEL_SERVICE_STATE_DIR/install/lock"
}

launcher_assert_blocked() {
	if (service_launcher_run example.com_web "$HOME/source") > "$HOME/result" 2>&1; then exit 1; fi
	assert_file_not_exists "$HOME/connector-args"
}

test_service_launcher_exec_uses_recorded_binary_uuid_and_clean_environment() {
	launcher_fixture
	export TUNNEL_TOKEN=sample-secret TUNNEL_CRED_CONTENTS=sample-override HTTPS_PROXY=sample-proxy
	printf 'invalid expired sample cert\n' > "$HOME/.cloudflared/cert.pem"
	printf 'unrelated.example.net\n' > "$HOME/.cloudflared/.default_zone"
	(service_launcher_run example.com_web "$HOME/source") || exit 1
	assert_eq "$(printf '%s\n' tunnel --no-autoupdate --config "$HOME/.cloudflared/zones/example.com/web.yml" run --credentials-file "$HOME/.cloudflared/zones/example.com/aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa.json" --credentials-contents '' --token '' --token-file '' aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa)" "$(cat "$HOME/connector-args")"
	assert_not_contains "$(cat "$HOME/connector-env")" sample-secret
	assert_not_contains "$(cat "$HOME/connector-env")" sample-override
	assert_not_contains "$(cat "$HOME/connector-env")" sample-proxy
	assert_eq 'invalid expired sample cert' "$(cat "$HOME/.cloudflared/cert.pem")"
	assert_dir_not_exists "$HOME/.cloudflared/zones/example.com/.credential-transaction"
}

test_service_launcher_invalid_instance_has_no_identity_discovery() {
	getent() { touch "$HOME/discovery"; return 1; }
	if service_launcher_run ../unsafe "$HOME/source" >/dev/null 2>&1; then exit 1; fi
	assert_file_not_exists "$HOME/discovery"
}

test_service_launcher_invalid_uuid_or_duplicate_headers_never_executes() {
	launcher_fixture
	local yaml="$HOME/.cloudflared/zones/example.com/web.yml"
	printf 'tunnel: ../../secret\n' >> "$yaml"
	launcher_assert_blocked
	assert_not_contains "$(cat "$HOME/result")" AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=
}

test_service_launcher_credential_uuid_mismatch_is_private_failure() {
	launcher_fixture
	local path="$HOME/.cloudflared/zones/example.com/aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa.json" data
	data="$(jq '.TunnelID="bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb"' "$path")"
	printf '%s\n' "$data" > "$path"
	launcher_assert_blocked
	assert_not_contains "$(cat "$HOME/result")" AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=
	assert_not_contains "$(cat "$HOME/result")" aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
}

test_service_launcher_credential_permissions_symlink_and_cross_zone_rejected() {
	launcher_fixture
	local path="$HOME/.cloudflared/zones/example.com/aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa.json"
	chmod 644 "$path"
	launcher_assert_blocked
	chmod 600 "$path"
	mv "$path" "$path.saved"
	ln -s "$path.saved" "$path"
	launcher_assert_blocked
}

test_service_launcher_cross_zone_credential_path_rejected() {
	launcher_fixture
	local yaml="$HOME/.cloudflared/zones/example.com/web.yml"
	printf 'tunnel: aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa\ncredentials-file: %s\n' "$HOME/.cloudflared/zones/other.com/aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa.json" > "$yaml"
	launcher_assert_blocked
}

test_service_launcher_changed_dependency_and_template_rejected() {
	launcher_fixture
	printf '# changed\n' >> "$CFTUNNEL_SERVICE_BIN_DIR/cloudflared"
	launcher_assert_blocked
}

test_service_launcher_template_drift_and_inactive_root_rejected() {
	launcher_fixture
	if service_launcher_prepare example.com_web "$HOME/other" >/dev/null 2>&1; then exit 1; fi
	printf '# changed\n' >> "$CFTUNNEL_SERVICE_TEMPLATE"
	launcher_assert_blocked
}

test_service_launcher_pending_transaction_rejected() {
	launcher_fixture
	mkdir "$CFTUNNEL_SERVICE_STATE_DIR/install/transaction"
	launcher_assert_blocked
}

test_service_launcher_pointer_drift_is_not_followed() {
	launcher_fixture
	unlink "$CFTUNNEL_SERVICE_CURRENT"
	ln -s "$HOME/other" "$CFTUNNEL_SERVICE_CURRENT"
	launcher_assert_blocked
}

test_service_launcher_unowned_instance_rejected() {
	launcher_fixture
	if (service_launcher_run example.com_other "$HOME/source") >/dev/null 2>&1; then exit 1; fi
	assert_file_not_exists "$HOME/connector-args"
}

test_service_launcher_flat_fallback_preserves_exact_identity() {
	launcher_fixture
	local yaml="$HOME/.cloudflared/example.com_web.yml" record data
	mv "$HOME/.cloudflared/zones/example.com/web.yml" "$yaml"
	record="$(service_install_record_path)"
	data="$(jq --arg yaml "$yaml" '.units[0].config=$yaml' "$record")"
	printf '%s\n' "$data" > "$record"
	(service_launcher_run example.com_web "$HOME/source") || exit 1
	assert_contains "$(cat "$HOME/connector-args")" "$yaml"
	# A new zoned primary supersedes the historical file; the record must agree.
	cp "$yaml" "$HOME/.cloudflared/zones/example.com/web.yml"
	if service_launcher_prepare example.com_web "$HOME/source" >/dev/null 2>&1; then exit 1; fi
}

test_service_launcher_unzoned_root_config_is_supported() {
	launcher_fixture
	local yaml="$HOME/.cloudflared/web.yml" creds="$HOME/.cloudflared/aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa.json" record data
	mv "$HOME/.cloudflared/zones/example.com/web.yml" "$yaml"
	mv "$HOME/.cloudflared/zones/example.com/aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa.json" "$creds"
	printf 'tunnel: aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa\ncredentials-file: %s\n' "$creds" > "$yaml"
	record="$(service_install_record_path)"
	data="$(jq --arg yaml "$yaml" '.units[0]={manager:"user",unit:"cloudflared@web.service",config:$yaml}' "$record")"
	printf '%s\n' "$data" > "$record"
	(service_launcher_run web "$HOME/source") || exit 1
	assert_contains "$(cat "$HOME/connector-args")" "$yaml"
}

test_service_launcher_version_mismatch_rejected() {
	launcher_fixture
	printf '0.18.2\n' > "$HOME/source/VERSION"
	launcher_assert_blocked
}

test_service_launcher_lock_contention_blocks_exec() {
	launcher_fixture
	local holder
	flock --exclusive "$CFTUNNEL_SERVICE_STATE_DIR/install/lock" /bin/bash -c 'touch "$HOME/ready"; while [[ ! -f "$HOME/release" ]]; do sleep 0.05; done' &
	holder=$!
	local i
	for i in {1..100}; do [[ ! -f "$HOME/ready" ]] || break; sleep 0.05; done
	[[ -f "$HOME/ready" ]] || { kill "$holder"; wait "$holder" || true; exit 1; }
	launcher_assert_blocked
	touch "$HOME/release"
	wait "$holder"
}

test_service_template_retains_hardening_and_safe_arguments() {
	service_test_context
	local template; template="$(service_user_template)"
	local directive
	for directive in NoNewPrivileges=true PrivateTmp=true PrivateUsers=true 'RestrictAddressFamilies=AF_INET AF_INET6' RestrictRealtime=true MemoryMax=256M LimitNOFILE=65536 Restart=on-failure StartLimitIntervalSec=30 StartLimitBurst=5 WantedBy=default.target; do assert_contains "$template" "$directive"; done
	assert_not_contains "$template" 'User='
	assert_not_contains "$template" 'Group='
	assert_not_contains "$template" 'network-online.target'
	assert_contains "$template" 'ExecStart=:/bin/bash '
	assert_contains "$template" ' "%i"'
	assert_contains "$template" RestartPreventExitStatus=78
	assert_eq '"/sample %% $NAME \\\\ \"á\""' "$(service_systemd_quote '/sample % $NAME \\ "á"')"
	if service_systemd_quote $'/unsafe\nvalue' >/dev/null 2>&1; then exit 1; fi
}


test_service_launcher_custom_secret_and_malformed_credentials() {
	launcher_fixture
	local path="$HOME/.cloudflared/zones/example.com/aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa.json" data secret
	secret="$(head -c 64 /dev/zero | base64 -w0)"
	data="$(jq --arg secret "$secret" '.TunnelSecret=$secret' "$path")"
	printf '%s\n' "$data" > "$path"
	service_launcher_prepare example.com_web "$HOME/source" || exit 1
	for secret in 'AAAA' '!!!invalid!!!'; do
		data="$(jq --arg secret "$secret" '.TunnelSecret=$secret' "$path")"
		printf '%s\n' "$data" > "$path"
		launcher_assert_blocked
		assert_not_contains "$(cat "$HOME/result")" "$secret"
	done
}

test_service_launcher_root_metadata_snapshot_and_drift() {
	launcher_fixture
	local roots record data changed
	roots="$(service_root_paths_snapshot "$HOME/source" "$CFTUNNEL_SERVICE_STATE_DIR" /usr/bin/bash)"
	service_root_paths_validate "$roots" || exit 1
	jq -e 'length > 0 and any(.[]; .path == "/usr/bin/bash")' <<< "$roots" >/dev/null
	record="$(service_install_record_path)"
	data="$(jq --argjson roots "$roots" '.root_paths=$roots' "$record")"
	printf '%s\n' "$data" > "$record"
	service_install_record_validate "$record" || exit 1
	changed="$(jq '.[0].inode="0"' <<< "$roots")"
	if service_root_paths_validate "$changed" >/dev/null 2>&1; then exit 1; fi
	data="$(jq --argjson roots "$changed" '.root_paths=$roots' "$record")"
	printf '%s\n' "$data" > "$record"
	launcher_assert_blocked
}

test_service_launcher_namespace_cache_cannot_authorize_foreign_paths_outside_namespace() {
	launcher_fixture
	local roots
	roots="$(service_root_paths_snapshot "$HOME/source")"
	export CFTUNNEL_NAMESPACE_ROOT_PATHS="$roots"
	if service_namespace_root_matches /tmp 65534 1777; then exit 1; fi
	service_launcher_namespace_context
	[[ -z "${CFTUNNEL_NAMESPACE_ROOT_PATHS:-}" ]]
	(service_launcher_run example.com_web "$HOME/source") || exit 1
}

test_service_launcher_accepts_readonly_400_tunnel_credential() {
	launcher_fixture
	local path="$HOME/.cloudflared/zones/example.com/aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa.json"
	chmod 400 "$path"
	service_launcher_prepare example.com_web "$HOME/source" || exit 1
	chmod 440 "$path"
	launcher_assert_blocked
	chmod 600 "$path"
}
