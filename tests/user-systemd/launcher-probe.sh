#!/bin/bash
set -euo pipefail
umask 077
[[ "${CFTUNNEL_ISOLATED_PROBE:-}" == 1 && "$EUID" == 1200 && -f /opt/launcher-connector-fixture.py ]] || exit 1
probe_dir="$(mktemp -d "$HOME/cftunnel-launcher-probe.XXXXXX")"
probe_units=()
probe_template=""
cleanup_launcher_probe() {
	local rc=$? unit
	for unit in "${probe_units[@]}"; do
		if [[ "$rc" != 0 ]]; then journalctl --user --no-pager --unit="$unit" >&2 || true; fi
		systemctl --user --no-ask-password disable --now "$unit" >/dev/null 2>&1 || rc=1
		systemctl --user --no-ask-password reset-failed "$unit" >/dev/null 2>&1 || true
	done
	if [[ -n "$probe_template" ]]; then rm -f -- "$probe_template" || rc=1; systemctl --user --no-ask-password daemon-reload || rc=1; fi
	rm -r -- "$probe_dir" || rc=1
	trap - EXIT
	exit "$rc"
}
trap cleanup_launcher_probe EXIT
trap 'exit 130' HUP INT TERM
# Special characters must survive systemd specifiers and argument parsing.
probe_source="$probe_dir/source % \" á "'$NAME \ literal'
export XDG_DATA_HOME="$probe_dir/data % \" á "'$VALUE \ literal'
unset XDG_CONFIG_HOME XDG_STATE_HOME RUN_USER
mkdir -p "$probe_source/lib" "$probe_source/libexec"
cp /opt/cftunnel-launcher-source/lib/{common,zone,service,service-install,service-launcher}.sh "$probe_source/lib/"
cp /opt/cftunnel-launcher-source/libexec/run-tunnel.sh "$probe_source/libexec/"
cp /opt/cftunnel-launcher-source/VERSION "$probe_source/VERSION"
for module in common zone service service-install service-launcher; do source "$probe_source/lib/$module.sh"; done
service_resolve_paths
mkdir -p "$CFTUNNEL_SERVICE_BIN_DIR" "$CFTUNNEL_SERVICE_DATA_DIR" "$CFTUNNEL_SERVICE_CONFIG_DIR" "$CFTUNNEL_SERVICE_STATE_DIR/install" "$HOME/.cloudflared/zones/sample.example.com"
[[ ! -e "$CFTUNNEL_SERVICE_TEMPLATE" && ! -L "$CFTUNNEL_SERVICE_CURRENT" && ! -e "$CFTUNNEL_SERVICE_BIN_DIR/cloudflared" ]] || exit 1
probe_template="$CFTUNNEL_SERVICE_TEMPLATE"
ln -s "$probe_source" "$CFTUNNEL_SERVICE_CURRENT"
service_user_template > "$probe_template"
cat > "$CFTUNNEL_SERVICE_BIN_DIR/cloudflared" <<'BIN'
#!/bin/bash
set -euo pipefail
exec /usr/bin/python3 /opt/launcher-connector-fixture.py "$@"
BIN
chmod 755 "$CFTUNNEL_SERVICE_BIN_DIR/cloudflared"
: > "$CFTUNNEL_SERVICE_STATE_DIR/install/lock"
printf 'expired sample account certificate; never used by connector startup\n' > "$HOME/.cloudflared/cert.pem"
probe_cert_hash="$(sha256sum "$HOME/.cloudflared/cert.pem")"
probe_uuid_one=aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa
probe_uuid_two=bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb
probe_instance_one="sample.example.com_probe-one-$BASHPID"
probe_instance_two="probe-two-$BASHPID"
probe_units=("cloudflared@$probe_instance_one.service" "cloudflared@$probe_instance_two.service")
probe_yaml_one="$(service_config_for_instance "$probe_instance_one")"
probe_yaml_two="$(service_config_for_instance "$probe_instance_two")"
for number in one two; do
	if [[ "$number" == one ]]; then yaml="$probe_yaml_one"; uuid="$probe_uuid_one"; else yaml="$probe_yaml_two"; uuid="$probe_uuid_two"; fi
	printf 'tunnel: %s\ncredentials-file: "%s"\ningress:\n  - hostname: "sample.example.com"\n    service: "http://127.0.0.1:8080"\n  - hostname: "second.sample.example.com"\n    service: "http://127.0.0.1:8081"\n  - service: http_status:404\n' "$uuid" "${yaml%/*}/$uuid.json" > "$yaml"
	jq -n --arg uuid "$uuid" '{AccountTag:"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",TunnelID:$uuid,TunnelSecret:"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA="}' > "${yaml%/*}/$uuid.json"
