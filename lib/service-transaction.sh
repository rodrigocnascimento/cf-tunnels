#!/usr/bin/env bash
set -euo pipefail

[[ -z "${_CFTUNNEL_SERVICE_TRANSACTION_LOADED:-}" ]] || return 0
_CFTUNNEL_SERVICE_TRANSACTION_LOADED=1

# Private publication boundary. All mutation entry points acquire the same lock.
# GNU sync -f is required: backups and intent reach storage before live renames.
service_transaction_locked() {
	[[ "${CFTUNNEL_INSTALL_LOCK_PID:-}" == "$BASHPID" ]] || { service_error lock_required; return 1; }
}

service_transaction_digest() {
	local hash
	hash="$(sha256sum -- "$1")" || return 1
	printf '%s\n' "${hash%% *}"
}

service_transaction_observe() {
	local path="$1" kind value mode
	service_safe_directory "${path%/*}" >/dev/null || return 1
	if [[ ! -e "$path" && ! -L "$path" ]]; then printf '{"kind":"absent","value":"","mode":""}\n'; return 0; fi
	[[ "$(stat -c '%u' -- "$path")" == "$EUID" ]] || { service_error foreign_artifact; return 1; }
	if [[ -L "$path" ]]; then
		kind=symlink; value="$(readlink -- "$path")" || return 1; mode=""
	else
		[[ -f "$path" && "$(stat -c '%h' -- "$path")" == 1 ]] || { service_error unsafe_artifact; return 1; }
		mode="$(stat -c '%a' -- "$path")" || return 1
		[[ "$mode" == 600 || "$mode" == 644 || "$mode" == 755 || "$mode" == 700 ]] || { service_error unsafe_artifact; return 1; }
		kind=file; value="$(service_transaction_digest "$path")" || return 1
	fi
	jq -cn --arg kind "$kind" --arg value "$value" --arg mode "$mode" '{kind:$kind,value:$value,mode:$mode}'
}

service_transaction_directory() {
	service_safe_directory "$1" >/dev/null || return 1
	[[ -d "$1" && "$(stat -c '%u:%a' -- "$1")" == "$EUID:700" ]] || { service_error unsafe_transaction; return 1; }
}

# A temporary directory at the destination makes each rename atomic even when
# XDG state and data/config roots are on different filesystems. Its deterministic
# identity is recorded before creation so SIGKILL cannot leave unknown scratch.
service_transaction_scratch_clear() {
	local scratch="$1" value
	[[ -e "$scratch" || -L "$scratch" ]] || return 0
	service_transaction_directory "$scratch" || return 1
	local -a contents=()
	mapfile -d '' -t contents < <(find "$scratch" -mindepth 1 -maxdepth 1 -print0)
	for value in "${contents[@]}"; do
		[[ "$value" == "$scratch/value" && ( -f "$value" || -L "$value" ) && "$(stat -c '%u' -- "$value")" == "$EUID" ]] || { service_error unsafe_scratch; return 1; }
		[[ -L "$value" || "$(stat -c '%h' -- "$value")" == 1 ]] || { service_error unsafe_scratch; return 1; }
		rm -- "$value" || return 1
	done
	rmdir -- "$scratch"
}

service_transaction_write() {
	local path="$1" image="$2" payload="$3" scratch="$4" kind value mode
	service_transaction_locked || return 1
	service_safe_directory "${path%/*}" >/dev/null || return 1
	service_transaction_scratch_clear "$scratch" || return 1
	kind="$(jq -r .kind <<< "$image")"; value="$(jq -r .value <<< "$image")"; mode="$(jq -r .mode <<< "$image")"
	if [[ "$kind" == absent ]]; then
		[[ ! -e "$path" && ! -L "$path" ]] || rm -- "$path" || return 1
		sync -f "${path%/*}"
		return $?
	fi
	mkdir -m 700 -- "$scratch" || return 1
	case "$kind" in
	file)
		service_install_private_file "$payload" || return 1
		[[ "$(service_transaction_digest "$payload")" == "$value" ]] || { service_error damaged_payload; return 1; }
		cp -- "$payload" "$scratch/value" && chmod "$mode" "$scratch/value" || return 1
		sync -f "$scratch/value" || return 1 ;;
	symlink) ln -s -- "$value" "$scratch/value" || return 1 ;;
	*) service_error corrupt_transaction; return 1 ;;
	esac
	sync -f "$scratch" || return 1
	mv -fT -- "$scratch/value" "$path" || return 1
	sync -f "${path%/*}" || return 1
	rmdir -- "$scratch"
}

