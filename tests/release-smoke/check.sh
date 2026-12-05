#!/usr/bin/env bash
set -euo pipefail

[[ $EUID -ne 0 ]] || { echo "run the release check as the container's regular user" >&2; exit 1; }
for forbidden in sudo doas pkexec run0 bun node; do
	if command -v "$forbidden" >/dev/null 2>&1; then
		echo "the release smoke environment must not contain $forbidden" >&2
		exit 1
	fi
done

# The container fixture prepared lingering and the user manager before entering
# this account. Verify the user manager is reachable with zero privilege escalation.
export XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
export DBUS_SESSION_BUS_ADDRESS="${DBUS_SESSION_BUS_ADDRESS:-unix:path=$XDG_RUNTIME_DIR/bus}"
systemctl --user show --property=Version --value >/dev/null

task_installer="$(mktemp)"
task_transcript="$(mktemp)"
trap 'rm -f -- "$task_installer" "$task_transcript"' EXIT
if [[ -d /opt/cftunnel-candidate ]]; then
	# Exercise the candidate bootstrap and archive unchanged. Only its release
	# download transport is replaced with the mounted, checksumed public bundle.
	bash -c '
		set -euo pipefail
		CFTUNNEL_INSTALLER_LIBRARY_ONLY=true source /opt/cftunnel-candidate/install-cftunnel.sh
		unset CFTUNNEL_INSTALLER_LIBRARY_ONLY
		download_asset() {
			local asset="${1##*/}"
			case "$asset" in cftunnel-linux-*.tar.gz | cftunnel-linux-*.tar.gz.sha256) ;; *) die "unexpected candidate asset" ;; esac
			cp "/opt/cftunnel-candidate/$asset" "$2"
		}
		main
	'
else
	curl --fail --silent --show-error --location \
		https://raw.githubusercontent.com/rodrigocnascimento/cf-tunnels/main/install-cftunnel.sh \
		--output "$task_installer"
	bash -n "$task_installer"
	bash "$task_installer"
fi

export PATH="$HOME/.local/bin:$PATH"
cftunnel --version
[[ -x "$HOME/.local/bin/cloudflared" ]]
[[ "$(readlink "$HOME/.local/bin/cftunnel")" == "$HOME/.local/share/cftunnel/current/run.sh" ]]
command -v cloudflared
# A user-scoped install must not touch system directories.
[[ ! -e /usr/local/bin/cftunnel ]]
[[ ! -e /etc/systemd/system/cloudflared@.service ]]

cftunnel capabilities --output json | jq -e '.ok and .data.service_manager == "user" and .data.privilege_escalation == false and .data.operations["service.check"].json and (.data.operations | has("privilege.check") | not) and .data.operations["tunnel.list"].json' >/dev/null
cftunnel service check --output json | jq -e '.ok and .operation == "service.check" and .data.manager == "user" and .data.ready == true and .data.checks.user_manager == true and .data.checks.linger == true and .data.checks.template == true and .data.checks.launcher == true and .data.checks.cloudflared == true and .data.checks.hardening == true and .data.checks.journal == true' >/dev/null
cftunnel service check --refresh --output json | jq -e '.ok and .data.ready == true' >/dev/null
if cftunnel privilege check --output json >/dev/null 2>&1; then
	echo "removed 'privilege' command must fail" >&2
	exit 1
fi
cftunnel uninstall --help >/dev/null
cftunnel zone list --output json | jq -e '.data.zones == []' >/dev/null
cftunnel --all-zones list --output json | jq -e '.data.tunnels == []' >/dev/null

# Registration and planning remain local; no Cloudflare login or tunnel is made.
cftunnel zone use example.com
cftunnel zone list --output json | jq -e '.data.zones[0].credential.state == "missing"' >/dev/null
cftunnel add --hostname app.example.com --type http --service http://localhost:3000 --plan --output json \
	| jq -e '.operation == "hostname.add.plan" and .data.hostname == "app.example.com" and .data.existing_tunnel == false and .data.service_manager == "user" and .data.privilege.sudo_required == false' >/dev/null
[[ ! -e "$HOME/.cloudflared/cert.pem" && ! -e "$HOME/.cloudflared/zones/example.com/cert.pem" ]]

cftunnel log write --type system --level info --message "Release smoke check"
cftunnel log query --output json | jq -e 'any(.data.events[]; .message == "Release smoke check")' >/dev/null
cftunnel log write --zone example.com --type system --level info --message 'Scoped smoke check'
cftunnel log query --zone example.com --output text | grep -q 'Scoped smoke check'
systemctl --user cat cloudflared@.service >/dev/null
systemd-analyze verify "$HOME/.config/systemd/user/cloudflared@.service"

# The released, compiled TUI runs in a pseudo-terminal, with no Bun installation.
(sleep 2; printf 'q') | timeout 15 script --quiet --return --command 'cftunnel tui' "$task_transcript" >/dev/null
grep -q CFTUNNEL "$task_transcript"
echo "Release smoke passed: installer, installer user scope, installer CLI, planning, logging and TUI runtime"
