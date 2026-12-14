#!/usr/bin/env bash
# Removes ":443" from idcs_endpoint on the identity-domain resources in this configuration's state.
#
# The OCI provider reads and updates those resources on the endpoint stored in state. Since
# December 2026 the Identity Domains API answers 401 on the ":443" endpoint, so plan fails while
# refreshing them. The module now uses the endpoint without the port. This script changes the
# stored endpoint to match. It changes nothing in OCI.
#
# Run it once, from the directory where you run terraform plan, after upgrading the module to
# v1.13.4 or later. It prints what it changes and asks before writing. The state as it was is kept
# in a backup file.
#
# Usage: strip-idcs-endpoint-port.sh [--yes]
set -euo pipefail

command -v terraform >/dev/null || { echo "terraform is not on PATH" >&2; exit 1; }
command -v jq >/dev/null || { echo "jq is not on PATH" >&2; exit 1; }

current=$(mktemp)
updated=$(mktemp)
trap 'rm -f "$current" "$updated"' EXIT
terraform state pull >"$current"

filter='.resources[]
  | select(.mode == "managed" and (.type | startswith("oci_identity_domains_")))
  | .instances[]
  | select(.attributes.idcs_endpoint // "" | endswith(":443"))'

changes=$(jq -r "[$filter] | length" "$current")
if [ "$changes" -eq 0 ]; then
  echo "No identity-domain resource in state has a \":443\" endpoint. Nothing to do."
  exit 0
fi

echo "These identity-domain resources will have \":443\" removed from idcs_endpoint:"
jq -r '.resources[]
  | select(.mode == "managed" and (.type | startswith("oci_identity_domains_")))
  | . as $r
  | .instances[]
  | select(.attributes.idcs_endpoint // "" | endswith(":443"))
  | "  \($r.module // "root").\($r.type).\($r.name)\(if .index_key == null then "" else "[\(.index_key | tojson)]" end): \(.attributes.idcs_endpoint)"' "$current"

if [ "${1:-}" != "--yes" ]; then
  read -r -p "Write the updated state? [y/N] " answer
  [ "$answer" = "y" ] || [ "$answer" = "Y" ] || { echo "State not changed."; exit 1; }
fi

jq '.serial += 1
  | (.resources[]
     | select(.mode == "managed" and (.type | startswith("oci_identity_domains_")))
     | .instances[]
     | select(.attributes.idcs_endpoint // "" | endswith(":443"))
     | .attributes.idcs_endpoint) |= sub(":443$"; "")' "$current" >"$updated"

backup="terraform.tfstate.before-idcs-port-strip.$(date +%Y%m%d%H%M%S).json"
[ -e "$backup" ] && { echo "$backup already exists, try again in a second" >&2; exit 1; }
cp "$current" "$backup"

terraform state push "$updated"
echo "Updated $changes resources. The state before the change is in $backup."
echo "Run terraform plan: it should no longer fail on the identity-domain resources."
