#!/usr/bin/env bash
set -euo pipefail
umask 077

# tests/test_ssh_diagnose.sh — Zero-sudo & redaction regressions for cf-ssh-diagnose.zsh
# Covers CFTUNNEL-020 Phase G (ROOT-051–053) and denial-fixture check (ROOT-067).

test_ssh_diagnose_has_zero_sudo_and_redacts_private_dump() {
	if ! command -v zsh >/dev/null 2>&1; then
		echo "zsh not installed; skipping cf-ssh-diagnose.zsh execution test"
		return 0
	fi
	zsh -n "$PROJECT_DIR/cf-ssh-diagnose.zsh"

	local fake_bin="$HOME/fake-bin" sudo_log="$HOME/sudo.log"
	mkdir -p "$fake_bin" "$HOME/.cloudflared/zones/example.com"
	local cfg="$HOME/.cloudflared/zones/example.com/ssh-tunnel.yml"
	printf '%s\n' \
		'tunnel: 12345678-1234-1234-1234-123456789012' \
		"credentials-file: $HOME/.cloudflared/zones/example.com/12345678-1234-1234-1234-123456789012.json" \
		'ingress:' \
		'  - hostname: "ssh.example.com"' \
		'    service: "ssh://localhost:2222"' \
		'  - service: http_status:404' > "$cfg"
	chmod 600 "$cfg"

	# Denial shims for sudo/su/doas/pkexec/run0
	local tool
	for tool in sudo su doas pkexec run0; do
		cat > "$fake_bin/$tool" <<'SH'
#!/usr/bin/env bash
printf '%s %s\n' "$0" "$*" >> "$CFTUNNEL_DENIAL_LOG"
exit 99
SH
		chmod 755 "$fake_bin/$tool"
	done

	cat > "$fake_bin/systemctl" <<'SH'
#!/usr/bin/env bash
if [[ "$*" != *"--user"* ]]; then
	echo "ERROR: non-user systemctl invoked" >&2
	exit 99
fi
case "$*" in
*--property=Version*) printf '257\n'; exit 0 ;;
*--property=ActiveState*) printf 'active\n'; exit 0 ;;
*--property=Id*) printf 'Id=cloudflared@example.com_ssh-tunnel.service\nActiveState=active\n'; exit 0 ;;
esac
exit 0
SH
	cat > "$fake_bin/sshd" <<'SH'
#!/usr/bin/env bash
exit 1
SH
	cat > "$fake_bin/ss" <<'SH'
#!/usr/bin/env bash
printf 'LISTEN 0 128 0.0.0.0:2222 0.0.0.0:*\n'
SH
	cat > "$fake_bin/pgrep" <<'SH'
#!/usr/bin/env bash
printf '1234\n'
SH
	cat > "$fake_bin/cloudflared" <<'SH'
#!/usr/bin/env bash
case "${1:-}" in
--version) printf 'cloudflared version 2026.9.3\n' ;;
tunnel) exit 0 ;;
esac
SH
	cat > "$fake_bin/dig" <<'SH'
#!/usr/bin/env bash
if [[ "$*" == *"CNAME"* ]]; then printf '12345678-1234-1234-1234-123456789012.cfargotunnel.com.\n'; fi
SH
	cat > "$fake_bin/ssh" <<'SH'
#!/usr/bin/env bash
exit 0
SH
	cat > "$fake_bin/nc" <<'SH'
#!/usr/bin/env bash
exit 0
SH
	chmod 755 "$fake_bin"/*

	local out rc=0
	out="$(PATH="$fake_bin:$PATH" TMPDIR="$HOME" CFTUNNEL_DENIAL_LOG="$sudo_log" \
		zsh "$PROJECT_DIR/cf-ssh-diagnose.zsh" --zone example.com --tunnel ssh-tunnel --host ssh.example.com --expected-port 2222 --dump 2>&1)" || rc=$?

	assert_eq 0 "$rc" "diagnostic should pass with mocked user unit and expected port: $out"
	assert_file_not_exists "$sudo_log" "diagnostic must never invoke sudo or elevation tools"
	assert_contains "$out" "User unit active: cloudflared@example.com_ssh-tunnel.service"
	assert_contains "$out" "ssh.example.com → ssh://localhost:2222"

	local dump_file
	dump_file="$(find "$HOME" -maxdepth 1 -name 'cf_ssh_diag_*.log' | head -n1)"
	assert_file_exists "$dump_file" "private dump created"
	assert_eq 600 "$(stat -c %a "$dump_file")" "dump file must be mode 600"
	assert_not_contains "$(cat "$dump_file")" "12345678-1234-1234-1234-123456789012.json" "credential path must not leak in dump"
}

test_ssh_diagnose_reports_skipped_sshd_t_without_sudo_when_port_omitted() {
	if ! command -v zsh >/dev/null 2>&1; then return 0; fi
	local fake_bin="$HOME/fake-bin" sudo_log="$HOME/sudo.log"
	mkdir -p "$fake_bin"
	cat > "$fake_bin/sudo" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$CFTUNNEL_DENIAL_LOG"
exit 99
SH
	cat > "$fake_bin/sshd" <<'SH'
#!/usr/bin/env bash
exit 1
SH
	cat > "$fake_bin/systemctl" <<'SH'
#!/usr/bin/env bash
exit 1
SH
	cat > "$fake_bin/ss" <<'SH'
#!/usr/bin/env bash
printf 'LISTEN 0 128 0.0.0.0:22 0.0.0.0:*\n'
SH
	cat > "$fake_bin/pgrep" <<'SH'
#!/usr/bin/env bash
printf '4321\n'
SH
	cat > "$fake_bin/cloudflared" <<'SH'
#!/usr/bin/env bash
printf 'cloudflared version 2026.9.3\n'
SH
	cat > "$fake_bin/ssh" <<'SH'
#!/usr/bin/env bash
exit 0
SH
	chmod 755 "$fake_bin"/*

	local out rc=0
	out="$(PATH="$fake_bin:$PATH" CFTUNNEL_DENIAL_LOG="$sudo_log" \
		zsh "$PROJECT_DIR/cf-ssh-diagnose.zsh" 2>&1)" || rc=$?
	assert_eq 0 "$rc" "fallback process + default port check should succeed: $out"
	assert_file_not_exists "$sudo_log" "must never invoke sudo for sshd -T"
	assert_contains "$out" "[SKIP] Privileged sshd -T check unreadable without root"
}
