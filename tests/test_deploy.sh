#!/usr/bin/env bash
# Integration test for `zink deploy` / rollback logic against a local git remote.
# systemctl, curl, uv and Odoo itself are replaced by stubs, so no server is needed.
#   bash tests/test_deploy.sh
set -Eeuo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
W=$(mktemp -d)
trap 'rm -rf "$W"' EXIT

export ZINK_SOURCE_ONLY=1 ZINK_NO_RUNUSER=1 ZINK_CORES=2 ZINK_RAM_MB=4096
export ZINK_ETC="$W/etc" ZINK_HOME="$W/home" ZINK_VAR="$W/var" ZINK_RUN="$W/run" ZINK_BACKUPS="$W/bk"

# ---- stubs -------------------------------------------------------------
mkdir -p "$W/bin" "$ZINK_HOME/tool/bin" "$ZINK_RUN"
cat > "$W/bin/systemctl" <<EOF
#!/bin/sh
case "\$1" in
  is-active) [ -f "$W/active" ] ;;
  stop) rm -f "$W/active" ;;
  start|restart) touch "$W/active" ;;
  *) : ;;
esac
EOF
cat > "$W/bin/curl" <<EOF
#!/bin/sh
[ ! -f "$W/unhealthy" ]
EOF
cat > "$ZINK_HOME/tool/bin/uv" <<EOF
#!/bin/sh
echo "uv \$*" >> "$W/uv.log"
EOF
chmod +x "$W/bin/systemctl" "$W/bin/curl" "$ZINK_HOME/tool/bin/uv"
export PATH="$W/bin:$PATH"

# shellcheck disable=SC1091
source "$ROOT/zink"
set +e

PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); printf '  ok   %s\n' "$1"; }
bad() { FAIL=$((FAIL+1)); printf '  FAIL %s\n       got: %s\n  expected: %s\n' "$1" "$2" "$3"; }
eq()  { if [[ $2 == "$3" ]]; then ok "$1"; else bad "$1" "$2" "$3"; fi; }
has() { if [[ $2 == *"$3"* ]]; then ok "$1"; else bad "$1" "$2" "contains: $3"; fi; }
lacks() { if [[ $2 != *"$3"* ]]; then ok "$1"; else bad "$1" "$2" "must not contain: $3"; fi; }

# ---- fixture: instance + remote ----------------------------------------
REMOTE="$W/remote.git"; WC="$W/wc"
git init -q --bare -b main "$REMOTE"
git clone -q "$REMOTE" "$WC" 2>/dev/null
git -C "$WC" config user.email t@t; git -C "$WC" config user.name t
mkdir -p "$WC/mod_a" "$WC/mod_b"
echo "{}" > "$WC/mod_a/__manifest__.py"; echo "{}" > "$WC/mod_b/__manifest__.py"
echo v1 > "$WC/mod_a/a.py"; echo v1 > "$WC/mod_b/b.py"; echo "lxml" > "$WC/requirements.txt"
git -C "$WC" add -A; git -C "$WC" commit -qm c1; git -C "$WC" push -q origin HEAD:main
push() { echo "$2" >> "$WC/$1"; git -C "$WC" commit -qam "$3"; git -C "$WC" push -q origin HEAD:main; }

state_set demo VERSION 17.0; state_set demo PORT 8100; state_set demo GEVENT_PORT 8101
state_set demo PRODUCTION 0;  state_set demo RUNNING 1; state_set demo MASTER_PW x
state_set demo ADMIN_PW y
load_instance demo
mkdir -p "$IDIR/odoo/addons" "$IDIR/odoo/odoo/addons" "$IDIR/venv/bin" "$IDIR/repos" "$IDIR/keys"
echo "requests" > "$IDIR/odoo/requirements.txt"; : > "$IDIR/odoo/odoo-bin"
cat > "$IDIR/venv/bin/python" <<EOF
#!/bin/sh
echo "\$*" >> "$W/odoo.log"
if [ -f "$W/fail_upgrade" ]; then case " \$* " in *" -u "*) exit 1;; esac; fi
exit 0
EOF
chmod +x "$IDIR/venv/bin/python"
echo "custom|file://$REMOTE|main||" > "$(inst_repos demo)"
touch "$W/active"
sync_target custom "$IDIR/repos/custom" "file://$REMOTE" main "" || { echo "fixture clone failed"; exit 2; }
render_conf 2>/dev/null
req_hash > "$IDIR/.reqhash"
: > "$W/odoo.log"; : > "$W/uv.log"
run_deploy() { ( cmd_deploy "$@" ) 2>&1; }
head_sha() { git -C "$IDIR/repos/custom" rev-parse HEAD; }

