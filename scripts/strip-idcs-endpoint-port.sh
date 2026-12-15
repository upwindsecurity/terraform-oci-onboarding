#!/usr/bin/env bash
# Removes ":443" from idcs_endpoint on this module's identity-domain resources in state.
#
# The OCI provider reads and updates those resources on the endpoint stored in state. Since
# December 2026 the Identity Domains API answers 401 on the ":443" endpoint, so plan fails while
# refreshing them. The module now uses the endpoint without the port. This script changes the
# stored endpoint to match. It changes nothing in OCI.
#
# Only resources inside the given module are changed. An identity-domain resource you manage
# outside this module still has ":443" in its config, so stripping it from state would make plan
# replace it. The script lists those and leaves them alone.
#
# Run it once, from the directory where you run terraform plan, after upgrading the module to
# v1.13.4 or later. It prints what it changes and asks before writing. The state as it was is kept
# in a backup file, readable only by you.
#
# Usage: strip-idcs-endpoint-port.sh <module address> [--yes]
#   <module address> is the address of this module in your configuration, e.g. module.upwind.
#   Find it with: terraform state list | grep oci_identity_domains_app
set -euo pipefail

usage="Usage: $0 <module address> [--yes], e.g. $0 module.upwind"
module="${1:-}"
case "$module" in
  module.*) ;;
  *) echo "$usage" >&2; exit 2 ;;
esac
yes="${2:-}"

command -v terraform >/dev/null || { echo "terraform is not on PATH" >&2; exit 1; }
command -v jq >/dev/null || { echo "jq is not on PATH" >&2; exit 1; }

umask 077
current=$(mktemp)
updated=$(mktemp)
trap 'rm -f "$current" "$updated"' EXIT
terraform state pull >"$current"

# $in selects resources inside the module, so a nested module such as module.upwind.module.iam
# matches module.upwind.
with_port='.mode == "managed"
  and (.type | startswith("oci_identity_domains_"))
  and any(.instances[]; .attributes.idcs_endpoint // "" | endswith(":443"))'
in_module='(.module // "") as $m | $m == $mod or ($m | startswith($mod + "."))'
list='. as $r
  | .instances[]
  | select(.attributes.idcs_endpoint // "" | endswith(":443"))
  | "  \($r.module // "root").\($r.type).\($r.name)\(if .index_key == null then "" else "[\(.index_key | tojson)]" end): \(.attributes.idcs_endpoint)"'

outside=$(jq -r --arg mod "$module" ".resources[] | select(($with_port) and (($in_module) | not)) | $list" "$current")
if [ -n "$outside" ]; then
  echo "Skipping these identity-domain resources, which are outside $module:"
  echo "$outside"
fi

inside=$(jq -r --arg mod "$module" ".resources[] | select(($with_port) and ($in_module)) | $list" "$current")
if [ -z "$inside" ]; then
  echo "No identity-domain resource in $module has a \":443\" endpoint in state. Nothing to do."
  exit 0
fi
changes=$(printf '%s\n' "$inside" | wc -l | tr -d ' ')

echo "These identity-domain resources in $module will have \":443\" removed from idcs_endpoint:"
echo "$inside"

if [ "$yes" != "--yes" ]; then
  if [ ! -t 0 ]; then
    echo "Not running in a terminal, so the script can't ask. Run it with --yes to write the state." >&2
    echo "State not changed." >&2
    exit 1
  fi
  read -r -p "Write the updated state? [y/N] " answer || answer=
  [ "$answer" = "y" ] || [ "$answer" = "Y" ] || { echo "State not changed."; exit 1; }
fi

jq --arg mod "$module" '.serial += 1
  | (.resources[]
     | select(('"$with_port"') and ('"$in_module"'))
     | .instances[]
     | select(.attributes.idcs_endpoint // "" | endswith(":443"))
     | .attributes.idcs_endpoint) |= sub(":443$"; "")' "$current" >"$updated"

backup="terraform.tfstate.before-idcs-port-strip.$(date +%Y%m%d%H%M%S).json"
[ -e "$backup" ] && { echo "$backup already exists, try again in a second" >&2; exit 1; }
cp "$current" "$backup"

terraform state push "$updated"
echo "Updated $changes resources. The state before the change is in $backup."
echo "The backup holds secrets in plain text, including the OAuth client secret. Delete it, or move"
echo "it somewhere safe, once terraform plan works."
echo "Run terraform plan: it should no longer fail on the identity-domain resources."
