#!/usr/bin/env bash
set -euo pipefail

# Engineering probe only. Run inside an isolated systemd container/VM as its
# regular user; never point it at a production manager or credentials.
[[ "${CFTUNNEL_ISOLATED_PROBE:-}" == 1 ]] || { echo 'isolated probe environment required' >&2; exit 1; }
[[ $EUID -ne 0 ]] || { echo 'run the probe as the fixture user' >&2; exit 1; }
for probe_forbidden in sudo doas pkexec run0 bun node; do
	if command -v "$probe_forbidden" >/dev/null 2>&1; then
		printf 'fixture unexpectedly contains %s\n' "$probe_forbidden" >&2
		exit 1
	fi
done
probe_unit="cftunnel-sandbox-probe-${BASHPID}.service"
probe_marker="cftunnel-private-tmp-${BASHPID}"
probe_cloudflared="${1:-}"
[[ $# -le 1 ]] || { echo 'Usage: probe.sh [isolated cloudflared binary]' >&2; exit 1; }
probe_dir=""
probe_units=("$probe_unit")
probe_hardening=(
	--property=NoNewPrivileges=true --property=PrivateTmp=true --property=PrivateUsers=true
	--property='RestrictAddressFamilies=AF_INET AF_INET6' --property=RestrictRealtime=true
	--property=MemoryMax=256M --property=LimitNOFILE=65536 --property=Restart=on-failure
	--property=StartLimitIntervalSec=30 --property=StartLimitBurst=5
)
cleanup_probe() {
	local result=$?
	local unit
	for unit in "${probe_units[@]}"; do
		if [[ "$result" -ne 0 ]]; then
			systemctl --user --no-ask-password --no-pager status "$unit" >&2 || true
			journalctl --user --no-pager --unit="$unit" >&2 || true
		fi
		systemctl --user --no-ask-password stop "$unit" >/dev/null 2>&1 || true
		systemctl --user --no-ask-password reset-failed "$unit" >/dev/null 2>&1 || true
	done
	[[ -z "$probe_dir" ]] || rm -rf -- "$probe_dir"
}
trap cleanup_probe EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

cat /etc/os-release
systemctl --version | head -n 1
printf 'uid=%s kernel=%s\n' "$EUID" "$(uname -r)"
systemctl --user --no-ask-password show --property=Version --value
if [[ "$(loginctl --no-ask-password show-user "$EUID" --property=Linger --value 2>/dev/null)" != yes ]]; then
	timeout --kill-after=1s 5s loginctl --no-ask-password enable-linger "$EUID"
fi
loginctl --no-ask-password show-user "$EUID" --property=Linger

# Exercise the actual shared boundary against this real user's bus, without
# loading any operational CLI, zone state, Cloudflare account or credentials.
source /opt/cftunnel-service.sh
service_resolve_paths
probe_snapshot="$(service_unit_snapshot cloudflared@probe-missing.service)"
jq -e '.manager == "user" and .status == "not-found"' <<< "$probe_snapshot" >/dev/null
printf 'shared service boundary: owned runtime/bus and missing-unit classification passed\n'

systemd-run --user --no-ask-password --unit="$probe_unit" "${probe_hardening[@]}" \
	/bin/bash -c 'printf "%s\n" "$1"; : > "/tmp/$1"; exec /bin/sleep 60' probe "$probe_marker"

for attempt in {1..20}; do
	probe_pid="$(systemctl --user show "$probe_unit" --property=MainPID --value)"
	if [[ "$probe_pid" =~ ^[1-9][0-9]*$ && -r "/proc/$probe_pid/status" ]]; then break; fi
	sleep 0.1
done
systemctl --user show "$probe_unit" \
	--property=ActiveState,SubState,Result,MainPID,NoNewPrivileges,PrivateTmp,PrivateUsers,RestrictAddressFamilies,RestrictRealtime,MemoryMax,LimitNOFILE,Restart,StartLimitIntervalUSec,StartLimitBurst,ControlGroup
systemctl --user is-active --quiet "$probe_unit"
[[ "$probe_pid" =~ ^[1-9][0-9]*$ ]]
rg_bin="$(command -v grep)"
"$rg_bin" -Eq '^NoNewPrivs:[[:space:]]+1$' "/proc/$probe_pid/status"
"$rg_bin" -Eq '^Max open files[[:space:]]+65536[[:space:]]+65536[[:space:]]' "/proc/$probe_pid/limits"
[[ ! -e "/tmp/$probe_marker" ]]
probe_cgroup="$(systemctl --user show "$probe_unit" --property=ControlGroup --value)"
[[ "$probe_cgroup" == /* && "$probe_cgroup" != *..* ]]
printf 'effective memory.max: '
cat "/sys/fs/cgroup$probe_cgroup/memory.max"
[[ "$(cat "/sys/fs/cgroup$probe_cgroup/memory.max")" == 268435456 ]]
journalctl --user --no-pager --unit="$probe_unit" --output=cat | "$rg_bin" -Fx "$probe_marker"

probe_check_unit="${probe_unit%.service}-behavior.service"
probe_units+=("$probe_check_unit")
systemd-run --user --no-ask-password --wait --pipe --unit="$probe_check_unit" \
	"${probe_hardening[@]}" /usr/bin/python3 /opt/verify-sandbox.py

# Disable swap only in this allocation fixture to make MemoryMax enforcement
# observable as a deterministic cgroup OOM. This is not a new product directive.
probe_oom_unit="${probe_unit%.service}-memory.service"
probe_units+=("$probe_oom_unit")
if systemd-run --user --no-ask-password --wait --pipe --unit="$probe_oom_unit" \
	"${probe_hardening[@]}" --property=MemorySwapMax=0 --property=Restart=no \
	/usr/bin/python3 -c 'payload = bytearray(320 * 1024 * 1024)'; then
	echo 'memory allocation unexpectedly escaped the required limit' >&2
	exit 1
fi
[[ "$(systemctl --user show "$probe_oom_unit" --property=Result --value)" == oom-kill ]]
printf 'MemoryMax enforcement: allocation fixture ended with oom-kill\n'

if [[ -n "$probe_cloudflared" ]]; then
	[[ -x "$probe_cloudflared" && "$probe_cloudflared" == /opt/cloudflared ]] || exit 1
	probe_binary_unit="${probe_unit%.service}-binary.service"
	probe_ingress_unit="${probe_unit%.service}-ingress.service"
	probe_units+=("$probe_binary_unit" "$probe_ingress_unit")
	systemd-run --user --no-ask-password --wait --pipe --unit="$probe_binary_unit" \
		"${probe_hardening[@]}" "$probe_cloudflared" --version
	probe_dir="$(mktemp -d "$HOME/cftunnel-probe.XXXXXX")"
	cat > "$probe_dir/fixture.yml" <<'YAML'
tunnel: aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa
ingress:
  - hostname: "sample.example.com"
    service: "http://127.0.0.1:8080"
  - service: http_status:404
YAML
	chmod 600 "$probe_dir/fixture.yml"
	systemd-run --user --no-ask-password --wait --pipe --unit="$probe_ingress_unit" \
		"${probe_hardening[@]}" "$probe_cloudflared" tunnel --config "$probe_dir/fixture.yml" ingress validate
fi
bash /opt/launcher-probe.sh

printf 'isolated user-manager sandbox probe passed; connector lifecycle, VM boot/logout and ARM64 remain separate gates\n'
