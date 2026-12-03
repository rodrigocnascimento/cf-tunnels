#!/usr/bin/env bash
set -euo pipefail

# Opt-in architecture evidence; no host manager, home or credentials are mounted.
probe_source_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
probe_project_dir="$(cd "$probe_source_dir/../.." && pwd)"
probe_target="${1:-}"
shift || true
case "$probe_target" in
debian12) probe_base=docker.io/library/debian:bookworm-slim ;;
ubuntu2404) probe_base=docker.io/library/ubuntu:24.04 ;;
*) echo 'Usage: bash tests/user-systemd/run.sh debian12|ubuntu2404 [--cloudflared /absolute/binary] [--prepare-linger]' >&2; exit 1 ;;
esac
probe_artifacts="" probe_binary="" probe_prepare_linger=false probe_binary_args=() probe_mounts=()
while [[ $# -gt 0 ]]; do
	case "$1" in
	--cloudflared)
		[[ $# -ge 2 && "$2" == /* && -f "$2" && -x "$2" && -z "$probe_binary" ]] || exit 1
		probe_binary="$2"; shift 2 ;;
	--prepare-linger) probe_prepare_linger=true; shift ;;
	*) exit 1 ;;
	esac
done
probe_artifacts="$(mktemp -d /tmp/cftunnel-probe-artifacts.XXXXXX)"
probe_container="cftunnel-user-systemd-$probe_target-$$"
probe_started=false
cleanup_probe_fixture() {
	if [[ "$probe_started" == true ]]; then
		podman stop --time 5 "$probe_container" >/dev/null 2>&1 || true
	fi
	[[ -z "$probe_artifacts" ]] || rm -rf -- "$probe_artifacts"
}
trap cleanup_probe_fixture EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
if [[ -n "$probe_binary" ]]; then
	cp --dereference -- "$probe_binary" "$probe_artifacts/cloudflared"
	chmod 755 "$probe_artifacts" "$probe_artifacts/cloudflared"
	probe_mounts=(--volume "$probe_artifacts/cloudflared:/opt/cloudflared:ro")
	probe_binary_args=(/opt/cloudflared)
fi
# Keep runtime-generated fixture artifacts in its private scratch directory.
cd "$probe_artifacts"
podman build --build-arg "BASE=$probe_base" --file "$probe_source_dir/Containerfile" \
	--tag "localhost/cftunnel-user-probe:$probe_target" "$probe_source_dir"
podman run --detach --rm --name "$probe_container" --systemd=always \
	--volume "$probe_source_dir/probe.sh:/opt/cftunnel-probe.sh:ro" \
	--volume "$probe_source_dir/verify-sandbox.py:/opt/verify-sandbox.py:ro" \
	--volume "$probe_project_dir/lib/service.sh:/opt/cftunnel-service.sh:ro" \
	--volume "$probe_source_dir/launcher-probe.sh:/opt/launcher-probe.sh:ro" \
	--volume "$probe_source_dir/launcher-connector-fixture.py:/opt/launcher-connector-fixture.py:ro" \
	--volume "$probe_project_dir/lib:/opt/cftunnel-launcher-source/lib:ro" \
	--volume "$probe_project_dir/libexec:/opt/cftunnel-launcher-source/libexec:ro" \
	--volume "$probe_project_dir/VERSION:/opt/cftunnel-launcher-source/VERSION:ro" \
	"${probe_mounts[@]}" "localhost/cftunnel-user-probe:$probe_target" >/dev/null
probe_started=true
probe_ready=false
for attempt in {1..30}; do
	if podman exec "$probe_container" systemctl is-system-running 2>/dev/null | grep -Eq '^(running|degraded)$'; then
		probe_ready=true
		break
	fi
	sleep 1
done
[[ "$probe_ready" == true ]] || { echo 'fixture system manager did not become ready' >&2; exit 1; }
# These are fixture provisioning commands, not product operations. No sudo,
# passwordless rule, or host unit is used to establish the regular user's bus.
if [[ "$probe_prepare_linger" == true ]]; then
	echo 'Fixture administrator pre-enables lingering; this run does not cover self-enablement.'
	podman exec "$probe_container" loginctl enable-linger probe
fi
podman exec "$probe_container" systemctl start user@1200.service
podman exec --user probe --env HOME=/home/probe \
	--env XDG_RUNTIME_DIR=/run/user/1200 --env DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/1200/bus \
	--env CFTUNNEL_ISOLATED_PROBE=1 "$probe_container" \
	bash /opt/cftunnel-probe.sh "${probe_binary_args[@]}"
