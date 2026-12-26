#!/usr/bin/env bash
#
# Identity guard (AB-3315). Every place in this repository that creates a
# random value or a key is listed in identity-guard-exceptions.txt with a
# reason; per-server secrets go through server_secret() in install.sh, which
# only takes ids from bolt-agent's identity list (SERVER_SECRET_ITEMS, a copy
# of identity/items.tsv without the exceptions). Fails for a place without an
# exception, for an exception that matches nothing any more, for an id that is
# not on the list and when server_secret() stops working.
#
#   bash tests/identity_guard_test.sh        exit 0 = passed
#
# ok and nok always succeed, so A && ok || nok is safe here.
# shellcheck disable=SC2015,SC2016
set -u

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
ROOT=$(cd "$HERE/.." && pwd)
cd "$ROOT" || exit 2
export LC_ALL=C

PASS=0
FAIL=0
ok() { PASS=$((PASS + 1)); echo "ok - $1"; }
nok() { FAIL=$((FAIL + 1)); echo "not ok - $1${2:+  [$2]}"; }

# name|extended regular expression
PATTERNS='dev-urandom|/dev/u?random
kernel-uuid|kernel/random/uuid
bash-random|\$RANDOM|\$\{RANDOM
openssl-rand|openssl[[:space:]]+(rand|genrsa|genpkey|req)
uuidgen|uuidgen
ssh-keygen|ssh-keygen
pwgen|pwgen|mkpasswd
php-random|random_bytes|random_int|mt_rand|uniqid|Str::random'
EXCEPTIONS=identity-guard-exceptions.txt

# Files the guard reads: every tracked or new file except the tests, the
# exception list and binary assets. Without git (a CI container may check the
# repository out as plain files) every file outside .git is read.
list_files() {
    if git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
        git ls-files --cached --others --exclude-standard
    else
        find . -type f ! -path './.git/*' | sed 's|^\./||'
    fi
}
mapfile -t FILES < <(list_files | grep -v -e '^tests/' -e "^$EXCEPTIONS\$" -e '\.png$' | sort -u)
((${#FILES[@]} > 0)) || { echo "identity guard: no files found" >&2; exit 2; }

declare -A USED=()
while IFS='|' read -r name regex; do
    [[ -n "$name" ]] || continue
    for f in "${FILES[@]}"; do
        [[ -f "$f" ]] || continue
        grep -Eq -- "$regex" "$f" || continue
        if grep -Fq -- "$f:$name - " "$EXCEPTIONS"; then
            USED["$f:$name"]=1
        else
            nok "$f creates a random value ($name) and has no line in $EXCEPTIONS"
        fi
    done
done <<<"$PATTERNS"

stale=0
while IFS= read -r line; do
    [[ "$line" =~ ^[[:space:]]*(#|$) ]] && continue
    key=${line%% - *}
    reason=${line#* - }
    if [[ "$key" == "$line" || -z "$reason" ]]; then
        nok "exception without a reason: $line"; stale=1; continue
    fi
    [[ -n "${USED[$key]:-}" ]] || { nok "exception matches nothing any more: $key"; stale=1; }
done <"$EXCEPTIONS"
((stale)) || ok "every exception has a reason and still matches a place"

# /dev/urandom is read in one line only: the one inside server_secret().
n=$(grep -c '/dev/urandom' install.sh)
body=$(sed -n '/^server_secret() {/,/^}/p' install.sh)
if [[ "$n" -eq 1 ]] && grep -q '/dev/urandom' <<<"$body"; then
    ok "install.sh reads /dev/urandom only in server_secret()"
else
    nok "install.sh reads /dev/urandom outside server_secret()" "$n lines"
fi

# Every server_secret call names an id on the list.
list=$(sed -n 's/^SERVER_SECRET_ITEMS="\(.*\)"$/\1/p' install.sh)
[[ -n "$list" ]] || nok "SERVER_SECRET_ITEMS not found in install.sh"
bad=""
while read -r id; do
    [[ -n "$id" ]] || continue
    [[ " $list " == *" $id "* ]] || bad+=" $id"
done < <(grep -o 'server_secret [a-z0-9_.]*' install.sh | grep -v 'server_secret <' | awk '{print $2}' | sort -u)
[[ -z "$bad" ]] && ok "every server_secret call names an id on the list" || nok "ids not on the list:$bad"

# The copy of the list matches bolt-agent's identity/items.tsv when a checkout
# of bolt-agent is given (BOLT_AGENT_DIR); otherwise this is a handoff check.
if [[ -n "${BOLT_AGENT_DIR:-}" && -f "$BOLT_AGENT_DIR/identity/items.tsv" ]]; then
    want=$(grep -v '^#' "$BOLT_AGENT_DIR/identity/items.tsv" | awk -F'\t' 'NF && $3 != "exception" {print $1}' | sort | tr '\n' ' ')
    have=$(tr ' ' '\n' <<<"$list" | grep -v '^$' | sort | tr '\n' ' ')
    [[ "$want" == "$have" ]] && ok "SERVER_SECRET_ITEMS matches bolt-agent's list" || nok "SERVER_SECRET_ITEMS differs from bolt-agent's list"
fi

# server_secret() itself.
export ADMINBOLT_INSTALL_SOURCE_ONLY=1
# shellcheck source=/dev/null
source "$ROOT/install.sh" >/dev/null 2>&1
set +e
v=$(server_secret database.root_password 24)
[[ $? -eq 0 && "$v" =~ ^[0-9a-f]{48}$ ]] && ok "server_secret gives 24 bytes as hex" || nok "server_secret database.root_password 24" "$v"
w=$(server_secret database.root_password 24)
[[ "$v" != "$w" ]] && ok "server_secret gives a new value each time" || nok "server_secret repeated a value"
v=$(server_secret bolt.install_id)
[[ "$v" =~ ^[0-9a-f]{64}$ ]] && ok "server_secret defaults to 32 bytes" || nok "server_secret default length" "$v"
server_secret not.on.list 16 >/dev/null 2>&1 && nok "server_secret took an id that is not on the list" || ok "server_secret refuses an id that is not on the list"
server_secret bolt.install_id 4 >/dev/null 2>&1 && nok "server_secret took 4 bytes" || ok "server_secret refuses fewer than 8 bytes"
server_secret bolt.install_id x >/dev/null 2>&1 && nok "server_secret took a non-number" || ok "server_secret refuses a non-number"
u=$(REPORT_UUID_FILE=/nonexistent _report_new_uuid)
_report_valid_uuid "$u" && ok "the install ID falls back to server_secret as a version 4 UUID" || nok "install ID fallback" "$u"

echo "# passed $PASS, failed $FAIL"
((FAIL == 0))
