#!/usr/bin/env bash
set -euo pipefail

# install.sh detects the installation kind from the target path so source and
# release installs share one ownership model. Unknown options must fail closed.
test_installer_detects_release_and_source_kinds() {
	CFTUNNEL_INSTALLER_LIBRARY_ONLY=true source "$PROJECT_DIR/install.sh"
	CFTUNNEL_SERVICE_DATA_DIR="/home/fixture/.local/share/cftunnel"
	assert_eq release "$(install_detect_kind "$CFTUNNEL_SERVICE_DATA_DIR/releases/0.18.1-abcdef012345")"
	assert_eq source "$(install_detect_kind "$CFTUNNEL_SERVICE_DATA_DIR/releases/nested/0.18.1")"
	assert_eq source "$(install_detect_kind "$HOME/checkout")"
}

test_installer_parses_documented_options_and_rejects_unknown() {
	CFTUNNEL_INSTALLER_LIBRARY_ONLY=true source "$PROJECT_DIR/install.sh"
	local rc=0
	(parse_args --bogus) >/dev/null 2>&1 || rc=$?
	assert_ne 0 "$rc" "unknown options must be rejected"
	rc=0
	(parse_args --skip-cloudflared --skip-symlink --force) >/dev/null 2>&1 || rc=$?
	assert_eq 0 "$rc" "documented options must parse"
}

test_check_dns_tools_warns_when_dig_and_host_are_missing() {
	local output rc=0
	output="$(
		exec 2>&1
		CFTUNNEL_INSTALLER_LIBRARY_ONLY=true source "$PROJECT_DIR/install.sh"
		PATH="/nonexistent-bin"
		check_dns_tools
	)" || rc=$?
	assert_eq 0 "$rc" "the DNS tool hint must not fail the installation"
	assert_contains "$output" "dig/host not found" "missing DNS tooling is reported"
	assert_contains "$output" "Install the '" "a package suggestion is printed"
}
