#!/usr/bin/env bash
#
# Tests for invalid --source, --mariadb-version and --email values in
# install.sh (AB-2282), and for options the installer does not know,
# a value given after a space instead of "=" included (AB-4554): the value in the error message is cut to 40
# characters, anything unprintable is shown as "?", and escape sequences -
# raw or typed as text like \e[31m - are never interpreted. No network, no
# root: Stage 1 is replaced by a stub and install.sh is loaded with
# ADMINBOLT_INSTALL_SOURCE_ONLY=1.
#
# Needs bash 4+.
#   Linux:  bash tests/invalid_arg_test.sh
#   macOS:  "$(brew --prefix)/bin/bash" tests/invalid_arg_test.sh
# INSTALL_SH=/path/to/install.sh runs the same tests against another copy.
#
set -u

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
INSTALL_SH=${INSTALL_SH:-$HERE/../install.sh}
INSTALL_SH=$(cd "$(dirname "$INSTALL_SH")" && pwd)/$(basename "$INSTALL_SH")

if ((BASH_VERSINFO[0] < 4)); then echo "bash 4 or newer required (this is $BASH_VERSION)" >&2; exit 2; fi

T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
export LC_ALL=C

PASS=0
FAIL=0
ok() { PASS=$((PASS + 1)); echo "ok - $1"; }
nok() { FAIL=$((FAIL + 1)); echo "not ok - $1${2:+  [$2]}"; }
check() { local d="$1"; shift; if "$@" >/dev/null 2>&1; then ok "$d"; else nok "$d"; fi; }
eq() { if [[ "$2" == "$3" ]]; then ok "$1"; else nok "$1" "expected '$2', got '$3'"; fi; }

