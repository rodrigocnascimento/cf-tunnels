#!/usr/bin/env bash
set -euo pipefail

[[ -z "${_CFTUNNEL_SERVICE_PROBE_LOADED:-}" ]] || return 0
_CFTUNNEL_SERVICE_PROBE_LOADED=1

# CFTUNNEL-020 hardening/journal evidence (ROOT-016). Sourcing performs no work.
# A uniquely named, non-networked transient user unit measures the *effective*
# enforcement of the required directives. Read-only commands never create
# probes; they only read cached, versioned, non-secret evidence and revalidate
# it against the current kernel/systemd/template context. Requires service.sh.
CFTUNNEL_SERVICE_PROBE_SCHEMA=1
CFTUNNEL_SERVICE_PROBE_MEMORY_MAX=268435456
CFTUNNEL_SERVICE_PROBE_NOFILE=65536

# Canonical list of directives the probe must prove effective. The generated
# unit template must carry every one of these; tests assert that they cannot
# drift apart.
service_probe_required_properties() {
	printf '%s\n' \
		'NoNewPrivileges=true' \
		'PrivateTmp=true' \
		'PrivateUsers=true' \
		'RestrictAddressFamilies=AF_INET AF_INET6' \
		'RestrictRealtime=true' \
		'MemoryMax=256M' \
		'LimitNOFILE=65536'
}

service_probe_state_dir() {
	[[ -n "${CFTUNNEL_SERVICE_STATE_DIR:-}" ]] || { service_error paths_uninitialized; return 1; }
	service_safe_directory "$CFTUNNEL_SERVICE_STATE_DIR/probe" >/dev/null || return 1
	printf '%s/probe\n' "$CFTUNNEL_SERVICE_STATE_DIR"
}

service_probe_evidence_path() {
	printf '%s/hardening.json\n' "$(service_probe_state_dir)" || return 1
}

# Context must cover every input that can change enforcement or journal access.
service_probe_context() {
	local kernel machine manager template_hash
	kernel="$(uname -r)" || return 1
	machine="$(uname -m)" || return 1
	[[ -f "$CFTUNNEL_SERVICE_TEMPLATE" && ! -L "$CFTUNNEL_SERVICE_TEMPLATE" ]] || { service_error template_missing; return 1; }
	template_hash="$(sha256sum -- "$CFTUNNEL_SERVICE_TEMPLATE")" || return 1
	template_hash="${template_hash%% *}"
	manager="$(service_manager_version)" || return 1
	jq -cn --argjson schema "$CFTUNNEL_SERVICE_PROBE_SCHEMA" --arg kernel "$kernel" --arg machine "$machine" \
		--arg manager "$manager" --arg template "$template_hash" \
		'{probe_schema:$schema,kernel:$kernel,machine:$machine,manager_version:$manager,template_sha256:$template}'
}

# ── Probe seams (overridable in tests) ──
# Start a uniquely named, non-networked transient unit. The helper records
# inside-namespace facts and a journal marker, then stays resident so the
# caller can read the effective cgroup limit before it is torn down.
service_probe_start_unit() {
	local unit="$1" tmp_marker="$2" journal_marker="$3"
	local -a props=() args=()
	local property
	command -v systemd-run >/dev/null 2>&1 || { service_error probe_unavailable; return 1; }
	mapfile -t props < <(service_probe_required_properties)
	args=(--user --no-ask-password --unit="$unit")
	for property in "${props[@]}"; do args+=("--property=$property"); done
	service_bounded systemd-run "${args[@]}" /bin/bash -c '
		marker="$1"
		printf "CFTUNNEL_PROBE_NNP=%s\n" "$(awk "/^NoNewPrivs:/{print \$2}" /proc/self/status)"
		printf "CFTUNNEL_PROBE_NOFILE=%s %s\n" \
			"$(awk "/^Max open files/{print \$4}" /proc/self/limits)" \
			"$(awk "/^Max open files/{print \$5}" /proc/self/limits)"
		printf "CFTUNNEL_PROBE_UIDMAP=%s\n" "$(wc -l < /proc/self/uid_map)"
		printf "CFTUNNEL_PROBE_MARKER=%s\n" "$marker"
		: > "/tmp/$marker" 2>/dev/null || true
		exec /bin/sleep 45
	' probe "$journal_marker" >/dev/null 2>&1
}

