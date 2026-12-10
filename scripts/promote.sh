#!/usr/bin/env bash
# Filter a dev checkout into a promotable tree, check it, and squash it into one commit
# (07-plugins/13-promotion). Nothing here pushes; scripts/promote-push.sh does.
#
#   promote.sh <source-dir> --config <.promote.toml> --out <dir>
#              [--base <public-checkout-or-url>] [--message <text>] [--version <v>]
#
# <source-dir> is a clean git checkout of the dev repository at the commit to promote.
# Writes into <out>:
#   tree/       the filtered tree, exactly what the commit contains
#   report.md   counts and check results (paths, rules and line numbers; never matched text)
#   repo/       a git repository holding the squash commit (only when every check passed)
#   status      `pass`, `fail` or `nochange`
#
# Exit: 0 pass or nochange, 1 a check failed, 2 bad usage or config.
# Tools: git, jq, tar, awk, grep -P, eterna-catalog (ETERNA_CATALOG), gitleaks (GITLEAKS).
# SPDX_TEXT_DIR is a directory holding <spdx-id>.txt licence texts, used when the tree has no LICENSE.
set -euo pipefail

catalog=${ETERNA_CATALOG:-eterna-catalog}
gitleaks=${GITLEAKS:-gitleaks}
spdx=${SPDX_TEXT_DIR:-}
src= config= out= base= message= version=

die() { echo "promote: $*" >&2; exit 2; }
while [ $# -gt 0 ]; do
  case $1 in
    --config) config=$2; shift 2 ;;
    --out) out=$2; shift 2 ;;
    --base) base=$2; shift 2 ;;
    --message) message=$2; shift 2 ;;
    --version) version=$2; shift 2 ;;
    -h|--help) sed -n '2,19p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
    -*) die "unknown argument: $1" ;;
    *) [ -z "$src" ] || die "one source directory only"; src=$1; shift ;;
  esac
done
[ -d "$src/.git" ] || [ -f "$src/.git" ] || die "source must be a git checkout"
[ -f "$config" ] || die "--config is required"
[ -n "$out" ] || die "--out is required"
src=$(cd "$src" && pwd)

# 1. The config, strictly. Refuses unknown keys, a missing format and a dropped denylist entry.
cfg=$("$catalog" promote-check "$config") || exit 2
get() { printf '%s\n' "$cfg" | awk -F'\t' -v k="$1" '$1 == k { print substr($0, length(k) + 2) }'; }
branch=$(get branch); license=$(get license); author=$(get author)
[ -n "$message" ] || message=$(get message)

rm -rf "$out"; mkdir -p "$out"
out=$(cd "$out" && pwd)
tree=$out/tree report=$out/report.md
mkdir -p "$tree"

sha=$(git -C "$src" rev-parse HEAD)
short=${sha:0:12}
message=${message//\{short\}/$short}
full_message=$message$'\n\n'"Promoted-From: $sha"
[ -z "$version" ] || full_message+=$'\n'"Version: $version"

failed=0
: > "$report"
say() { printf '%s\n' "$*" >> "$report"; }
section() { # name, status, then the hit lines on stdin
  local name=$1 status=$2 hits
  hits=$(cat)
  if [ "$status" = ok ]; then say "- ok: $name"; else say "- FAIL: $name"; failed=1; fi
  [ -z "$hits" ] || printf '%s\n' "$hits" | sed 's/^/    /' >> "$report"
}

[ -z "$(git -C "$src" status --porcelain)" ] || die "the source checkout is not clean"

# 2. Filter: tracked files only, minus the denylist and the dev-side config itself.
specs=(. ":(exclude).promote.toml")
while IFS= read -r p; do
  case $p in
    */) specs+=(":(exclude)${p%/}") ;;
    *) specs+=(":(exclude,glob)$p") ;;
  esac
done < <(get deny)

tracked=$(git -C "$src" ls-files -z | tr -cd '\0' | wc -c)
if git -C "$src" ls-files -s | grep -q '^160000'; then
  submodules=1
else
  submodules=0
fi
git -C "$src" ls-files -z -- "${specs[@]}" | tar -C "$src" --null -T - -cf - | tar -C "$tree" -xf -

# 3. License.
if ! find "$tree" -maxdepth 1 \( -iname 'LICENSE*' -o -iname 'COPYING*' \) | grep -q .; then
  if [ -n "$spdx" ] && [ -f "$spdx/$license.txt" ]; then
    cp "$spdx/$license.txt" "$tree/LICENSE"
    added_license=1
  else
    added_license=0
  fi
else
  added_license=0
fi

files=$(find "$tree" \( -type f -o -type l \) | wc -l)
say "# Promotion report"
say ""
say "- source commit: \`$sha\`"
say "- tracked files in the source: $((tracked))"
say "- files in the promoted tree: $files"
say "- files removed by the denylist: $((tracked - files + added_license))"
[ "$added_license" = 0 ] || say "- LICENSE added: $license"
say ""
say "## Checks"

# The checks run through a throwaway git directory so pathspec and grep behave as git does.
gd=$out/.check.git
git --git-dir="$gd" init -q
g() { git --git-dir="$gd" --work-tree="$tree" "$@"; }
g add -A -f

# no-submodules
if [ "$submodules" = 1 ]; then section "no submodules" fail <<<"the source has a submodule pointer"; else section "no submodules" ok </dev/null; fi

