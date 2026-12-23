#!/usr/bin/env bash
#
# Every value install.sh prints that came from an option or from a downloaded
# file is shown without control characters: escape sequences could clear the
# screen, rename the terminal or hide what the installer says. Each option is
# given an escape sequence, a C1 control character, a line break and a
# direction override; the real main runs up to where it prints the value.
# No network, no root; curl and dnf are fakes.
#
#   Linux:  bash tests/printed_values_test.sh
# INSTALL_SH=/path/to/install.sh runs the same tests against another copy.
#
# shellcheck disable=SC2016
set -u

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
INSTALL_SH=${INSTALL_SH:-$HERE/../install.sh}
INSTALL_SH=$(cd "$(dirname "$INSTALL_SH")" && pwd)/$(basename "$INSTALL_SH")
if ((BASH_VERSINFO[0] < 4)); then echo "bash 4 or newer required (this is $BASH_VERSION)" >&2; exit 2; fi

T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
PASS=0
FAIL=0
ok() { PASS=$((PASS + 1)); echo "ok - $1"; }
nok() { FAIL=$((FAIL + 1)); echo "not ok - $1${2:+  [$2]}"; }

readonly EVIL=$'\e]0;owned\a\e[2J\xc2\x9b31m\r\xe2\x80\xae\x7f\\033[31m'

mkdir -p "$T/bin"
# curl: the "downloaded" key file; a failure repeats the address, as curl does.
printf '#!/usr/bin/env bash\ncat "%s/download"\n[[ -e "%s/no-download" ]] || exit 0\necho "curl: (3) URL rejected: ${*: -1}" >&2\nexit 3\n' "$T" "$T" >"$T/bin/curl"
printf '#!/usr/bin/env bash\nexit 1\n' >"$T/bin/ssh-keygen"
chmod +x "$T/bin/"*
: >"$T/download"

# $1 = shell code after install.sh is loaded, the rest its arguments. The
# output of both streams without the installer's own colours is in $OUT.
run() {
    local code="$1"; shift
    printf '%s\n' 'ADMINBOLT_INSTALL_SOURCE_ONLY=1; . "$INSTALL_SH"' 'REPORT_MODE=off; REPORT_MARKER=$T/marker' "$code" >"$T/child.sh"
    (cd "$T" && env LC_ALL="${CHILD_LC:-C.UTF-8}" T="$T" INSTALL_SH="$INSTALL_SH" PATH="$T/bin:$PATH" bash "$T/child.sh" "$@") >"$T/out" 2>&1
    OUT=$(LC_ALL=C sed -E 's/\x1b\[(0|1|0;3[0-9]|1;3[0-9]|3[0-9])m//g' "$T/out")
}
# No control character but the line break, no C1 control, no override.
clean() {
    if LC_ALL=C grep -qaP '[\x01-\x08\x0b-\x1f\x7f]|\xc2[\x80-\x9f]|\xe2\x80[\xaa-\xae]' <<<"$OUT"; then
        nok "$1: no control character is printed" "$(LC_ALL=C grep -aP '[\x01-\x08\x0b-\x1f\x7f]|\xc2[\x80-\x9f]|\xe2\x80[\xaa-\xae]' <<<"$OUT" | head -n 2 | cat -v)"
    else ok "$1: no control character is printed"; fi
    if grep -qaF -- "$2" <<<"$OUT"; then ok "$1: the value is still shown"; else nok "$1: the value is still shown" "$(head -n 3 <<<"$OUT" | cat -v)"; fi
}

readonly MAIN='stage_prerequisites() { echo REACHED-STAGE1; exit 0; }; main --no-telemetry "$@"'
for option in version source email mariadb-version database without agent-version package channel admin-username databse; do
    run "$MAIN" "--${option}=${option:0:3}${EVIL}"
    # A mistyped option is answered with its name only.
    [[ "$option" == databse ]] && shown='Unknown option "--databse"' || shown="--${option}=${option:0:3}?]0;owned?"
    clean "--${option}" "$shown"
done
run "$MAIN" "--name${EVIL}"
clean "an unknown option" 'Unknown option "--name?]0;owned?'
run "$MAIN" --package=bolt-panel="1-1${EVIL}"
clean "--package of a known name" "--package=bolt-panel=1-1?]0;owned?"

readonly KEY='SSH_KEY_ARG="$1"; ssh_key_load'
run "$KEY" "ssh-ed25519 AAAA${EVIL}"
clean "--ssh-key with a key" "not an SSH public key: ssh-ed25519 AAAA?]0;owned?"
printf 'first line%s\n' "$EVIL" >"$T/download"
run "$KEY" "https://keys.example.com/id.pub"
clean "a downloaded key file" "not an SSH public key: first line?]0;owned?"
: >"$T/no-download"
run "$KEY" "https://keys.example.com/${EVIL}"
clean "the address in curl's own message" "URL rejected: https://keys.example.com/?]0;owned?"
clean "the address of --ssh-key" "Could not download the SSH key from https://keys.example.com/?]0;owned?"

# A version that dnf does not find, given where nothing else checks it.
readonly INSTALL='DNF() { return 1; }; dnf() { return 1; }; rpm() { return 1; }; install_packages "$@"'
run "$INSTALL" "bolt-panel-${EVIL}"
clean "the packages that did not install" "bolt-panel-?]0;owned?"
run 'STOPPED_STEP="Packages $1: dnf exit 1"; FAILED_STEPS=("Step: $1"); print_failure_summary' "$EVIL"
clean "the closing summary" "Packages ?]0;owned?"
for kind in error info success progress; do
    run 'print_'"$kind"' "$1"' "a${EVIL}"
    clean "print_${kind}" 'a?]0;owned??[2J?31m'
    if grep -qaF -- '\033[31m' <<<"$OUT"; then ok "print_${kind}: a typed escape sequence stays text"; else nok "print_${kind}: a typed escape sequence stays text"; fi
done
run $'print_info "100% \u2013 za\u017c\u00f3\u0142\u0107"' x
if grep -qaF -- $'100% \u2013 za\u017c\u00f3\u0142\u0107' <<<"$OUT"; then ok "other text is printed as it is"; else nok "other text is printed as it is" "$OUT"; fi

echo
echo "passed: $PASS, failed: $FAIL"
[[ "$FAIL" -eq 0 ]]
