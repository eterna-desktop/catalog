#!/usr/bin/env bash
# Tests of the promotion scripts against local git repositories (07-plugins/13-promotion, section 7).
#
#   scripts/promote-test.sh
#
# Needs git, jq, tar, awk and grep -P, plus eterna-catalog (ETERNA_CATALOG), gitleaks (GITLEAKS)
# and a directory of SPDX licence texts (SPDX_TEXT_DIR, holding Apache-2.0.txt). Token-shaped test
# values are assembled at run time, so this file holds none.
set -uo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
promote=$here/promote.sh push=$here/promote-push.sh bump=$here/promote-bump.sh
export ETERNA_CATALOG=${ETERNA_CATALOG:-eterna-catalog}
export GITLEAKS=${GITLEAKS:-gitleaks}
: "${SPDX_TEXT_DIR:?set SPDX_TEXT_DIR to a directory holding Apache-2.0.txt}"
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
fails=() passes=()

# A dev repository: one file per recorded denylist entry, plus files that must survive.
make_source() { # dir
  local d=$1
  mkdir -p "$d" && git init -q -b main "$d"
  (
    cd "$d"
    mkdir -p .plans .workflows .references .prompts .documents .claude docs/x sub deep src
    for f in .plans/a.md .workflows/a .references/a .prompts/a .documents/a .claude/a CLAUDE.md \
             docs/x/handoff-1.md docs/handoff.md .env sub/.env.local a.key deep/b.pem; do echo x > "$f"; done
    echo "# Readme" > README.md
    echo "fn main() {}" > src/main.rs
    echo guide > docs/guide.md
    echo "a word like eterna-developer is allowed" > docs/notes.md
    git add -A
    git -c user.name=t -c user.email=t@example.invalid commit -q -m "fixture"
  )
}

config() { # file [forbid-strings TOML array]
  local forbid=${2-'["\\beterna-dev\\b", "github_''pat_"]'}
  cat > "$1" <<TOML
format = 1
repo = "fixture"
branch = "main"
license = "Apache-2.0"

[deny]
paths = [".plans/", ".workflows/", ".references/", ".prompts/", ".documents/", ".claude/",
  "CLAUDE.md", "docs/**/handoff*", "**/.env*", "**/*.key", "**/*.pem"]

[checks]
required-clean = ["no-denied-paths", "no-forbidden-strings", "no-secrets", "license-present", "license-compatible"]
forbid-strings = $forbid

[commit]
author = "Eterna <noreply@example.invalid>"
message = "Release {short}"
TOML
}

t() { # name; the test is the function t_<name>
  local name=$1 dir=$work/$1
  mkdir -p "$dir"
  if ( set -e; cd "$dir"; "t_$name" ) > "$dir/log" 2>&1; then
    passes+=("$name"); echo "ok    $name"
  else
    fails+=("$name"); echo "FAIL  $name"; sed 's/^/        /' "$dir/log" | tail -20
  fi
}

t_denylist_removes_every_path() {
  make_source src; config c.toml
  "$promote" src --config c.toml --out out > /dev/null
  kept=$(cd out/tree && find . -type f | sort)
  want=$(printf '%s\n' ./LICENSE ./README.md ./docs/guide.md ./docs/notes.md ./src/main.rs | sort)
  [ "$kept" = "$want" ] || { echo "kept: $kept"; return 1; }
  [ "$(cat out/status)" = pass ]
}

t_config_rejects_dropped_floor() {
  config good.toml
  "$ETERNA_CATALOG" promote-check good.toml > /dev/null
  sed 's/ ".claude\/",//' good.toml > dropped.toml
  if "$ETERNA_CATALOG" promote-check dropped.toml 2> err.txt; then return 1; fi
  grep -q '\.claude/' err.txt
  sed 's/^format = 1$//' good.toml > nofmt.toml
  if "$ETERNA_CATALOG" promote-check nofmt.toml 2> /dev/null; then return 1; fi
  { cat good.toml; printf '\n[extra]\nx = 1\n'; } > unknown.toml
  if "$ETERNA_CATALOG" promote-check unknown.toml 2> /dev/null; then return 1; fi
  # And promote.sh stops before it filters anything.
  make_source src
  rc=0; "$promote" src --config dropped.toml --out out > /dev/null 2>&1 || rc=$?
  [ "$rc" = 2 ] && [ ! -e out/tree ]
}

t_forbidden_string_fails() {
  make_source src; config c.toml
  echo "key id eterna-""dev-catalog-1" > src/leak.txt
  git -C src add -A && git -C src -c user.name=t -c user.email=t@example.invalid commit -q -m leak
  rc=0; "$promote" src --config c.toml --out out > /dev/null || rc=$?
  [ "$rc" = 1 ]
  grep -q 'leak.txt:1' out/report.md
  if grep -q 'catalog-1' out/report.md; then return 1; fi   # the report names path and line, not the text
  [ ! -e out/repo ]                                       # no commit was made
  # `eterna-developer` alone passes.
  make_source src2
  "$promote" src2 --config c.toml --out out2 > /dev/null
}