# Read the hardened unit's own reported facts plus the effective cgroup limit.
# Polls for the journal marker so a partially started unit is never measured.
service_probe_read_facts() {
	local unit="$1" journal_marker="$2"
	local attempt journal cgroup nnp=unknown nofile_soft=unknown nofile_hard=unknown uidmap=unknown memory=unknown marker_seen=0 line
	for attempt in {1..50}; do
		journal="$(service_bounded journalctl --user --no-pager --unit="$unit" --output=cat 2>/dev/null)" || journal=""
		if [[ "$journal" == *"CFTUNNEL_PROBE_MARKER=$journal_marker"* ]]; then marker_seen=1; break; fi
		sleep 0.1
	done
	[[ "$marker_seen" == 1 ]] || { service_error probe_marker_missing; return 1; }
	while IFS= read -r line; do
		case "$line" in
		CFTUNNEL_PROBE_NNP=*) nnp="${line#*=}" ;;
		CFTUNNEL_PROBE_NOFILE=*) nofile_soft="${line#*=}"; nofile_hard="${nofile_soft#* }"; nofile_soft="${nofile_soft%% *}" ;;
		CFTUNNEL_PROBE_UIDMAP=*) uidmap="${line#*=}" ;;
		esac
	done <<< "$journal"
	cgroup="$(service_user_command show --property=ControlGroup --value -- "$unit" 2>/dev/null)" || cgroup=""
	if [[ "$cgroup" == /* && "$cgroup" != *..* ]]; then
		memory="$(cat "/sys/fs/cgroup$cgroup/memory.max" 2>/dev/null)" || memory=unknown
	fi
	jq -cn --arg nnp "$nnp" --arg soft "$nofile_soft" --arg hard "$nofile_hard" --arg uidmap "$uidmap" \
		--arg memory "$memory" \
		'{nnp:$nnp,nofile_soft:$soft,nofile_hard:$hard,uid_map_count:$uidmap,memory_max:$memory}'
}

service_probe_stop_unit() {
	local unit="$1"
	service_user_command stop -- "$unit" >/dev/null 2>&1 || true
	service_user_command reset-failed -- "$unit" >/dev/null 2>&1 || true
	return 0
}

service_probe_behavior_script() {
	cat <<'PY'
import os
import socket

def disposition(call):
    try:
        call()
        return "allowed"
    except OSError:
        return "denied"

def unix_socket():
    sock = socket.socket(socket.AF_UNIX)
    sock.close()

def inet_socket():
    sock = socket.socket(socket.AF_INET)
    sock.close()

def realtime():
    os.sched_setscheduler(0, os.SCHED_FIFO, os.sched_param(1))

print("CFTUNNEL_PROBE_UNIX=" + disposition(unix_socket))
print("CFTUNNEL_PROBE_INET=" + disposition(inet_socket))
print("CFTUNNEL_PROBE_RT=" + disposition(realtime))
PY
}

# Socket-family and realtime restriction cannot be read from /proc; a dedicated
# one-shot unit observes the syscall result. The code is passed as an argv
# element (never a file) because the unit's own PrivateTmp=true would hide any
# script placed under /tmp. Returns "unknown" when no interpreter is available
# rather than claiming an untested profile.
service_probe_behavior_unit() {
	local unit="$1" code="$2" output="" line
	local unix=unknown inet=unknown rt=unknown
	local python
	python="$(command -v python3 2>/dev/null)" || python=""
	if [[ -z "$python" ]]; then
		jq -cn '{unix_disposition:"unknown",inet_disposition:"unknown",rt_disposition:"unknown"}'
		return 0
	fi
	local -a props=() args=()
	local property
	mapfile -t props < <(service_probe_required_properties)
	args=(--user --no-ask-password --wait --pipe --unit="$unit")
	for property in "${props[@]}"; do args+=("--property=$property"); done
	output="$(service_bounded systemd-run "${args[@]}" "$python" -c "$code" 2>/dev/null)" || output=""
	while IFS= read -r line; do
		case "$line" in
		CFTUNNEL_PROBE_UNIX=*) unix="${line#*=}" ;;
		CFTUNNEL_PROBE_INET=*) inet="${line#*=}" ;;
		CFTUNNEL_PROBE_RT=*) rt="${line#*=}" ;;
		esac
	done <<< "$output"
	jq -cn --arg unix "$unix" --arg inet "$inet" --arg rt "$rt" \
		'{unix_disposition:$unix,inet_disposition:$inet,rt_disposition:$rt}'
}

# ── Orchestration ──
# Runs in a subshell so the cleanup trap cannot leak to the caller and every
# exit/signal path stops the probe units and removes temporary state.
service_probe_execute() (
	set -euo pipefail
	local token="${BASHPID}-${RANDOM}"
	local unit="cftunnel-probe-${token}.service"
	local behavior_unit="cftunnel-probe-${token}-behavior.service"
	local tmp_marker="cftunnel-probe-tmp-${token}"
	local journal_marker="cftunnel-probe-marker-${token}"
	local facts="" behavior="" tmp_isolated=unknown
	cleanup_probe_units() {
		service_probe_stop_unit "$unit"
		service_probe_stop_unit "$behavior_unit"
		rm -f -- "/tmp/$tmp_marker" 2>/dev/null || true
	}
	trap cleanup_probe_units EXIT INT TERM
	service_probe_start_unit "$unit" "$tmp_marker" "$journal_marker" || { service_error probe_start_failed; exit 1; }
	facts="$(service_probe_read_facts "$unit" "$journal_marker")" || { service_error probe_read_failed; exit 1; }
	service_probe_stop_unit "$unit"
	behavior="$(service_probe_behavior_unit "$behavior_unit" "$(service_probe_behavior_script)")" || behavior=""
	# PrivateTmp succeeded only if the shared marker never appeared outside the
	# unit's private temporary storage.
	if [[ -e "/tmp/$tmp_marker" ]]; then tmp_isolated=0; else tmp_isolated=1; fi
	jq -cn --argjson facts "$facts" --argjson behavior "${behavior:-{\}}" --arg tmp "$tmp_isolated" \
		'$facts + {tmp_isolated:$tmp, unix_disposition:($behavior.unix_disposition // "unknown"), inet_disposition:($behavior.inet_disposition // "unknown"), rt_disposition:($behavior.rt_disposition // "unknown"), journal:"1"}'
)

# ── Derivation ──
# Tri-state per requirement. A definite failure is "unsupported"; a value that
# could not be observed is kept "unknown" and never treated as passing.
service_probe_hardening_check() {
	local data="$1" name="$2"
	jq -e --arg name "$name" '
		def ok($c): if $c then true else false end;
		if $name == "no_new_privileges" then (.nnp == "1")
		elif $name == "private_tmp" then (.tmp_isolated == "1")
		elif $name == "private_users" then (.uid_map_count == "1")
		elif $name == "restrict_address_families" then (.unix_disposition == "denied" and .inet_disposition == "allowed")
		elif $name == "restrict_realtime" then (.rt_disposition == "denied")
		elif $name == "memory_max" then (.memory_max == "268435456")
		elif $name == "limit_nofile" then (.nofile_soft == "65536" and .nofile_hard == "65536")
		else error("unknown hardening check") end
	' <<< "$data" >/dev/null 2>&1
}

service_probe_hardening_state() {
	local facts="$1" name unknown=0 failed=0 value
	for name in no_new_privileges private_tmp private_users restrict_address_families restrict_realtime memory_max limit_nofile; do
		case "$name" in
		no_new_privileges) value="$(jq -r '.nnp' <<< "$facts")" ;;
		private_tmp) value="$(jq -r '.tmp_isolated' <<< "$facts")" ;;
		private_users) value="$(jq -r '.uid_map_count' <<< "$facts")" ;;
		restrict_address_families) value="$(jq -r '(.unix_disposition // "")+"/"+(.inet_disposition // "")' <<< "$facts")" ;;
		restrict_realtime) value="$(jq -r '.rt_disposition' <<< "$facts")" ;;
		memory_max) value="$(jq -r '.memory_max' <<< "$facts")" ;;
		limit_nofile) value="$(jq -r '.nofile_soft+"/"+.nofile_hard' <<< "$facts")" ;;
		esac
		case "$value" in
		unknown | "" | *unknown*) unknown=1 ;;
		esac
		if service_probe_hardening_check "$facts" "$name"; then continue; fi
		[[ "$unknown" == 1 ]] || failed=1
	done
	if [[ "$unknown" == 1 ]]; then printf 'unknown\n'; return 0; fi
	if [[ "$failed" == 1 ]]; then printf 'unsupported\n'; return 0; fi
	printf 'supported\n'
}

service_probe_journal_state() {
	local facts="$1" value
	value="$(jq -r '.journal // "unknown"' <<< "$facts")"
	case "$value" in
	1) printf 'available\n' ;;
	0) printf 'unavailable\n' ;;
	*) printf 'unknown\n' ;;
	esac
}

# ── Publication/consumption ──
service_probe_run() {
	local context dir evidence file scratch facts checked_at
	service_resolve_paths || return 1
	context="$(service_probe_context)" || return 1
	dir="$(service_probe_state_dir)" || return 1
	evidence="$(service_probe_evidence_path)" || return 1
	facts="$(service_probe_execute)" || { service_error probe_failed; return 1; }
	checked_at="$(date -u '+%Y-%m-%dT%H:%M:%SZ')" || return 1
	umask 077
	mkdir -p -- "$dir" || return 1
	[[ "$(stat -c '%u:%a' -- "$dir")" == "$EUID:700" ]] || { service_error unsafe_probe_state; return 1; }
	scratch="$dir/hardening.json.tmp.$$"
	jq -cn --argjson context "$context" --argjson facts "$facts" --arg checked_at "$checked_at" \
		'{schema_version:1,checked_at:$checked_at,context:$context,facts:$facts}' > "$scratch" || { rm -f -- "$scratch"; return 1; }
	chmod 600 "$scratch" || { rm -f -- "$scratch"; return 1; }
	mv -f -- "$scratch" "$evidence" || { rm -f -- "$scratch"; return 1; }
}

# Read and revalidate cached evidence. Prints the derived evidence object, or
# prints an all-unknown object when the cache is missing, unsafe, corrupt or
# stale. Never runs a probe.
service_probe_evidence() {
	local file data context facts hardening journal checked_at
	file="$(service_probe_evidence_path 2>/dev/null)" || file=""
	if [[ -z "$file" || ! -f "$file" || -L "$file" ]]; then
		service_probe_unknown_evidence; return 0
	fi
	[[ "$(stat -c '%u:%a' -- "$file")" == "$EUID:600" && "$(stat -c '%h' -- "$file")" == 1 ]] || { service_probe_unknown_evidence; return 0; }
	data="$(jq -cs 'if length == 1 then .[0] else error("multiple") end' -- "$file" 2>/dev/null)" || { service_probe_unknown_evidence; return 0; }
	jq -e '.schema_version == 1 and (.context | type == "object") and (.facts | type == "object") and (.checked_at | type == "string")' <<< "$data" >/dev/null 2>&1 || { service_probe_unknown_evidence; return 0; }
	context="$(service_probe_context 2>/dev/null)" || { service_probe_unknown_evidence; return 0; }
	jq -e --argjson current "$context" '.context == $current' <<< "$data" >/dev/null 2>&1 || { service_probe_unknown_evidence; return 0; }
	facts="$(jq -c '.facts' <<< "$data")" || { service_probe_unknown_evidence; return 0; }
	hardening="$(service_probe_hardening_state "$facts")" || hardening=unknown
	journal="$(service_probe_journal_state "$facts")" || journal=unknown
	checked_at="$(jq -r '.checked_at' <<< "$data")"
	jq -cn --arg hardening "$hardening" --arg journal "$journal" --arg checked_at "$checked_at" \
		'{hardening:$hardening,journal:$journal,checked_at:$checked_at}'
}

service_probe_unknown_evidence() {
	printf '%s\n' '{"hardening":"unknown","journal":"unknown","checked_at":null}'
}

service_probe_hardening_state_cached() {
	service_probe_evidence | jq -r '.hardening'
}

service_probe_journal_state_cached() {
	service_probe_evidence | jq -r '.journal'
}
