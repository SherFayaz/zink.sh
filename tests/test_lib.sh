#!/usr/bin/env bash
# Unit tests for zink's pure logic. No root, no server needed.
#   bash tests/test_lib.sh
# shellcheck disable=SC2016  # single quotes are deliberate: these are literal test inputs
set -Eeuo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

export ZINK_SOURCE_ONLY=1 ZINK_NO_RUNUSER=1
export ZINK_ETC="$WORK/etc" ZINK_HOME="$WORK/home" ZINK_VAR="$WORK/var" ZINK_RUN="$WORK/run"
export ZINK_CORES=4 ZINK_RAM_MB=8192
# shellcheck disable=SC1091
source "$ROOT/zink"
set +e   # tests report their own failures

PASS=0; FAIL=0
ok()   { PASS=$((PASS+1)); printf '  ok   %s\n' "$1"; }
bad()  { FAIL=$((FAIL+1)); printf '  FAIL %s\n       got: %s\n  expected: %s\n' "$1" "$2" "$3"; }
eq()   { if [[ $2 == "$3" ]]; then ok "$1"; else bad "$1" "$2" "$3"; fi; }
has()  { if [[ $2 == *"$3"* ]]; then ok "$1"; else bad "$1" "$2" "contains: $3"; fi; }
lacks(){ if [[ $2 != *"$3"* ]]; then ok "$1"; else bad "$1" "$2" "must not contain: $3"; fi; }

echo "calc_tune"
eq "4 cores / 8G, 1 instance (2*cores+1)" "$(calc_tune 4 8192 1 1)"  "9 2 1073741824 1342177280"
eq "workers capped by memory"      "$(calc_tune 16 4096 1 1)" "5 1 1073741824 1342177280"
eq "2G box: 512M soft limit, 1433M/256M=5 workers" "$(calc_tune 2 2048 1 1)" "5 1 536870912 671088640"
eq "many instances shrink budget"  "$(calc_tune 8 16384 4 1)"  "5 1 1073741824 1342177280"
eq "non-production capped at 2"    "$(calc_tune 8 16384 1 0)" "2 1 1073741824 1342177280"
eq "never below 2 workers"         "$(calc_tune 1 512 3 1)"   "2 1 536870912 671088640"

echo "validate_name"
( validate_name "mysite" ) 2>/dev/null; eq "accepts mysite" "$?" "0"
( validate_name "my-site-2" ) 2>/dev/null; eq "accepts my-site-2" "$?" "0"
( validate_name "Bad" ) 2>/dev/null; eq "rejects uppercase" "$?" "1"
( validate_name "a" ) 2>/dev/null; eq "rejects too short" "$?" "1"
( validate_name "x_y" ) 2>/dev/null; eq "rejects underscore" "$?" "1"
( validate_name "trail-" ) 2>/dev/null; eq "rejects trailing dash" "$?" "1"
( validate_name '$(id)' ) 2>/dev/null; eq "rejects shell metacharacters" "$?" "1"

echo "py_for_version"
eq "16.0 -> 3.10" "$(py_for_version 16.0)" "3.10"
eq "17.0 -> 3.10" "$(py_for_version 17.0)" "3.10"
eq "18.0 -> 3.11" "$(py_for_version 18.0)" "3.11"
( py_for_version 15.0 ) >/dev/null 2>&1; eq "rejects 15.0" "$?" "1"

echo "state + instance loading"
mkdir -p "$ZINK_ETC/instances" "$ZINK_VAR" "$ZINK_RUN"
state_set demo VERSION 17.0
state_set demo PORT 8100
state_set demo GEVENT_PORT 8101
state_set demo PRODUCTION 1
state_set demo MASTER_PW 'p@ss w"ord$1'
state_set demo PORT 8110
load_instance demo
eq "state upsert replaces value" "$PORT" "8110"
eq "special characters survive round-trip" "$MASTER_PW" 'p@ss w"ord$1'
eq "derived user" "$IUSER" "odoo-demo"
eq "derived db" "$IDB" "demo"
eq "no duplicate keys in state file" "$(grep -c '^PORT=' "$ZINK_ETC/instances/demo.conf")" "1"
eq "state file is private" "$(stat -c %a "$ZINK_ETC/instances/demo.conf")" "600"

echo "addons path ordering + conf rendering"
mkdir -p "$IDIR/repos/custom" "$IDIR/repos/ent" "$IDIR/repos/oca/addons" "$IDIR/odoo/addons" "$IDIR/odoo/odoo/addons"
cat > "$(inst_repos demo)" <<'EOF'
custom|git@github.com:acme/custom.git|17.0||private
oca|https://github.com/OCA/web.git|17.0|addons|
ent|git@github.com:odoo/enterprise.git|17.0||enterprise,private
missing|https://github.com/x/missing.git|17.0||
EOF
ap=$(build_addons_path)
eq "enterprise first, then repos, then core; missing dirs skipped" "$ap" \
  "$IDIR/repos/ent,$IDIR/repos/custom,$IDIR/repos/oca/addons,$IDIR/odoo/addons,$IDIR/odoo/odoo/addons"