# $1 flag name, $2 its value (written to a file, so no quoting of it here).
# Runs the real main up to the Stage 1 stub; stderr goes to $D/err.
# CHILD_LC, when set, is the child's LC_ALL (default C, as above).
run_flag() {
    D="$T/$1"
    rm -rf "$D"
    mkdir -p "$D"
    printf '%s' "$2" >"$D/value.arg"
    cat >"$D/child.sh" <<EOF
ADMINBOLT_INSTALL_SOURCE_ONLY=1
. "$INSTALL_SH"
REPORT_DIR="$D/spool"
REPORT_UNIT_DIR="$D/units"
REPORT_SENDER="$D/libexec/send"
REPORT_MARKER="$D/install-marker"
REPORT_EUID=0
stage_prerequisites() { echo REACHED-STAGE1; exit 0; }
main --no-telemetry "--$1=\$(cat "$D/value.arg")"
EOF
    (cd "$D" && LC_ALL=${CHILD_LC:-C} "$BASH" child.sh >"$D/out" 2>"$D/err")
    RC=$?
    # The value as shown: everything after "Invalid --<flag>=" up to the
    # last " (", which starts the hint (no hint has " (" inside it), so a
    # value with " (" in it is kept whole. The colour codes of the ERROR:
    # prefix sit before it and are not part of the value.
    local line
    line=$(grep -a "Invalid --$1=" "$D/err" | head -n 1)
    line=${line#*"Invalid --$1="}
    SHOWN=${line% (*}
}

# $1 a name for the run, the rest the arguments of main. Runs the real main
# up to the Stage 1 stub, like run_flag; stdout goes to $D/out, stderr to
# $D/err. Sets STARTED to yes when the install got to Stage 1.
run_args() {
    D="$T/args-$1"
    shift
    rm -rf "$D"
    mkdir -p "$D"
    cat >"$D/child.sh" <<EOF
ADMINBOLT_INSTALL_SOURCE_ONLY=1
. "$INSTALL_SH"
REPORT_DIR="$D/spool"
REPORT_UNIT_DIR="$D/units"
REPORT_SENDER="$D/libexec/send"
REPORT_MARKER="$D/install-marker"
REPORT_EUID=0
stage_prerequisites() { echo REACHED-STAGE1; exit 0; }
main --no-telemetry $(printf '%q ' "$@")
EOF
    (cd "$D" && "$BASH" child.sh >"$D/out" 2>"$D/err")
    RC=$?
    STARTED=$(grep -q REACHED-STAGE1 "$D/out" && echo yes || echo no)
}

# The closest UTF-8 locale this machine has, for the U+202E case.
UTF8_LC=
for l in C.UTF-8 C.utf8 en_US.UTF-8 en_US.utf8; do
    if locale -a 2>/dev/null | grep -qxF "$l"; then UTF8_LC=$l; break; fi
done
if [[ -z "$UTF8_LC" ]]; then echo "no UTF-8 locale on this machine (locale -a)" >&2; exit 2; fi

for flag in source mariadb-version email; do
    echo "# --$flag"
    run_flag "$flag" $'x\e[31my'
    eq "--$flag with a raw ESC: refused, exit 1, install not started" "1 no" \
        "$RC $(grep -q REACHED-STAGE1 "$D/out" && echo yes || echo no)"
    eq "--$flag with a raw ESC: shown as '?'" 'x?[31my' "$SHOWN"
    check "--$flag with a raw ESC: no ESC byte in the shown value" bash -c '! grep -q $'"'"'\x1b'"'"' <<<"$1"' _ "$SHOWN"

    run_flag "$flag" 'x\e[31my'
    eq "--$flag with \\e[31m typed as text: refused, exit 1" 1 "$RC"
    eq "--$flag with \\e[31m typed as text: shown as typed" 'x\e[31my' "$SHOWN"

    run_flag "$flag" "$(printf 'x%.0s' {1..60})"
    eq "--$flag with 60 characters: refused, exit 1" 1 "$RC"
    eq "--$flag with 60 characters: 40 shown" 40 "${#SHOWN}"

    run_flag "$flag" 'a (b'
    eq "--$flag with ' (' in it: refused, exit 1" 1 "$RC"
    eq "--$flag with ' (' in it: shown whole" 'a (b' "$SHOWN"

    # U+202E (right-to-left override) is printable to bash in a UTF-8
    # locale; the shown value must not carry its bytes (e2 80 ae).
    CHILD_LC=$UTF8_LC run_flag "$flag" $'ab\xe2\x80\xaecd'
    eq "--$flag with U+202E under $UTF8_LC: refused, exit 1" 1 "$RC"
    eq "--$flag with U+202E under $UTF8_LC: its bytes shown as '?'" 'ab???cd' "$SHOWN"
    check "--$flag with U+202E under $UTF8_LC: no U+202E bytes in the shown value" \
        bash -c '! grep -q $'"'"'\xe2\x80\xae'"'"' <<<"$1"' _ "$SHOWN"
    # A printable non-ASCII letter (U+00E9) is "?" per byte as well.
    CHILD_LC=$UTF8_LC run_flag "$flag" $'ab\xc3\xa9cd'
    eq "--$flag with U+00E9 under $UTF8_LC: its bytes shown as '?'" 'ab??cd' "$SHOWN"
done

echo "# empty values"
run_flag mariadb-version ""
eq "--mariadb-version= (empty): refused, exit 1, install not started" "1 no" \
    "$RC $(grep -q REACHED-STAGE1 "$D/out" && echo yes || echo no)"
eq "--mariadb-version= (empty): says why" "Invalid --mariadb-version= (supported: 10.11, 11.4)" \
    "$(grep -a -o 'Invalid --mariadb-version=[^[:cntrl:]]*' "$D/err" | head -n 1)"
run_flag database ""
eq "--database= (empty): refused, exit 1, install not started" "1 no" \
    "$RC $(grep -q REACHED-STAGE1 "$D/out" && echo yes || echo no)"
run_flag mariadb-version "11.4"
eq "--mariadb-version=11.4: accepted, the install starts" "0 yes" \
    "$RC $(grep -q REACHED-STAGE1 "$D/out" && echo yes || echo no)"

# AB-4554: an argument the installer did not know was dropped without a word,
# so "--ssh-key <key>" or "--sshkey=<key>" installed a server without the key
# that was asked for.
echo "# unknown options"
KEY="ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIExampleExampleExampleExampleExample admin"
unknown() { # $1 the name the message has to show, the rest the arguments
    local name="$1"
    shift
    run_args unknown "$@"
    eq "$*: refused, exit 1, install not started" "1 no" "$RC $STARTED"
    eq "$*: says why" "Unknown option \"$name\" (a value goes in the same argument, after \"=\", for example --source=staging)" \
        "$(grep -a -o 'Unknown option .*' "$D/err")"
}
unknown --ssh-key --ssh-key "$KEY"
check "--ssh-key <key>: prints the usage" grep -q '^Usage: ' "$D/out"
for opt in version source mariadb-version database agent-version package; do
    unknown "--$opt" "--$opt" value
done
unknown --databse --databse=mysql8.0
unknown --skip-databse --skip-databse
unknown -x -x
unknown stable stable
unknown "" ""
unknown --first --first --second
unknown --sshkey "--sshkey=https://example.com/keys?token=SECRET"
check "the value of an unknown option is not shown" bash -c '! grep -q SECRET "$1/out" "$1/err"' _ "$D"
unknown '--x?[31my' $'--x\e[31my'
unknown "--$(printf 'x%.0s' {1..38})" "--$(printf 'x%.0s' {1..60})"
unknown --oops --channel --oops

echo "# what was accepted, or refused with its own message, stays so"
run_args ssh-key-joined "--ssh-key=$KEY"
eq "--ssh-key=<key>: accepted, the install starts" "0 yes" "$RC $STARTED"
run_args channel-apart --channel web-installer
eq "--channel <name>: warns, the install starts" "0 yes 1" "$RC $STARTED $(grep -c 'WARNING:.*unknown --channel=' "$D/out")"
for pair in "email a@example.com" "without mail" "admin-username bob"; do
    run_args own-message "--${pair% *}" "${pair#* }"
    eq "--$pair: refused by its own check only" "1 no 1 0" \
        "$RC $STARTED $(grep -c "Invalid --${pair% *}=" "$D/err") $(grep -c 'Unknown option' "$D/err")"
done
run_args help-after-unknown --databse=mysql8.0 --help
eq "--help after an unknown option: the usage, exit 0" "0 no" "$RC $STARTED"

echo
echo "# passed: $PASS, failed: $FAIL"
((FAIL == 0))