# Validate ALL paths, backups and expected images before any recovery write.
service_transaction_validate() {
	local txn="$1" manifest entry path index side image kind value id observed record
	service_transaction_directory "$txn" || return 1
	service_install_private_file "$txn/manifest.json" || return 1
	manifest="$(jq -cs 'if length == 1 then .[0] else error("multiple manifests") end' "$txn/manifest.json")" || return 1
	jq -e --argjson uid "$EUID" '
		def exact($keys): (keys|sort) == ($keys|sort);
		def image: exact(["kind","value","mode"]) and
		 ((.kind == "absent" and .value == "" and .mode == "") or
		  (.kind == "file" and (.value|test("^[a-f0-9]{64}$")) and (.mode as $m | ["600","644","700","755"] | index($m) != null)) or
		  (.kind == "symlink" and (.value|type == "string" and startswith("/")) and .mode == ""));
		exact(["schema_version","uid","id","entries"]) and .schema_version == 1 and .uid == $uid and (.id|test("^[a-zA-Z0-9]{6}$")) and
		(.entries|type == "array" and length > 0 and all(.[]; exact(["path","before","after"]) and (.path|type == "string") and (.before|image) and (.after|image))) and
		([.entries[].path]|length == (unique|length))
	' <<< "$manifest" >/dev/null 2>&1 || { service_error corrupt_transaction; return 1; }
	id="$(jq -r .id <<< "$manifest")"
	record="$(service_install_record_path)" || return 1
	[[ "$(jq -r '.entries[-1].path' <<< "$manifest")" == "$record" ]] || { service_error corrupt_transaction; return 1; }
	index=0
	while IFS= read -r entry; do
		path="$(jq -r .path <<< "$entry")"
		[[ "$path" == "$record" ]] || service_install_artifact_allowed "$path" || return 1
		service_safe_directory "${path%/*}" >/dev/null || return 1
		for side in before after; do
			image="$(jq -c --arg side "$side" '.[$side]' <<< "$entry")"
			kind="$(jq -r .kind <<< "$image")"; value="$(jq -r .value <<< "$image")"
			if [[ "$kind" == file ]]; then
				service_install_private_file "$txn/$index.$side" || return 1
				[[ "$(service_transaction_digest "$txn/$index.$side")" == "$value" ]] || { service_error damaged_backup; return 1; }
			fi
		done
		observed="$(service_transaction_observe "$path")" || return 1
		jq -e --argjson live "$observed" '$live == .before or $live == .after' <<< "$entry" >/dev/null || { service_error recovery_conflict; return 1; }
		((index+=1))
	done < <(jq -c '.entries[]' <<< "$manifest")
	# The ownership images constrain the authority of the manifest itself.
	service_install_record_validate "$txn/$((index-1)).after" || return 1
	if [[ "$(jq -r '.entries[-1].before.kind' <<< "$manifest")" == file ]]; then
		service_install_record_validate "$txn/$((index-1)).before" || return 1
	fi
	local next previous='{"artifacts":[]}'
	next="$(cat "$txn/$((index-1)).after")" || return 1
	if [[ "$(jq -r '.entries[-1].before.kind' <<< "$manifest")" == file ]]; then
		previous="$(cat "$txn/$((index-1)).before")" || return 1
	fi
	jq -e --argjson next "$next" --argjson previous "$previous" --arg record "$record" --arg template "$CFTUNNEL_SERVICE_TEMPLATE" '
		(.entries[-1].after.kind == "file" and .entries[-1].after.mode == "600") and
		(.entries[-1].before.kind == "absent" or (.entries[-1].before.kind == "file" and .entries[-1].before.mode == "600")) and
		([.entries[0:-1][].path]|sort) == ([$next.artifacts[].path]|sort) and
		all(.entries[0:-1][]; . as $entry |
			any($next.artifacts[]; .path == $entry.path and .kind == $entry.after.kind and .value == $entry.after.value) and
			($entry.after.kind != "file" or $entry.after.mode == (if $entry.path == $template then "600" else "755" end)) and
			($entry.before.kind == "absent" or any($previous.artifacts[]; .path == $entry.path and .kind == $entry.before.kind and .value == $entry.before.value)))
	' <<< "$manifest" >/dev/null || { service_error corrupt_transaction_authority; return 1; }
	# Reject additions to the private directory rather than recursively deleting
	# unknown content. Expected payloads are validated above.
	local item base
	while IFS= read -r -d '' item; do
		base="${item##*/}"
		case "$base" in
		manifest.json | committed) service_install_private_file "$item" || return 1 ;;
		*)
			[[ "$base" =~ ^(0|[1-9][0-9]*)\.(before|after)$ && "${BASH_REMATCH[1]}" -lt "$index" ]] || { service_error unknown_transaction_file; return 1; }
			jq -e --argjson index "${BASH_REMATCH[1]}" --arg side "${BASH_REMATCH[2]}" '.entries[$index][$side].kind == "file"' <<< "$manifest" >/dev/null || { service_error unknown_transaction_file; return 1; }
			service_install_private_file "$item" || return 1 ;;
		esac
	done < <(find "$txn" -mindepth 1 -maxdepth 1 -print0)
}