cat > "$(inst_over demo)" <<'EOF'
# comment
workers = 3
limit_memory_hard = 999
http_port = 1
admin_passwd = hacked
EOF
render_conf 2>"$WORK/render.err"
rendered=$(cat "$IDIR/odoo.conf")
has "override applied"            "$rendered" "workers = 3"
has "override applied (hard)"     "$rendered" "limit_memory_hard = 999"
has "managed http_port wins"      "$rendered" "http_port = 8110"
lacks "locked http_port override ignored" "$rendered" "http_port = 1"
has "master password not overridable" "$rendered" 'admin_passwd = p@ss w"ord$1'
lacks "attacker admin_passwd ignored" "$rendered" "hacked"
has "warns about locked keys"     "$(cat "$WORK/render.err")" "ignoring zink-managed key"
has "proxy mode on"               "$rendered" "proxy_mode = True"
has "db manager hidden"           "$rendered" "list_db = False"
has "dbfilter pinned"             "$rendered" 'dbfilter = ^demo$'
has "gevent_port for 17.0"        "$rendered" "gevent_port = 8101"
eq  "keys written once"           "$(grep -c '^workers' "$IDIR/odoo.conf")" "1"

state_set old VERSION 16.0; state_set old PORT 8120; state_set old GEVENT_PORT 8121; state_set old MASTER_PW x
load_instance old; mkdir -p "$IDIR"; render_conf 2>/dev/null
has "longpolling_port for 16.0" "$(cat "$IDIR/odoo.conf")" "longpolling_port = 8121"

echo "changed_modules"
load_instance demo
R="$WORK/gitrepo"; mkdir -p "$R"
git -C "$R" init -q
git -C "$R" config user.email t@t; git -C "$R" config user.name t
mkdir -p "$R/mod_a/models" "$R/mod_b" "$R/group/mod_c" "$R/docs"
for m in mod_a mod_b group/mod_c; do echo "{}" > "$R/$m/__manifest__.py"; done
echo x > "$R/mod_a/models/a.py"; echo x > "$R/mod_b/b.py"; echo x > "$R/group/mod_c/c.py"; echo x > "$R/docs/readme.md"
git -C "$R" add -A; git -C "$R" commit -qm one
OLD=$(git -C "$R" rev-parse HEAD)
echo y >> "$R/mod_a/models/a.py"; echo y >> "$R/group/mod_c/c.py"; echo y >> "$R/docs/readme.md"
git -C "$R" commit -qam two
NEW=$(git -C "$R" rev-parse HEAD)
eq "finds only touched modules (nested + deep paths, ignores docs)" "$(changed_modules "$R" "$OLD" "$NEW")" "mod_a,mod_c"
eq "no changes -> empty" "$(changed_modules "$R" "$NEW" "$NEW")" ""
git -C "$R" rm -rq mod_b; git -C "$R" commit -qm three
NEWER=$(git -C "$R" rev-parse HEAD)
eq "deleted module is not upgraded" "$(changed_modules "$R" "$NEW" "$NEWER")" ""

echo "is_locked"
is_locked addons_path; eq "addons_path locked" "$?" "0"
is_locked workers;     eq "workers not locked" "$?" "1"

echo "webhook matching"
mkdir -p "$ZINK_ETC/instances"
printf 'custom|git@github.com:acme/custom.git|main||private\n' > "$ZINK_ETC/instances/prod.repos"
printf 'custom|https://github.com/acme/custom|dev||\n'          > "$ZINK_ETC/instances/stg.repos"
printf 'other|https://github.com/acme/other.git|main||\n'       > "$ZINK_ETC/instances/zzz.repos"
out=$(ZINK_ETC="$ZINK_ETC" python3 - <<PY
import importlib.util, os
spec = importlib.util.spec_from_file_location("hook", "$ROOT/zink-webhook.py")
m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
urls = ["https://github.com/Acme/Custom.git", "git@github.com:acme/custom.git"]
print(",".join(m.targets(urls, "main")))
print(",".join(m.targets(urls, "dev")))
print(",".join(m.targets(urls, "nope")) or "none")
print(m.verify(b"s3cret", b"{}", "sha256=" + __import__("hmac").new(b"s3cret", b"{}", "sha256").hexdigest()))
print(m.verify(b"s3cret", b"{}", "sha256=deadbeef"))
print(m.norm("ssh://git@github.com/o/r.git"), m.norm("git@gitlab.com:o/r.git"), m.norm("HTTPS://GitHub.com/o/r/"))
PY
)
eq "push to main -> prod only"      "$(sed -n 1p <<<"$out")" "prod"
eq "push to dev -> stg only"        "$(sed -n 2p <<<"$out")" "stg"
eq "unknown branch -> nothing"      "$(sed -n 3p <<<"$out")" "none"
eq "valid HMAC accepted"            "$(sed -n 4p <<<"$out")" "True"
eq "bad HMAC rejected"              "$(sed -n 5p <<<"$out")" "False"
eq "url normalisation"              "$(sed -n 6p <<<"$out")" "github.com/o/r gitlab.com/o/r github.com/o/r"

echo
echo "passed: $PASS  failed: $FAIL"
[[ $FAIL -eq 0 ]]