# no-denied-paths
hits=
while IFS= read -r p; do
  q=${p%/}
  if [ "$q" != "$p" ]; then
    h=$(g ls-files -- ":(glob)$q" ":(glob)$q/**" || true)
  else
    h=$(g ls-files -- ":(glob)$p" || true)
  fi
  [ -z "$h" ] || hits+=$h$'\n'
done < <(get deny)
if [ -n "$hits" ]; then section "no-denied-paths" fail <<<"$hits"; else section "no-denied-paths" ok </dev/null; fi

# no-forbidden-strings: path and line only, never the line's text
hits=; i=0
while IFS= read -r re; do
  i=$((i + 1))
  h=$(g grep -I -n -P -e "$re" -- . | cut -d: -f1,2 | sed "s/\$/  (forbid-strings #$i)/" || true)
  [ -z "$h" ] || hits+=$h$'\n'
  if printf '%s' "$full_message" | grep -q -P -e "$re"; then hits+="commit message  (forbid-strings #$i)"$'\n'; fi
done < <(get forbid)
if [ -n "$hits" ]; then section "no-forbidden-strings" fail <<<"$hits"; else section "no-forbidden-strings" ok </dev/null; fi

# no-secrets: gitleaks by path, rule and line, with the match redacted and discarded
rpt=$out/.gitleaks.json
"$gitleaks" dir "$tree" --no-banner --redact --exit-code 0 --report-format json --report-path "$rpt" >/dev/null 2>&1 \
  || section "no-secrets" fail <<<"gitleaks failed to run"
if [ -f "$rpt" ]; then
  allow=$(get allow | jq -R . | jq -s .)
  hits=$(jq -r --arg root "$tree/" --argjson allow "$allow" \
    '.[] | (.File | ltrimstr($root)) as $f | select(($allow | index($f)) | not) | "\($f):\(.StartLine)  (\(.RuleID))"' "$rpt")
  rm -f "$rpt"
  if [ -n "$hits" ]; then section "no-secrets" fail <<<"$hits"; else section "no-secrets" ok </dev/null; fi
fi

# no files over 50 MB
big=$(cd "$tree" && find . -type f -size +50M | sed 's#^\./##')
if [ -n "$big" ]; then section "no file over 50 MB" fail <<<"$big"; else section "no file over 50 MB" ok </dev/null; fi

# license-present, license-compatible
if find "$tree" -maxdepth 1 \( -iname 'LICENSE*' -o -iname 'COPYING*' \) | grep -q .; then
  section "license-present" ok </dev/null
else
  section "license-present" fail <<<"no LICENSE and no text for $license (set SPDX_TEXT_DIR)"
fi
case $license in
  GPL-3.0*|AGPL-3.0*) section "license-compatible" ok </dev/null ;;
  *)
    hits=$(g grep -I -n -o -P 'SPDX-License-Identifier:\s*\K[A-Za-z0-9.+-]+' -- . \
      | awk -F: -v own="$license" '
          $3 != own && $3 !~ /^(MIT|BSD-2-Clause|BSD-3-Clause|ISC|Apache-2\.0|0BSD|Unlicense|CC0-1\.0)$/ { print $1 ":" $2 "  (" $3 ")" }' || true)
    if [ -n "$hits" ]; then
      section "license-compatible" fail <<<"$hits"$'\n'"(files marked with a licence that $license cannot carry; see 13-promotion, Open points)"
    else
      section "license-compatible" ok </dev/null
    fi
    ;;
esac
rm -rf "$gd"

say ""
if [ "$failed" = 1 ]; then
  say "Result: FAIL. No commit was created."
  echo fail > "$out/status"
  cat "$report"
  exit 1
fi

# 4. Squash: one commit; its parent is the public head when there is one.
name=${author% <*}; email=${author#*<}; email=${email%>}
export GIT_AUTHOR_NAME=$name GIT_AUTHOR_EMAIL=$email GIT_COMMITTER_NAME=$name GIT_COMMITTER_EMAIL=$email
repo=$out/repo
if [ -n "$base" ] && git clone -q --branch "$branch" "$base" "$repo" 2>/dev/null; then
  git -C "$repo" rm -rq --ignore-unmatch -- . >/dev/null
  cp -a "$tree"/. "$repo"/
else
  rm -rf "$repo"
  git init -q -b "$branch" "$repo"
  cp -a "$tree"/. "$repo"/
fi
git -C "$repo" add -A -f
if [ -n "$(git -C "$repo" rev-parse -q --verify HEAD 2>/dev/null || true)" ] && git -C "$repo" diff --cached --quiet; then
  say "Result: PASS. The public tree is already identical; nothing to promote."
  echo nochange > "$out/status"
  cat "$report"
  exit 0
fi
git -C "$repo" -c commit.gpgsign=false commit -q -m "$full_message"
new=$(git -C "$repo" rev-parse HEAD)
say "Result: PASS."
say ""
say "## Commit"
say "- new commit: \`$new\`"
say "- parents: $(git -C "$repo" rev-list --parents -n 1 HEAD | wc -w | awk '{print $1 - 1}')"
say "- trailers: \`Promoted-From: $sha\`${version:+, \`Version: $version\`}"
echo pass > "$out/status"
cat "$report"
