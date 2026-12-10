#!/usr/bin/env bash
# Point a catalog entry at a promoted commit: edits only `rev` in plugins/<id>.toml.
#
#   promote-bump.sh <catalog-checkout> <plugin-id> <public-commit-sha>
#
# The sha is the commit in the public repository (the public build checks that out), never the
# dev sha. The workflow opens the pull request; this script only edits the file.
set -euo pipefail

dir=${1:?usage: promote-bump.sh <catalog-checkout> <plugin-id> <sha>}
id=${2:?plugin id}
sha=${3:?public commit sha}

[[ $sha =~ ^[0-9a-f]{40}$ ]] || { echo "promote-bump: sha must be 40 lowercase hex characters" >&2; exit 2; }
[[ $id =~ ^[A-Za-z0-9._-]+$ ]] || { echo "promote-bump: bad plugin id" >&2; exit 2; }
file=$dir/plugins/$id.toml
[ -f "$file" ] || { echo "promote-bump: no $file" >&2; exit 2; }
[ "$(grep -c '^rev = ' "$file")" = 1 ] || { echo "promote-bump: $file must have exactly one rev line" >&2; exit 2; }
sed -i "s/^rev = .*/rev = \"$sha\"/" "$file"
