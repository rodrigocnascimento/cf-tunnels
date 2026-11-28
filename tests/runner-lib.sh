#!/usr/bin/env bash
# tests/runner-lib.sh — Shared helpers for all test files
# =============================================================================

# ── Assert helpers ──

assert_eq() {
	local expected="$1"
	local actual="$2"
	local msg="${3:-}"
	if [[ "$expected" != "$actual" ]]; then
		echo "ASSERT FAIL${msg:+ [$msg]}: expected '$expected', got '$actual'" >&2
		exit 1
	fi
}

assert_ne() {
	local not_expected="$1"
	local actual="$2"
	local msg="${3:-}"
	if [[ "$not_expected" == "$actual" ]]; then
		echo "ASSERT FAIL${msg:+ [$msg]}: expected not '$not_expected', got '$actual'" >&2
		exit 1
	fi
}

assert_contains() {
	local haystack="$1"
	local needle="$2"
	local msg="${3:-}"
	if [[ "$haystack" != *"$needle"* ]]; then
		echo "ASSERT FAIL${msg:+ [$msg]}: string does not contain '$needle'" >&2
		exit 1
	fi
}

assert_not_contains() {
	local haystack="$1"
	local needle="$2"
	local msg="${3:-}"
	if [[ "$haystack" == *"$needle"* ]]; then
		echo "ASSERT FAIL${msg:+ [$msg]}: string unexpectedly contains '$needle'" >&2
		exit 1
	fi
}

assert_file_exists() {
	local path="$1"
	local msg="${2:-}"
	if [[ ! -f "$path" ]]; then
		echo "ASSERT FAIL${msg:+ [$msg]}: file does not exist: $path" >&2
		exit 1
	fi
}

assert_file_not_exists() {
	local path="$1"
	local msg="${2:-}"
	if [[ -f "$path" ]]; then
		echo "ASSERT FAIL${msg:+ [$msg]}: file exists but should not: $path" >&2
		exit 1
	fi
}

assert_dir_exists() {
	local path="$1"
	local msg="${2:-}"
	if [[ ! -d "$path" ]]; then
		echo "ASSERT FAIL${msg:+ [$msg]}: directory does not exist: $path" >&2
		exit 1
	fi
}

assert_dir_not_exists() {
	local path="$1"
	local msg="${2:-}"
	if [[ -d "$path" ]]; then
		echo "ASSERT FAIL${msg:+ [$msg]}: directory exists but should not: $path" >&2
		exit 1
	fi
}

assert_true() {
	local condition="$1"
	local msg="${2:-}"
	if [[ "$condition" != "true" && "$condition" != "0" && -z "$condition" ]]; then
		echo "ASSERT FAIL${msg:+ [$msg]}: expected true, got '$condition'" >&2
		exit 1
	fi
}

# ── Mock helpers ──

setup_mock_home() {
	mkdir -p "$HOME/.cloudflared/zones"
	# Create a fake cert.pem to bypass auth checks
	touch "$HOME/.cloudflared/cert.pem"
	# Override HOME_DIR so run.sh functions use the temp HOME
	HOME_DIR="$HOME"
	BASE_DIR="$HOME/.cloudflared"
	DEFAULT_ZONE_FILE="$HOME/.cloudflared/.default_zone"
}

teardown_mock_home() {
	rm -rf "$HOME/.cloudflared"
}

# Keep function tests independent from command dispatch.
mock_main() {
	# Ensure functions use the temp HOME
	HOME_DIR="$HOME"
	BASE_DIR="$HOME/.cloudflared"
	DEFAULT_ZONE_FILE="$HOME/.cloudflared/.default_zone"
}

# Install denial shims for sudo and alternative elevation tools (ROOT-067).
install_elevation_denial_shims() {
	local dir="$1" log="$2" tool
	mkdir -p "$dir"
	for tool in sudo su doas pkexec run0; do
		cat > "$dir/$tool" <<SH
#!/usr/bin/env bash
printf '%s %s\n' "$tool" "\$*" >> "$log"
echo "DENIAL SHIM: elevation tool '$tool' must never be invoked" >&2
exit 99
SH
		chmod 755 "$dir/$tool"
	done
}

# Install a scope-aware mock systemctl that logs every call and rejects
# non---user invocations unless CFTUNNEL_ALLOW_SYSTEM_READ=1 for read-only
# legacy queries (ROOT-066).
install_scope_aware_systemctl() {
	local dir="$1" log="$2"
	mkdir -p "$dir"
	cat > "$dir/systemctl" <<SH
#!/usr/bin/env bash
printf 'systemctl %s\n' "\$*" >> "$log"
has_user=0
for arg in "\$@"; do
	[[ "\$arg" == "--user" ]] && has_user=1
done
if [[ "\$has_user" -eq 0 ]]; then
	if [[ "\${CFTUNNEL_ALLOW_SYSTEM_READ:-0}" == "1" && ( "\$*" == *"list-unit-files"* || "\$*" == *"show "* ) ]]; then
		printf 'LoadState=not-found\nActiveState=inactive\nUnitFileState=\n'
		exit 0
	fi
	echo "SCOPE VIOLATION: systemctl invoked without --user: \$*" >&2
	exit 98
fi
case "\$*" in
*--property=Version*) printf '257-mock\n' ;;
*show*) printf 'LoadState=loaded\nActiveState=%s\nSubState=running\nUnitFileState=%s\nMainPID=%s\n' "\${MOCK_ACTIVE_STATE:-active}" "\${MOCK_BOOT_STATE:-enabled}" "\${MOCK_MAIN_PID:-1234}" ;;
esac
exit 0
SH
	chmod 755 "$dir/systemctl"
}
