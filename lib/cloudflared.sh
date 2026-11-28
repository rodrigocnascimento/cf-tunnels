[[ -z "${_CFTUNNEL_CLOUDFLARED_LOADED:-}" ]] || return 0
_CFTUNNEL_CLOUDFLARED_LOADED=1

cloudflared() {
	local cert_path="$HOME_DIR/.cloudflared/cert.pem"
	if [[ -n "$ZONE" ]]; then
		cert_path="$HOME_DIR/.cloudflared/zones/$ZONE/cert.pem"
		verify_zone_credential_binding "$ZONE" "$cert_path" || return 1
	fi
	local tmpout rc
	tmpout=$(mktemp)
	"$CLOUDFLARED_BIN" --origincert "$cert_path" "$@" 2>"$tmpout"
	rc=$?
	grep -v -i '"outdated"' "$tmpout" >&2 || true
	rm -f "$tmpout"
	return $rc
}