done
probe_template_hash="$(sha256sum "$probe_template")"; probe_template_hash="${probe_template_hash%% *}"
probe_dependency_hash="$(sha256sum "$CFTUNNEL_SERVICE_BIN_DIR/cloudflared")"; probe_dependency_hash="${probe_dependency_hash%% *}"
probe_version="$(cat "$probe_source/VERSION")"
jq -n --argjson uid "$EUID" --arg root "$probe_source" --arg version "$probe_version" --arg template "$probe_template" --arg template_hash "$probe_template_hash" --arg current "$CFTUNNEL_SERVICE_CURRENT" --arg dependency "$CFTUNNEL_SERVICE_BIN_DIR/cloudflared" --arg dependency_hash "$probe_dependency_hash" --arg unit_one "${probe_units[0]}" --arg unit_two "${probe_units[1]}" --arg yaml_one "$probe_yaml_one" --arg yaml_two "$probe_yaml_two" '
{schema_version:1,uid:$uid,install_kind:"source",active_target:$root,application_version:$version,runtime_version:$version,template:$template,dependency:{path:$dependency,ownership:"managed"},artifacts:[{path:$template,kind:"file",value:$template_hash},{path:$current,kind:"symlink",value:$root},{path:$dependency,kind:"file",value:$dependency_hash}],units:[{manager:"user",unit:$unit_one,config:$yaml_one},{manager:"user",unit:$unit_two,config:$yaml_two}]}' > "$(service_install_record_path)"
probe_root_paths="$(service_root_paths_snapshot "$CFTUNNEL_SERVICE_HOME" "$CFTUNNEL_SERVICE_BIN_DIR" "$CFTUNNEL_SERVICE_DATA_DIR" "$CFTUNNEL_SERVICE_CONFIG_DIR" "$CFTUNNEL_SERVICE_STATE_DIR" "$probe_source")"
probe_record="$(service_install_record_path)"
probe_data="$(jq --argjson roots "$probe_root_paths" '.root_paths=$roots' "$probe_record")"
printf '%s\n' "$probe_data" > "$probe_record"
service_install_record_validate "$probe_record"

# Exercise the exact packaged entry through the generated unit, with inherited
# authentication overrides that must not reach the sample connector.
systemctl --user --no-ask-password set-environment TUNNEL_TOKEN=sample-override TUNNEL_CRED_CONTENTS=sample-override
systemctl --user --no-ask-password daemon-reload
systemd-analyze --user verify "$probe_template"
systemctl --user --no-ask-password enable --now "${probe_units[@]}"
wait_sample_connector() {
	local unit="$1" uuid="$2" previous="${3:-0}" pid report="$HOME/cftunnel-launcher-sample-$2.json" attempt
	for attempt in {1..120}; do
		pid="$(systemctl --user --no-ask-password show "$unit" --property=MainPID --value)"
		if [[ "$pid" =~ ^[1-9][0-9]*$ && "$pid" != "$previous" && -f "$report" ]] && jq -e --argjson pid "$pid" '.sample_data == true and .pid == $pid' "$report" >/dev/null; then
			[[ -z "$(cat "/proc/$pid/task/$pid/children")" ]]
			printf '%s\n' "$pid"
			return 0
		fi
		sleep 0.25
	done
	return 1
}
probe_pid_one="$(wait_sample_connector "${probe_units[0]}" "$probe_uuid_one")"
probe_pid_two="$(wait_sample_connector "${probe_units[1]}" "$probe_uuid_two")"
[[ "$probe_pid_one" != "$probe_pid_two" ]]
for unit in "${probe_units[@]}"; do
	systemctl --user --no-ask-password is-enabled --quiet "$unit"
	[[ -L "$CFTUNNEL_SERVICE_CONFIG_DIR/default.target.wants/$unit" ]]
	journalctl --user --no-pager --unit="$unit" --output=cat | grep -F 'packaged launcher reached isolated sample connector'
done
# More than one burst's worth of automatic crashes must remain recoverable.
# RestartSec=10 keeps automatic starts below 5 attempts per 30-second window.
for crash in {1..5}; do
	systemctl --user --no-ask-password kill --kill-who=main --signal=SIGKILL "${probe_units[0]}"
	probe_pid_restarted="$(wait_sample_connector "${probe_units[0]}" "$probe_uuid_one" "$probe_pid_one")"
	[[ "$probe_pid_restarted" != "$probe_pid_one" && "$(systemctl --user show "${probe_units[1]}" --property=MainPID --value)" == "$probe_pid_two" ]]
	probe_pid_one="$probe_pid_restarted"
done
# Invalid private credentials must fail once with EX_CONFIG, without restart loops.
systemctl --user --no-ask-password stop "${probe_units[0]}"
chmod 644 "${probe_yaml_one%/*}/$probe_uuid_one.json"
systemctl --user --no-ask-password start "${probe_units[0]}" || true
for attempt in {1..120}; do
	[[ "$(systemctl --user show "${probe_units[0]}" --property=ExecMainStatus --value)" != 78 ]] || break
	sleep 0.25
done
[[ "$(systemctl --user show "${probe_units[0]}" --property=ExecMainStatus --value)" == 78 ]]
[[ "$(systemctl --user show "${probe_units[0]}" --property=NRestarts --value)" == 0 ]]
[[ "$(systemctl --user show "${probe_units[1]}" --property=MainPID --value)" == "$probe_pid_two" ]]
[[ "$(sha256sum "$HOME/.cloudflared/cert.pem")" == "$probe_cert_hash" ]]
systemctl --user --no-ask-password unset-environment TUNNEL_TOKEN TUNNEL_CRED_CONTENTS
printf 'generated template + packaged launcher: escaped paths, sandbox, default.target, two isolated processes, restart and EX_CONFIG checks passed (sample data)\n'
