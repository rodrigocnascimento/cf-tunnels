#!/bin/bash
set -euo pipefail

# Packaged connector entry point. Never sources interactive shell startup files.
export PATH=/usr/bin:/bin
unset CDPATH
launcher_root="$(dirname "$(dirname "$(readlink -f -- "${BASH_SOURCE[0]}")")")" || exit 78
for launcher_module in common zone service service-install service-launcher; do
	source "$launcher_root/lib/$launcher_module.sh" || exit 78
done
[[ $# == 1 ]] || { service_error invalid_launcher_arguments; exit 78; }
if service_launcher_run "$1" "$launcher_root"; then
	exit 0
else
	launcher_status=$?
	[[ "$launcher_status" != 75 ]] || exit 75
	exit 78
fi