service_install_recover_locked() {
	service_transaction_locked || return 1
	command -v sync >/dev/null 2>&1 || { service_error durability_unavailable; return 1; }
	local record txn manifest id entry path index image observed side=before retired count
	local -a entries=()
	record="$(service_install_record_path)" || return 1
	txn="${record%/*}/transaction"
	[[ -e "$txn" || -L "$txn" ]] || return 0
	service_transaction_validate "$txn" || return 1
	manifest="$(cat "$txn/manifest.json")"; id="$(jq -r .id <<< "$manifest")"
	if [[ -e "$txn/committed" ]]; then
		[[ "$(cat "$txn/committed")" == "$id" ]] || { service_error corrupt_commit_marker; return 1; }
		side=after
	fi
	count="$(jq -r '.entries | length' <<< "$manifest")" || return 1
	mapfile -t entries < <(jq -c '.entries[]' <<< "$manifest")
	[[ "${#entries[@]}" == "$count" ]] || { service_error incomplete_manifest; return 1; }
	index=0
	for entry in "${entries[@]}"; do
		path="$(jq -r .path <<< "$entry")"; image="$(jq -c --arg side "$side" '.[$side]' <<< "$entry")"
		observed="$(service_transaction_observe "$path")" || return 1
		# Recheck immediately before each write, including repeated recovery.
		jq -e --argjson live "$observed" '$live == .before or $live == .after' <<< "$entry" >/dev/null || { service_error recovery_conflict; return 1; }
		if [[ "$observed" != "$image" ]]; then
			service_transaction_write "$path" "$image" "$txn/$index.$side" "${path%/*}/.cftunnel-publish-$id-$index" || return 1
		else
			service_transaction_scratch_clear "${path%/*}/.cftunnel-publish-$id-$index" || return 1
		fi
		((index+=1))
	done
	# Do not retire backups until the entire selected set is coherent.
	for entry in "${entries[@]}"; do
		path="$(jq -r .path <<< "$entry")"; image="$(jq -c --arg side "$side" '.[$side]' <<< "$entry")"
		[[ "$(service_transaction_observe "$path")" == "$image" ]] || { service_error recovery_conflict; return 1; }
	done
	retired="${record%/*}/retired-$id"
	[[ ! -e "$retired" && ! -L "$retired" ]] || { service_error retirement_conflict; return 1; }
	mv -T -- "$txn" "$retired" || return 1
	sync -f "${record%/*}" || return 1
	# Directory was exhaustively checked above; do not remove unknown siblings.
	rm -r -- "$retired" || return 1
}

service_install_recover() {
	service_install_with_lock service_install_recover_locked
}

