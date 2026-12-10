#!/usr/bin/env bash
# Push the squash commit made by promote.sh to the public repository. Fast-forward only: this
# script never forces, and a rejected push is a failure to investigate (the public repo was
# written to outside promotion).
#
#   promote-push.sh <repo-dir> <url> <branch>
#
# For an https URL the token is read from PROMOTE_TOKEN through a credential helper, so it is
# never on a command line or in the URL. A file:// or local path needs none (tests).
set -euo pipefail

repo=${1:?usage: promote-push.sh <repo-dir> <url> <branch>}
url=${2:?url}
branch=${3:?branch}

helper=()
if [ -n "${PROMOTE_TOKEN:-}" ]; then
  helper=(-c "credential.helper=!f() { echo username=x-access-token; echo password=\$PROMOTE_TOKEN; }; f")
fi
exec git -C "$repo" "${helper[@]}" push "$url" "HEAD:refs/heads/$branch"
