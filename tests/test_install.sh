#!/usr/bin/env bash
set -euo pipefail
umask 077

source "$PROJECT_DIR/tests/test_service.sh"

# install.sh is a user-scoped installer; source it in library mode so the
# test can drive main() directly against an isolated HOME.
CFTUNNEL_INSTALLER_LIBRARY_ONLY=true source "$PROJECT_DIR/install.sh"

# ── Fixtures ──

install_fixture_runtime() {
	local target="$1" version="$2" arch runtime manifest hash
	case "$(uname -m)" in
	x86_64 | amd64) arch=x64 ;;
	aarch64 | arm64) arch=arm64 ;;
	*) echo "unsupported test architecture" >&2; exit 1 ;;
	esac
	runtime="$target/packages/tui/dist/cftunnel-runtime"
	printf '#!/bin/sh\necho runtime\n' > "$runtime"
	chmod 755 "$runtime"
	hash="$(sha256sum "$runtime" | awk '{print $1}')"
	manifest="$runtime.manifest.json"
	jq -cn --arg version "$version" --arg arch "$arch" --arg target "bun-linux-$arch" --arg hash "$hash" \
		'{schema_version:1,tui_version:$version,platform:"linux",target:$target,arch:$arch,cftunnel_contract_schema:1,sha256:$hash}' > "$manifest"
}

install_fixture_target() {
	local target="$1" version="$2"
	mkdir -p "$target/libexec" "$target/packages/tui/dist"
	printf '#!/bin/sh\n' > "$target/run.sh"
	printf '#!/bin/sh\n' > "$target/libexec/run-tunnel.sh"
	chmod 755 "$target/run.sh" "$target/libexec/run-tunnel.sh"
	printf '%s\n' "$version" > "$target/VERSION"
	install_fixture_runtime "$target" "$version"
}

install_fake_cloudflared() {
	local path="${1:-}"
	mkdir -p "${path%/*}"
	cat > "$path" <<'BIN'
#!/bin/sh
if [ "${1:-}" = "--version" ]; then
	echo "cloudflared version 2026.1.1 (install test)"
	exit 0
fi
exit 1
BIN
	chmod 755 "$path"
}

# Drive the installer against an isolated HOME with the boundary seams stubbed.
install_harness() {
	service_test_context
	unset RUN_USER
	# A real cloudflared lives in /usr/local/bin on the test host; drop it from
	# PATH so the managed path exercises the (stubbed) download instead.
	PATH="/usr/bin:/bin"
	export PATH
	install_download_cloudflared() { install_fake_cloudflared "$1"; }
	install_reload_user_manager() { :; }
	install_run_hardening_probe() { :; }
	service_manager_state() { printf 'available\n'; }
	service_linger_enable() { return 0; }
	service_stage_legacy_state() {
		jq -cn '{cftunnel_link:"absent",system_template:"absent",system_units:"absent",system_template_path:"/etc/systemd/system/cloudflared@.service",legacy_present:false}'
	}
}

# Run main() in a nested subshell so an expected failure does not abort the run.
install_main() {
	local target="$1"; shift
	(
		SCRIPT_DIR="$target"
		main "$@"
	)
}

install_record() {
	jq -c . "$(service_install_record_path)"
}

# ── Tests ──