echo "deploy: only the changed module is upgraded"
push mod_a/a.py v2 c2
C2=$(git -C "$WC" rev-parse HEAD)
out=$(run_deploy demo); rc=$?
eq  "deploy succeeds" "$rc" "0"
eq  "checkout moved to new commit" "$(head_sha)" "$C2"
has "upgrades mod_a" "$(cat "$W/odoo.log")" "-u mod_a --stop-after-init"
lacks "does not upgrade untouched mod_b" "$(cat "$W/odoo.log")" "mod_b"
lacks "never runs a blanket -u all" "$(cat "$W/odoo.log")" "-u all"
has "runs maintenance upgrade without workers" "$(cat "$W/odoo.log")" "--workers=0"
eq  "service running again" "$([ -f "$W/active" ] && echo yes || echo no)" "yes"
eq  "no dependency reinstall when requirements unchanged" "$(wc -l < "$W/uv.log" | tr -d ' ')" "0"
load_instance demo
eq "LAST_DEPLOY recorded" "$([[ -n $LAST_DEPLOY ]] && echo set || echo empty)" "set"
has "reports upgraded modules" "$out" "upgraded: mod_a"

echo "deploy: no-op when nothing changed"
: > "$W/odoo.log"
out=$(run_deploy demo); rc=$?
eq  "exit 0" "$rc" "0"
has "says up to date" "$out" "already up to date"
eq  "Odoo not touched" "$(wc -c < "$W/odoo.log" | tr -d ' ')" "0"

echo "deploy: dependency change triggers uv, not a module upgrade"
push requirements.txt "lxml-extra" c3
out=$(run_deploy demo); rc=$?
eq  "deploy succeeds" "$rc" "0"
has "uv pip install ran" "$(cat "$W/uv.log")" "pip install"
lacks "no module upgrade for a requirements-only change" "$(cat "$W/odoo.log")" "-u "

echo "deploy: failed upgrade rolls the code back and restores service"
BEFORE=$(head_sha)
push mod_b/b.py v2 c4
touch "$W/fail_upgrade"
out=$(run_deploy demo); rc=$?
eq  "deploy reports failure" "$rc" "1"
eq  "code rolled back to previous commit" "$(head_sha)" "$BEFORE"
eq  "service running after rollback" "$([ -f "$W/active" ] && echo yes || echo no)" "yes"
has "says it rolled back" "$out" "rolling back"
rm -f "$W/fail_upgrade"

echo "deploy: retry after fixing succeeds"
out=$(run_deploy demo); rc=$?
eq  "deploy succeeds" "$rc" "0"
has "upgrades mod_b" "$(tail -1 "$W/odoo.log")" "-u mod_b"

echo "deploy: unhealthy after start triggers rollback"
BEFORE=$(head_sha)
push mod_a/a.py v3 c5
touch "$W/unhealthy"
# wait_healthy would poll for 180s; shorten for the test
# shellcheck disable=SC2329  # invoked indirectly by cmd_deploy
wait_healthy() { return 1; }
out=$(run_deploy demo); rc=$?
eq  "deploy reports failure" "$rc" "1"
eq  "code rolled back" "$(head_sha)" "$BEFORE"
rm -f "$W/unhealthy"

echo "rollback command"
# shellcheck disable=SC2329  # invoked indirectly by cmd_deploy
wait_healthy() { return 0; }
PREV=$(head_sha)
push mod_a/a.py v4 c6
C6=$(git -C "$WC" rev-parse HEAD)
out=$(run_deploy demo); rc=$?
eq "deploy of c6 succeeds" "$rc" "0"
eq "now at c6" "$(head_sha)" "$C6"
YES=1
out=$( ( cmd_rollback demo ) 2>&1 ); rc=$?
YES=0
eq "rollback succeeds" "$rc" "0"
eq "checkout is back at the commit before the deploy" "$(head_sha)" "$PREV"
eq "service running after rollback" "$([ -f "$W/active" ] && echo yes || echo no)" "yes"
out=$( ( cmd_rollback demo ) 2>&1 </dev/null ); rc=$?
eq "rollback without --yes and no terminal refuses" "$rc" "1"

echo
echo "passed: $PASS  failed: $FAIL"
[[ $FAIL -eq 0 ]]