t_secret_scan_fails_and_hides_value() {
  make_source src; config c.toml '[]'
  tok="ghp_$(head -c 60 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' | head -c 36)"
  pem=$(head -c 240 /dev/urandom | base64 -w64)
  {
    echo "token = \"$tok\""
  } > src/token.txt
  { echo "-----BEGIN RSA PRIVATE KEY-----"; echo "$pem"; echo "-----END RSA PRIVATE KEY-----"; } > src/pem.txt
  git -C src add -A && git -C src -c user.name=t -c user.email=t@example.invalid commit -q -m secrets
  rc=0; "$promote" src --config c.toml --out out > stdout.txt || rc=$?
  [ "$rc" = 1 ]
  grep -q 'FAIL: no-secrets' out/report.md
  grep -q 'token.txt' out/report.md
  grep -q 'pem.txt' out/report.md
  if grep -qF "$tok" out/report.md stdout.txt; then return 1; fi
  if grep -qF "$(echo "$pem" | head -1)" out/report.md stdout.txt; then return 1; fi
}

t_squash_commit_shape() {
  make_source src; config c.toml
  "$promote" src --config c.toml --out out1 --version 1.0.0 > /dev/null
  r=out1/repo
  [ "$(git -C $r rev-list --count HEAD)" = 1 ]
  [ "$(git -C $r log -1 --format='%an <%ae>')" = "Eterna <noreply@example.invalid>" ]
  [ "$(git -C $r log -1 --format='%cn <%ce>')" = "Eterna <noreply@example.invalid>" ]
  msg=$(git -C $r log -1 --format=%B)
  printf '%s\n' "$msg" | grep -Eq '^Promoted-From: [0-9a-f]{40}$'
  printf '%s\n' "$msg" | grep -q '^Version: 1.0.0$'
  if printf '%s\n' "$msg" | grep -qi 'fixture'; then return 1; fi
  src_sha=$(git -C src rev-parse HEAD)
  printf '%s\n' "$msg" | grep -q "^Promoted-From: $src_sha$"
  # A second promotion on top: parent is the first commit, the tree is the filtered tree exactly.
  git -C src rm -q docs/guide.md && echo more >> README.md
  git -C src add -A && git -C src -c user.name=t -c user.email=t@example.invalid commit -q -m second
  "$promote" src --config c.toml --out out2 --base out1/repo > /dev/null
  r2=out2/repo
  [ "$(git -C $r2 rev-list --count HEAD)" = 2 ]
  [ "$(git -C $r2 rev-parse HEAD~1)" = "$(git -C $r rev-parse HEAD)" ]
  [ "$(git -C $r2 ls-tree -r --name-only HEAD | sort)" = "$(cd out2/tree && find . -type f | sed 's#^\./##' | sort)" ]
  if git -C $r2 ls-tree -r --name-only HEAD | grep -q guide.md; then return 1; fi
}

t_push_never_forces() {
  make_source src; config c.toml
  git init -q --bare -b main public.git
  "$promote" src --config c.toml --out out1 > /dev/null
  "$push" out1/repo "$PWD/public.git" main > /dev/null 2>&1
  first=$(git -C public.git rev-parse main)
  # Someone writes to the public repo outside promotion.
  git clone -q public.git other && echo x > other/outside.txt
  git -C other add -A && git -C other -c user.name=o -c user.email=o@example.invalid commit -q -m outside
  git -C other push -q origin main
  moved=$(git -C public.git rev-parse main)
  # A promotion built from the old head must be rejected, and the target left alone.
  echo more >> src/README.md
  git -C src add -A && git -C src -c user.name=t -c user.email=t@example.invalid commit -q -m second
  "$promote" src --config c.toml --out out2 --base out1/repo > /dev/null
  rc=0; "$push" out2/repo "$PWD/public.git" main > /dev/null 2>&1 || rc=$?
  [ "$rc" != 0 ]
  [ "$(git -C public.git rev-parse main)" = "$moved" ]
  [ "$moved" != "$first" ]
}

t_catalog_bump_names_public_sha() {
  mkdir -p cat/plugins && git init -q -b main cat
  printf 'id = "a.b"\nrepo = "o/n"\nrev = "%s"\ntier = "official"\nchannels = ["stable"]\n' "$(printf '0%.0s' {1..40})" > cat/plugins/a.b.toml
  echo "featured" > cat/featured.json
  git -C cat add -A && git -C cat -c user.name=t -c user.email=t@example.invalid commit -q -m init
  pub=$(printf 'ab%.0s' {1..20})
  "$bump" cat a.b "$pub"
  [ "$(git -C cat diff --name-only)" = plugins/a.b.toml ]
  grep -q "^rev = \"$pub\"$" cat/plugins/a.b.toml
  [ "$(git -C cat diff --numstat | cut -f1,2)" = "$(printf '1\t1')" ]
  if "$bump" cat a.b not-a-sha 2> /dev/null; then return 1; fi
}

for name in denylist_removes_every_path config_rejects_dropped_floor forbidden_string_fails \
            secret_scan_fails_and_hides_value squash_commit_shape push_never_forces \
            catalog_bump_names_public_sha; do
  t "$name"
done
echo
echo "${#passes[@]} passed, ${#fails[@]} failed"
[ ${#fails[@]} -eq 0 ]