test_install_source_installation_publishes_user_artifacts() {
	install_harness
	local target="$HOME/checkout"
	install_fixture_target "$target" 0.18.1
	install_main "$target" --force

	local record dependency template_hash
	record="$(install_record)"
	assert_eq source "$(jq -r .install_kind <<< "$record")"
	assert_eq "$target" "$(jq -r .active_target <<< "$record")"
	assert_eq 0.18.1 "$(jq -r .application_version <<< "$record")"
	assert_eq managed "$(jq -r .dependency.ownership <<< "$record")"
	assert_eq "$CFTUNNEL_SERVICE_BIN_DIR/cloudflared" "$(jq -r .dependency.path <<< "$record")"

	assert_file_exists "$CFTUNNEL_SERVICE_TEMPLATE"
	assert_eq 600 "$(stat -c %a "$CFTUNNEL_SERVICE_TEMPLATE")"
	assert_eq "$target" "$(readlink "$CFTUNNEL_SERVICE_CURRENT")"
	assert_eq "$CFTUNNEL_SERVICE_CURRENT/run.sh" "$(readlink "$CFTUNNEL_SERVICE_BIN_DIR/cftunnel")"
	assert_eq 755 "$(stat -c %a "$CFTUNNEL_SERVICE_BIN_DIR/cloudflared")"
	assert_file_exists "$CFTUNNEL_SERVICE_BIN_DIR/cloudflared"

	template_hash="$(jq -r --arg p "$CFTUNNEL_SERVICE_TEMPLATE" '.artifacts[] | select(.path == $p) | .value' <<< "$record")"
	[[ "$template_hash" =~ ^[a-f0-9]{64}$ ]] || { echo "template artifact is not hashed" >&2; exit 1; }
}

test_install_release_kind_target_is_constrained() {
	install_harness
	local target="$CFTUNNEL_SERVICE_DATA_DIR/releases/0.18.1-abc123abc123"
	install_fixture_target "$target" 0.18.1
	install_main "$target" --force
	assert_eq release "$(jq -r .install_kind "$(service_install_record_path)")"
	assert_eq "$target" "$(readlink "$CFTUNNEL_SERVICE_CURRENT")"
}

test_install_skip_symlink_preserves_existing_entry_link() {
	install_harness
	local target="$HOME/checkout"
	install_fixture_target "$target" 0.18.1
	install_main "$target" --force
	assert_eq "$CFTUNNEL_SERVICE_CURRENT/run.sh" "$(readlink "$CFTUNNEL_SERVICE_BIN_DIR/cftunnel")"
	install_main "$target" --skip-symlink
	assert_eq "$CFTUNNEL_SERVICE_CURRENT/run.sh" "$(readlink "$CFTUNNEL_SERVICE_BIN_DIR/cftunnel")"
}

test_install_skip_cloudflared_refuses_managed_downgrade() {
	install_harness
	local target="$HOME/checkout"
	install_fixture_target "$target" 0.18.1
	install_main "$target" --force
	assert_eq managed "$(jq -r .dependency.ownership "$(service_install_record_path)")"
	install_fake_cloudflared "$HOME/borrowed/cloudflared"
	PATH="$HOME/borrowed:$PATH"
	export PATH
	if install_main "$target" --skip-cloudflared >/dev/null 2>&1; then
		echo "managed to borrowed downgrade was accepted" >&2
		exit 1
	fi
	assert_eq managed "$(jq -r .dependency.ownership "$(service_install_record_path)")"
}

test_install_skip_cloudflared_borrows_explicit_binary() {
	install_harness
	local target="$HOME/checkout"
	install_fixture_target "$target" 0.18.1
	install_fake_cloudflared "$HOME/borrowed/cloudflared"
	PATH="$HOME/borrowed:$PATH"
	export PATH
	install_main "$target" --skip-cloudflared
	assert_eq borrowed "$(jq -r .dependency.ownership "$(service_install_record_path)")"
	assert_file_not_exists "$CFTUNNEL_SERVICE_BIN_DIR/cloudflared"
}

test_install_refuses_legacy_global_installation() {
	install_harness
	service_stage_legacy_state() {
		jq -cn '{cftunnel_link:"foreign",system_template:"present",system_units:"present",system_template_path:"/etc/systemd/system/cloudflared@.service",legacy_present:true}'
	}
	local target="$HOME/checkout"
	install_fixture_target "$target" 0.18.1
	if install_main "$target" --force >/dev/null 2>&1; then
		echo "installer proceeded despite a legacy global installation" >&2
		exit 1
	fi
	assert_file_not_exists "$CFTUNNEL_SERVICE_TEMPLATE"
	assert_file_not_exists "$(service_install_record_path)"
}