service_install_publish_locked() {
	service_transaction_locked || return 1
	local candidate="$1" payloads="$2" record directory stage="" txn id entry path before after kind value mode index=0 old='{"artifacts":[]}' artifact authority state
	record="$(service_install_record_path)" || exit 1
	directory="${record%/*}"; txn="$directory/transaction"
	service_install_record_validate "$candidate" || exit 1
	service_transaction_directory "$payloads" || exit 1
	command -v sync >/dev/null 2>&1 || { service_error durability_unavailable; exit 1; }
	if [[ -e "$record" || -L "$record" ]]; then
		service_install_record_validate "$record" || exit 1
		old="$(cat "$record")" || exit 1
	fi
	# Dropping ownership is a separate removal workflow, never an implicit update.
	jq -e --argjson old "$old" '([$old.artifacts[].path] - [.artifacts[].path] | length) == 0 and (.units == ($old.units // .units))' "$candidate" >/dev/null || { service_error ownership_drop; exit 1; }
	umask 077
	stage="$(mktemp -d "$directory/stage.XXXXXX")" || exit 1
	id="${stage##*.}"
	_finish_service_publication() {
		local rc=$?
		trap - EXIT HUP INT TERM
		if [[ -n "$stage" && -d "$stage" ]]; then rm -r -- "$stage" || rc=1; fi
		if [[ -e "$txn" || -L "$txn" ]]; then
			service_install_recover_locked || rc=1
		fi
		exit "$rc"
	}
	trap _finish_service_publication EXIT
	trap 'exit 130' HUP INT TERM
	printf '{"schema_version":1,"uid":%s,"id":"%s","entries":[]}\n' "$EUID" "$id" > "$stage/manifest.json"
	while IFS= read -r entry; do
		path="$(jq -r .path <<< "$entry")"; kind="$(jq -r .kind <<< "$entry")"; value="$(jq -r .value <<< "$entry")"
		before="$(service_transaction_observe "$path")" || exit 1
		authority="$(jq -c --arg path "$path" '.artifacts[] | select(.path == $path)' <<< "$old")"
		if [[ "$(jq -r .kind <<< "$before")" != absent ]]; then
			[[ -n "$authority" ]] || { service_error unmanaged_conflict; exit 1; }
			state="$(service_install_artifact_state "$path" "$(jq -r .kind <<< "$authority")" "$(jq -r .value <<< "$authority")")" || exit 1
			[[ "$state" == owned ]] || { service_error modified_artifact; exit 1; }
		fi
		mode=""; [[ "$kind" != file ]] || mode=600
		if [[ "$kind" == file && "$path" != "$CFTUNNEL_SERVICE_TEMPLATE" ]]; then mode=755; fi
		after="$(jq -cn --arg kind "$kind" --arg value "$value" --arg mode "$mode" '{kind:$kind,value:$value,mode:$mode}')"
		if [[ "$kind" == file ]]; then
			service_install_private_file "$payloads/$value" || exit 1
			[[ "$(service_transaction_digest "$payloads/$value")" == "$value" ]] || { service_error damaged_payload; exit 1; }
			cp -- "$payloads/$value" "$stage/$index.after" || exit 1
		fi
		if [[ "$(jq -r .kind <<< "$before")" == file ]]; then cp -- "$path" "$stage/$index.before" && chmod 600 "$stage/$index.before" || exit 1; fi
		artifact="$(jq -cn --arg path "$path" --argjson before "$before" --argjson after "$after" '{path:$path,before:$before,after:$after}')"
		jq --argjson entry "$artifact" '.entries += [$entry]' "$stage/manifest.json" > "$stage/manifest.next" && mv -T "$stage/manifest.next" "$stage/manifest.json" || exit 1
		((index+=1))
	done < <(jq -c '.artifacts[]' "$candidate")
	before="$(service_transaction_observe "$record")" || exit 1
	cp -- "$candidate" "$stage/$index.after" || exit 1
	if [[ "$(jq -r .kind <<< "$before")" == file ]]; then cp -- "$record" "$stage/$index.before" || exit 1; fi
	after="$(jq -cn --arg value "$(service_transaction_digest "$candidate")" '{kind:"file",value:$value,mode:"600"}')"
	artifact="$(jq -cn --arg path "$record" --argjson before "$before" --argjson after "$after" '{path:$path,before:$before,after:$after}')"
	jq --argjson entry "$artifact" '.entries += [$entry]' "$stage/manifest.json" > "$stage/manifest.next" && mv -T "$stage/manifest.next" "$stage/manifest.json" || exit 1
	# Backups and candidate bytes precede the durable intent, then live writes.
	sync -f "$stage" || exit 1
	mv -T -- "$stage" "$txn" || exit 1
	stage=""
	sync -f "$directory" || exit 1
	service_transaction_validate "$txn" || exit 1
	index=0
	while IFS= read -r entry; do
		path="$(jq -r .path <<< "$entry")"; before="$(jq -c .before <<< "$entry")"; after="$(jq -c .after <<< "$entry")"
		[[ "$(service_transaction_observe "$path")" == "$before" ]] || { service_error publication_conflict; exit 1; }
		service_safe_directory "${path%/*}" >/dev/null && mkdir -p -- "${path%/*}" || exit 1
		service_transaction_write "$path" "$after" "$txn/$index.after" "${path%/*}/.cftunnel-publish-$id-$index" || exit 1
		((index+=1))
	done < <(jq -c '.entries[]' "$txn/manifest.json")
	[[ "$index" == "$(jq -r '.entries | length' "$txn/manifest.json")" ]] || { service_error incomplete_publication; exit 1; }
	printf '%s\n' "$id" > "$txn/committed" || exit 1
	sync -f "$txn" || exit 1
	service_install_recover_locked || exit 1
	# Successful cleanup is complete before local variables leave scope.
	# An EXIT trap running after return cannot safely read those locals.
	trap - EXIT HUP INT TERM
	return 0
}

service_install_publish() {
	service_install_with_lock service_install_publish_locked "$@"
}