test_install_refuses_without_user_manager() {
	install_harness
	service_manager_state() { printf 'unavailable\n'; }
	local target="$HOME/checkout"
	install_fixture_target "$target" 0.18.1
	if install_main "$target" --force >/dev/null 2>&1; then
		echo "installer proceeded without a user systemd manager" >&2
		exit 1
	fi
	assert_file_not_exists "$(service_install_record_path)"
}

test_install_requires_linger_prerequisite() {
	install_harness
	service_linger_enable() { return 1; }
	local target="$HOME/checkout"
	install_fixture_target "$target" 0.18.1
	if install_main "$target" --force >/dev/null 2>&1; then
		echo "installer proceeded without lingering" >&2
		exit 1
	fi
	assert_file_not_exists "$(service_install_record_path)"
}

test_install_force_backs_up_conflicting_user_artifact() {
	install_harness
	local target="$HOME/checkout"
	install_fixture_target "$target" 0.18.1
	mkdir -p "$CFTUNNEL_SERVICE_BIN_DIR"
	printf 'foreign cftunnel\n' > "$CFTUNNEL_SERVICE_BIN_DIR/cftunnel"
	chmod 755 "$CFTUNNEL_SERVICE_BIN_DIR/cftunnel"
	if install_main "$target" >/dev/null 2>&1; then
		echo "installer replaced a conflict without --force" >&2
		exit 1
	fi
	install_main "$target" --force
	assert_eq "$CFTUNNEL_SERVICE_CURRENT/run.sh" "$(readlink "$CFTUNNEL_SERVICE_BIN_DIR/cftunnel")"
	local backup
	backup="$(find "$(service_stage_install_directory)/replaced" -name '*cftunnel' -type f | head -n1)"
	assert_file_exists "$backup"
	assert_eq 'foreign cftunnel' "$(cat "$backup")"
}

test_install_rejects_missing_runtime() {
	install_harness
	local target="$HOME/checkout"
	install_fixture_target "$target" 0.18.1
	rm -f "$target/packages/tui/dist/cftunnel-runtime" "$target/packages/tui/dist/cftunnel-runtime.manifest.json"
	if install_main "$target" >/dev/null 2>&1; then
		echo "installer accepted a checkout without a verified runtime" >&2
		exit 1
	fi
	assert_file_not_exists "$(service_install_record_path)"
}

test_install_download_rejects_partial_file() {
	install_harness
	local rc=0
	(
		exec 2>&1
		# Re-source to restore the real downloader over the harness stub.
		CFTUNNEL_INSTALLER_LIBRARY_ONLY=true source "$PROJECT_DIR/install.sh"
		curl() {
			while [[ $# -gt 0 ]]; do
				if [[ "$1" == -o ]]; then printf 'partial download\n' > "$2"; return 1; fi
				shift
			done
			return 1
		}
		sleep() { :; }
		install_download_cloudflared "$HOME/partial"
	) > "$HOME/download.log" 2>&1 || rc=$?
	assert_ne 0 "$rc" "a failed download must fail even with a partial file"
	assert_contains "$(cat "$HOME/download.log")" "failed to download cloudflared after 5 attempts"
	assert_file_not_exists "$HOME/partial"
}

test_install_standalone_sources_zone_and_common_for_existing_units() {
	local out
	out="$(env -i PATH="/usr/bin:/bin" HOME="$HOME" bash -c '
		set -euo pipefail
		CFTUNNEL_INSTALLER_LIBRARY_ONLY=true source "$1/install.sh"
		service_unit_for example.com web
	' _ "$PROJECT_DIR")"
	assert_eq "cloudflared@example.com_web.service" "$out"
}

test_install_runs_hardening_probe_after_publication() {
	install_harness
	local probe_log="$HOME/probe.log"
	install_run_hardening_probe() { printf 'probe-ran\n' >> "$probe_log"; }
	local target="$HOME/checkout"
	install_fixture_target "$target" 0.22.0
	install_main "$target"
	assert_file_exists "$probe_log" "installer must invoke the effective hardening probe"
	assert_contains "$(cat "$probe_log")" "probe-ran"
}
