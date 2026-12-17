#!/usr/bin/env bash
#
# Tests for --ssh-key in install.sh (AB-2106): reading and checking the key,
# adding it to root's authorized_keys, and turning SSH password login off only
# when it is safe. Uses the real ssh-keygen and `sshd -t` / `sshd -T`, so it
# changes /etc/ssh/sshd_config.d: run it only in a throwaway AlmaLinux 9 or
# Rocky Linux 9 container, never on a real server. curl, systemctl and
# journalctl are fakes, the terminal is a file; install.sh is loaded with
# ADMINBOLT_INSTALL_SOURCE_ONLY=1 and runs under its own set -e.
#
#   docker run --rm -v "$PWD":/src:ro almalinux:9 bash -c \
#     'dnf -y -q install openssh-server openssl >/dev/null && ssh-keygen -A && ADMINBOLT_SSH_KEY_TEST=1 bash /src/tests/ssh_key_test.sh'
#
# INSTALL_SH=/path/to/install.sh runs the same tests against another copy.
#
set -u

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
INSTALL_SH=${INSTALL_SH:-$HERE/../install.sh}

if [[ "${ADMINBOLT_SSH_KEY_TEST:-}" != 1 || "$EUID" -ne 0 || ! -d /etc/ssh/sshd_config.d ]] || ! command -v sshd >/dev/null; then
    echo "Run as root in a throwaway container with openssh-server and ADMINBOLT_SSH_KEY_TEST=1 (see the header)" >&2
    exit 2
fi

T=$(mktemp -d)
SERVER=
trap '[[ -z "$SERVER" ]] || kill "$SERVER"; rm -rf "$T"' EXIT
REAL_CURL=$(command -v curl)
export REAL_CURL
DROP_IN_DIR=/etc/ssh/sshd_config.d
mkdir -p "$T/bin"
cat >"$T/bin/curl" <<'EOF'
#!/bin/bash
printf '%s\n' "$@" >>"$FAKE/curl.argv"
# Like curl, the configuration comes from stdin only when asked for.
case " $* " in *" -K - "*) cat >"$FAKE/curl.stdin" ;; esac
[[ ! -e "$FAKE/curl_real" || " $* " != *" -K - "* ]] || exec "$REAL_CURL" "$@" <"$FAKE/curl.stdin"
echo "curl: (22) error for $(cat "$FAKE/curl.stdin")" >&2
cat "$FAKE/curl_body" 2>/dev/null
exit "$(cat "$FAKE/curl_rc" 2>/dev/null || echo 0)"
EOF
cat >"$T/bin/systemctl" <<'EOF'
#!/bin/bash
echo "$*" >>"$FAKE/systemctl.log"
exit "$(cat "$FAKE/systemctl_rc" 2>/dev/null || echo 0)"
EOF
cat >"$T/bin/journalctl" <<'EOF'
#!/bin/bash
echo "$*" >>"$FAKE/journalctl.args"
cat "$FAKE/auth.log" 2>/dev/null
EOF
# The other programs the key passes through run as they are; their arguments are recorded.
for p in ssh-keygen awk cat stat mktemp rm realpath find sed grep date tr head dirname timeout bash; do
    printf '#!/bin/bash\n[[ -z "${FAKE:-}" ]] || printf "%%s\\n" "$@" >>"$FAKE/helpers.argv"\nexec %s "$@"\n' "$(command -v "$p")" >"$T/bin/$p"
done
chmod +x "$T/bin/"*

ssh-keygen -q -t ed25519 -N '' -C k1 -f "$T/k1" && ssh-keygen -q -t ed25519 -N '' -C k2 -f "$T/k2" && ssh-keygen -q -t ed25519 -N '' -C k3 -f "$T/k3"
K1=$(cat "$T/k1.pub") K2=$(cat "$T/k2.pub")
FP1=$(ssh-keygen -l -E sha256 -f "$T/k1.pub" | awk '{print $2}')
FP3=$(ssh-keygen -l -E sha256 -f "$T/k3.pub" | awk '{print $2}')
DROP_IN=$DROP_IN_DIR/00-adminbolt-ssh-key-only.conf

PASS=0 FAIL=0
check() {
    local name="$1"; shift
    if "$@"; then PASS=$((PASS + 1)); else FAIL=$((FAIL + 1)); echo "FAIL: $name"; fi
}
eq() { check "$1 (expected '$2', got '$3')" test "$2" == "$3"; }

# A fresh case: own fake dir and authorized_keys, no test drop-ins left behind.
# $1 = name, $2 = script run with install.sh loaded. Sets RC; output in $FAKE/out.
run_case() {
    FAKE="$T/$1"
    mkdir -p "$FAKE/root/.ssh"
    [[ -e "$FAKE/no-tty" ]] || touch "$FAKE/tty"
    rm -f "$DROP_IN_DIR"/00-a.conf "$DROP_IN_DIR"/50-test.conf "$DROP_IN"
    cat >"$FAKE/case.sh" <<EOF
ADMINBOLT_INSTALL_SOURCE_ONLY=1
. "$INSTALL_SH"
ROOT_AUTHORIZED_KEYS="$FAKE/root/.ssh/authorized_keys"
SSH_KEY_LOGIN_WAIT=20
SSH_KEY_TTY="$FAKE/tty"
$2
EOF
    (export FAKE; PATH="$T/bin:$PATH" bash "$FAKE/case.sh" >"$FAKE/out" 2>&1 </dev/null)
    RC=$?
}
out_has() { grep -qF -- "$1" "$FAKE/out"; }
not_out_has() { ! out_has "$1"; }
sshd_root() { sshd -T -C "user=root,host=$1,addr=$1" | awk -v k="$2" '$1 == k {print $2; exit}'; }

# ---- reading --ssh-key ----
run_case load-literal "SSH_KEY_ARG='$K1'; ssh_key_load && printf '%s|%s' \"\$SSH_KEYS\" \"\$SSH_KEY_FPS\""
eq "literal key accepted" 0 "$RC"
check "literal key kept and fingerprinted" out_has "$K1"$'\n'"|$FP1"

run_case load-garbage "SSH_KEY_ARG='hello world'; ssh_key_load"
eq "garbage refused" 1 "$RC"
check "garbage: the line is named" out_has "--ssh-key: line 1 is not an SSH public key"
check "garbage is not shown" not_out_has "hello world"

run_case load-options "SSH_KEY_ARG='command=\"/bin/sh\" $K1'; ssh_key_load"
eq "key with authorized_keys options refused" 1 "$RC"

run_case load-bad-blob "SSH_KEY_ARG='ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIbroken'; ssh_key_load"
eq "key with a broken blob refused" 1 "$RC"

run_case load-http "SSH_KEY_ARG='http://example.com/keys'; ssh_key_load"
eq "http URL refused" 1 "$RC"
check "http refusal says what is accepted" out_has "public key or an https:// URL"

mkdir -p "$T/load-url"
printf '# keys\n\n%s\r\n  %s  \n' "$K1" "$K2" >"$T/load-url/curl_body"
run_case load-url "SSH_KEY_ARG='https://example.com/keys'; ssh_key_load && grep -c . <<<\"\$SSH_KEYS\" && grep -cF -e '$K1' -e '$K2' <<<\"\$SSH_KEYS\""
eq "URL with two keys, a comment, CRLF and spaces accepted" 0 "$RC"
check "both keys read from the URL" test "$(grep -v WARNING "$FAKE/out" | tr -d '\r')" == $'2\n2'

echo 22 >"$T/load-url/curl_rc"
run_case load-url "SSH_KEY_ARG='https://example.com/keys'; ssh_key_load"
eq "failed download refused" 1 "$RC"
check "failed download named" out_has "Could not download the SSH key"
check "failed download: curl's exit code" out_has "curl exit code 22"

# ---- AB-3305: an address with a token, in no argument and no message ----
URL='https://keys.example.com/k?t=c4n"ary\33&05'
CONF='url = "https://keys.example.com/k?t=c4n\"ary\\33&05"'
# The whole way from the command line: main parses the options, Stage 1 is
# cut down to its key check, with the same report around it.
RUN="stage_prerequisites() { report_step_start parse_arguments; ssh_key_load || { report_fail parse_arguments invalid_argument; exit 1; }; printf 'FPS=%s' \"\$SSH_KEY_FPS\"; exit 0; }
REPORT_DIR=\"\$FAKE/spool\" REPORT_UNIT_DIR=\"\$FAKE/units\" REPORT_SENDER=\"\$FAKE/send\" REPORT_MARKER=\"\$FAKE/marker\"
main"
clean() { # the address and what it returned are nowhere but on curl's stdin
    check "$1: programs were recorded" test -s "$FAKE/helpers.argv"
    check "$1: the install report was on" test -n "$(find "$FAKE/spool" -name "*.json")"
    check "$1: no part of the address or the answer in the arguments of a program" test -z "$(grep -aE 'c4n|keys\.example|b0dy' "$FAKE/curl.argv" "$FAKE/helpers.argv")"
    check "$1: nothing of the address or the answer on screen or in a file" test -z "$(grep -raElE 'c4n|keys\.example|b0dy' "$FAKE" | grep -vE '/(url|curl_body|curl.stdin)$')"
    eq "$1: address on stdin" "$CONF" "$(cat "$FAKE/curl.stdin")"
}
for from in arg file; do
    if [[ "$from" == arg ]]; then OPT="--ssh-key=\"\$(<\"\$FAKE/url\")\""; else OPT="--ssh-key-file=\"\$FAKE/url\""; fi
    for c in ok wrong html empty fail; do
        F="$T/url-$from-$c"
        mkdir -p "$F"
        (umask 077; printf '%s\n' "$URL" >"$F/url")
        case "$c" in
            ok) echo "$K1" >"$F/curl_body" ;;
            wrong) printf '%s\nb0dy \\e[2J\n' "$K1" >"$F/curl_body" ;;
            html) echo '<html>b0dy</html>' >"$F/curl_body" ;;
            empty) : >"$F/curl_body" ;;
            fail) echo 22 >"$F/curl_rc"; echo b0dy >"$F/curl_body" ;;
        esac
        run_case "url-$from-$c" "$RUN $OPT"
        clean "$from, $c"
        if [[ "$c" == ok ]]; then
            eq "$from: key downloaded" 0 "$RC"
            check "$from: key fingerprinted" out_has "FPS=$FP1"
        else
            eq "$from, $c: refused" 1 "$RC"
        fi
        case "$c" in
            wrong) check "$from: a bad second line is named" out_has "line 2 is not an SSH public key" ;;
            html) check "$from: HTTP 200 with a page is named" out_has "line 1 is not an SSH public key" ;;
            empty) check "$from: an empty answer is named" out_has "no SSH public key found" ;;
        esac
        if [[ "$from" == arg ]]; then check "address on the command line: warning" out_has "use --ssh-key-file=<file>"
        else check "address in a root-only file: no warning" not_out_has WARNING; fi
    done
done
run_case warn-early "stage_prerequisites() { echo STAGE1; exit 1; }; main --no-telemetry --ssh-key=https://keys.example.com/k"
run_case warn-first "stage_prerequisites() { exit 0; }; main --no-telemetry --ssh-key=https://keys.example.com/k --ssh-key='$K1'"
check "an address replaced by a later --ssh-key: still a warning" out_has WARNING
FAKE="$T/warn-early"
check "the warning comes before any check of Stage 1 can stop the install" test "$(grep -aoE 'WARNING|STAGE1' "$FAKE/out" | head -n 1)" == WARNING

mkdir -p "$T/file-keys"; printf '# keys\n%s\r\n\n%s\n' "$K1 a://b" "$K2" >"$T/file-keys/keys"; chmod 644 "$T/file-keys/keys"
run_case file-keys "ssh_key_read_file \"\$FAKE/keys\" && ssh_key_load && ssh_key_install"
eq "file with two public keys others can read accepted" 0 "$RC"
eq "both keys from the file installed" "$K1 a://b"$'\n'"$K2" "$(cat "$FAKE/root/.ssh/authorized_keys")"
check "file with public keys: no warning, no download" test ! -e "$FAKE/curl.argv" -a -z "$(grep WARNING "$FAKE/out")"
mkdir -p "$T/file-sudo"; echo "$K1" >"$T/file-sudo/keys"; chown 1234 "$T/file-sudo/keys"
run_case file-sudo "SUDO_UID=1234; ssh_key_read_file \"\$FAKE/keys\" && ssh_key_load"
eq "the sudo user's own file accepted" 0 "$RC"

# $1 = name, $2 = content (none when empty), $3 = expected message, $4 = what to do to the file
refuse_file() {
    mkdir -p "$T/$1"
    (umask 077; printf "$2" >"$T/$1/c4nary")
    (cd "$T/$1" && eval "${4:-}")
    run_case "$1" "stage_prerequisites() { echo STAGE1; ssh_key_load || exit 1; exit 0; }
REPORT_DIR=\"\$FAKE/spool\" REPORT_UNIT_DIR=\"\$FAKE/units\" REPORT_SENDER=\"\$FAKE/send\" REPORT_MARKER=\"\$FAKE/marker\"
main --ssh-key-file=\"\$FAKE/c4nary\""
    eq "$1: refused" 1 "$RC"
    check "$1: says why" out_has "$3"
    check "$1: neither the path nor the content shown" test -z "$(grep -aE 'c4nary|b0dy' "$FAKE/out")"
    # The install report uses curl too, so only the address counts.
    check "$1: nothing downloaded, no content in an argument" test -z "$(cat "$FAKE/curl.argv" "$FAKE/helpers.argv" 2>/dev/null | grep -a b0dy)" -a ! -s "$FAKE/curl.stdin"
}
# Refused before anything on the server changes, the install report included.
untouched() { check "$1: nothing was started" test ! -e "$FAKE/spool" -a ! -e "$FAKE/units" -a ! -e "$FAKE/marker" -a -z "$(grep STAGE1 "$FAKE/out")"; }
ADDR='https://b0dy.example.com/1\n'
refuse_file file-empty '' "the file is empty"; untouched file-empty
refuse_file file-blank ' \n\r\n' "the file is empty"; untouched file-blank
refuse_file file-missing '' "not a file" 'rm c4nary'; untouched file-missing
refuse_file file-dir '' "not a file" 'rm c4nary; mkdir c4nary'; untouched file-dir
refuse_file file-fifo '' "not a file" 'rm c4nary; mkfifo c4nary'; untouched file-fifo
refuse_file file-link "" "the path must have no links" "echo '$K1' >k; rm c4nary; ln -s k c4nary"; untouched file-link
refuse_file file-large "$K1" "larger than 64 KB" 'head -c 70000 /dev/zero | tr "\\0" "#" >c4nary'; untouched file-large
refuse_file file-replaceable "$K1" "change or replace the file" 'chmod 777 .'; untouched file-replaceable
refuse_file file-foreign-dir "$K1" "change or replace the file" 'chown 1234 .'; untouched file-foreign-dir
refuse_file file-utf8 "$K1" "larger than 64 KB" 'printf "\n# %s\n" "$(head -c 40000 /dev/zero | tr "\\0" "a" | sed "s/a/\xc4\x85/g")" >>c4nary; echo "$K2" >>c4nary'; untouched file-utf8
mkdir -p "$T/file-above/a/b"; echo "$K1" >"$T/file-above/a/b/keys"; chmod 777 "$T/file-above/a"
run_case file-above "ssh_key_read_file \"\$FAKE/a/b/keys\""
eq "a directory further up that others can write: refused" 1 "$RC"
mkdir -p "$T/file-sticky"; echo "$K1" >"$T/file-sticky/keys"; chmod 1777 "$T/file-sticky"
run_case file-sticky "ssh_key_read_file \"\$FAKE/keys\" && ssh_key_load"
eq "root's file in a sticky directory accepted" 0 "$RC"
run_case file-swapped "mkfifo \"\$FAKE/pipe\"; timeout() { command timeout -k 1 1 \"\${@:4}\"; }; eval \"\$(declare -f ssh_key_read_file | sed 's/! -f/-d/')\"; _only_root_can_change() { :; }; ssh_key_read_file \"\$FAKE/pipe\""
eq "a pipe put in the file's place: refused, no hang" 1 "$RC"
check "a pipe put in the file's place: says why" out_has "the file cannot be read"
refuse_file file-foreign "$K1" "must belong to root" 'chown 1234 c4nary'; untouched file-foreign
refuse_file file-group-writes "$K1" "only root may write" 'chmod 620 c4nary'; untouched file-group-writes
refuse_file file-others-write "$K1" "only root may write" 'chmod 602 c4nary'; untouched file-others-write
refuse_file file-address-open "$ADDR" "other users can read the address" 'chmod 644 c4nary'; untouched file-address-open
refuse_file file-garbage '\nb0dy\n' "--ssh-key-file: line 2 is not an SSH public key"
refuse_file file-http 'http://b0dy.example.com/\n' "takes a public key or an https:// URL"
refuse_file file-two-urls "$ADDR$ADDR" "on one line"

# The real curl against a real server: it reads the address as it was written.
if command -v openssl >/dev/null && command -v python3 >/dev/null; then
    mkdir -p "$T/real"; touch "$T/real/curl_real"
    openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj /CN=localhost -addext subjectAltName=DNS:localhost \
        -keyout "$T/real/tls.key" -out "$T/real/tls.pem" 2>/dev/null
    KEY="$K1" python3 - "$T/real" <<'PY' &
import http.server, os, ssl, sys
d = sys.argv[1]
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        open(d + "/path", "w").write(self.path)
        self.send_response(200)
        self.end_headers()
        self.wfile.write((os.environ["KEY"] + "\n").encode())
    def log_message(self, *a):
        pass
s = http.server.HTTPServer(("127.0.0.1", 0), H)
c = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
c.load_cert_chain(d + "/tls.pem", d + "/tls.key")
s.socket = c.wrap_socket(s.socket, server_side=True)
open(d + "/port.new", "w").write(str(s.server_port))
os.rename(d + "/port.new", d + "/port")
s.serve_forever()
PY
    SERVER=$!
    for _ in $(seq 100); do [[ -e "$T/real/port" ]] && break; sleep 0.2; done
    (umask 077; printf 'https://localhost:%s/k?t=c4n"ary\\33&05\n' "$(cat "$T/real/port")" >"$T/real/url")
    run_case real "export CURL_CA_BUNDLE=\"\$FAKE/tls.pem\"
$RUN --ssh-key-file=\"\$FAKE/url\""
    eq "real curl: key downloaded" 0 "$RC"
    check "real curl: key fingerprinted" out_has "FPS=$FP1"
    eq "real curl: the server got the address as written" '/k?t=c4n"ary\33&05' "$(cat "$T/real/path")"
else
    check "openssl and python3 are needed for the test with the real curl" false
fi

run_case load-empty "SSH_KEY_ARG='# only a comment'; ssh_key_load"
eq "no key at all refused" 1 "$RC"

# ---- adding the key ----
run_case install-new "SSH_KEY_ARG='$K1'; ssh_key_load && ssh_key_install"
eq "key installed" 0 "$RC"
eq "authorized_keys holds the key" "$K1" "$(cat "$FAKE/root/.ssh/authorized_keys")"
eq ".ssh is 700" 700 "$(stat -c %a "$FAKE/root/.ssh")"
eq "authorized_keys is 600" 600 "$(stat -c %a "$FAKE/root/.ssh/authorized_keys")"

mkdir -p "$T/install-commented/root/.ssh"; printf '# %s\n' "$K1" >"$T/install-commented/root/.ssh/authorized_keys"
run_case install-commented "SSH_KEY_ARG='$K1'; ssh_key_load && ssh_key_install"
check "commented-out copy does not count: key added" out_has "(1 added)"

mkdir -p "$T/install-keep/root/.ssh"
printf 'from="10.0.0.1" %s' "$K2" >"$T/install-keep/root/.ssh/authorized_keys"
run_case install-keep "SSH_KEY_ARG='$K1'\$'\\n''$K2'; ssh_key_load && ssh_key_install && ssh_key_install"
eq "install over an existing file" 0 "$RC"
eq "existing lines kept, plain lines added on their own lines, nothing doubled" "from=\"10.0.0.1\" $K2"$'\n'"$K1"$'\n'"$K2" "$(cat "$FAKE/root/.ssh/authorized_keys")"
check "second run adds nothing" out_has "(0 added)"

run_case install-none "ssh_key_install; ssh_password_login_off"
eq "no --ssh-key: no-op" 0 "$RC"
check "no --ssh-key: authorized_keys untouched" test ! -e "$FAKE/root/.ssh/authorized_keys"
check "no --ssh-key: no drop-in" test ! -e "$DROP_IN"
check "no --ssh-key: sshd not reloaded" test ! -e "$FAKE/systemctl.log"
check "no --ssh-key: log not read" test ! -e "$FAKE/journalctl.args"

# ---- turning password login off ----
OFF="SSH_KEY_ARG='$K1'; ssh_key_load && ssh_key_install && ssh_password_login_off; echo -e \"NOTE=\$SSH_PASSWORD_NOTE\""

mkdir -p "$T/off-ok"; echo "Accepted publickey for root from 203.0.113.5 port 50022 ssh2: ED25519 $FP1" >"$T/off-ok/auth.log"
run_case off-ok "$OFF"
eq "password off: runs" 0 "$RC"
check "password off: drop-in written" test -f "$DROP_IN"
eq "password off: sshd -T for the client" no "$(sshd_root 203.0.113.5 passwordauthentication)"
eq "keyboard-interactive off too" no "$(sshd_root 203.0.113.5 kbdinteractiveauthentication)"
eq "key login still on" yes "$(sshd_root 203.0.113.5 pubkeyauthentication)"
eq "sshd reloaded once" "reload sshd" "$(cat "$FAKE/systemctl.log")"
check "only sign-ins from now on are read" grep -qE -- '--since @[0-9]{10}' "$FAKE/journalctl.args"
eq "other users keep password login" yes "$(sshd -T -C user=nobody,host=203.0.113.5,addr=203.0.113.5 | awk '$1 == "passwordauthentication" {print $2}')"
check "seen sign-in reported" out_has "Sign-in with your key seen from 203.0.113.5"
check "password off: says so" out_has "SSH password login for root turned off"
check "password off: undo command shown" out_has "rm $DROP_IN && systemctl reload sshd"
rm -f "$DROP_IN"

run_case off-no-login "$OFF"
check "no sign-in seen: no drop-in" test ! -e "$DROP_IN"
check "no sign-in seen: reason given" out_has "SSH password login for root left on: no sign-in with the key was seen"
check "kept note shows a working command" out_has "printf 'Match User root\\n    PasswordAuthentication no\\n    KbdInteractiveAuthentication no\\n' > $DROP_IN && sshd -t && systemctl reload sshd"
check "terminal asked for a sign-in" out_has "From a new terminal, sign in with your key"

mkdir -p "$T/off-no-tty"; touch "$T/off-no-tty/no-tty"; cp "$T/off-ok/auth.log" "$T/off-no-tty/"
run_case off-no-tty "$OFF"
check "no terminal: password login kept even with a logged sign-in" test ! -e "$DROP_IN"
check "no terminal: nothing asked" not_out_has "From a new terminal"

mkdir -p "$T/off-forged"; echo "Invalid user Accepted publickey for root from 198.51.100.9 port 1 ssh2: ED25519 $FP1 from 198.51.100.9 port 4242" >"$T/off-forged/auth.log"
echo "Accepted publickey for root from 198.51.100.9 port 1 ssh2: ED25519 $FP1 [preauth]" >>"$T/off-forged/auth.log"
run_case off-forged "$OFF"
check "forged log lines do not count" test ! -e "$DROP_IN"

mkdir -p "$T/off-restricted"; cp "$T/off-ok/auth.log" "$T/off-restricted/"
mkdir -p "$T/off-restricted/root/.ssh"
printf 'no-pty,command="echo use the almalinux user;exit 142" %s\n' "$K1" >"$T/off-restricted/root/.ssh/authorized_keys"
run_case off-restricted "$OFF"
check "key also listed with command=: no drop-in" test ! -e "$DROP_IN"
check "key also listed with command=: reason given" out_has "also lists the key with restrictions"

# sshd reads root's keys from a second file first; there the key has a forced command.
mkdir -p "$T/keys"; printf 'command="/bin/false" %s\n' "$K1" >"$T/keys/root"
printf 'AuthorizedKeysFile %s/keys/%%u .ssh/authorized_keys\n' "$T" >"$T/other-file.conf"
mkdir -p "$T/off-other-file"; cp "$T/off-ok/auth.log" "$T/off-other-file/"
run_case off-other-file "cp '$T/other-file.conf' $DROP_IN_DIR/00-a.conf; $OFF"
check "key with command= in another AuthorizedKeysFile: no drop-in" test ! -e "$DROP_IN"
check "key with command= in another AuthorizedKeysFile: file named" out_has "$T/keys/root also lists the key with restrictions"

mkdir -p /root/.ssh; printf 'no-pty %s\n' "$K1" >/root/.ssh/ab2106_test_keys
mkdir -p "$T/off-other-home"; cp "$T/off-ok/auth.log" "$T/off-other-home/"
run_case off-other-home "printf 'AuthorizedKeysFile .ssh/authorized_keys %%h/.ssh/ab2106_test_keys\n' >$DROP_IN_DIR/00-a.conf; $OFF"
check "key with no-pty in %h file: no drop-in" test ! -e "$DROP_IN"
check "key with no-pty in %h file: file named" out_has "/root/.ssh/ab2106_test_keys also lists the key"

printf 'restrict %s\n' "$K2" >/root/.ssh/ab2106_test_keys
mkdir -p "$T/off-other-key-restricted"; cp "$T/off-ok/auth.log" "$T/off-other-key-restricted/"
run_case off-other-key-restricted "printf 'AuthorizedKeysFile .ssh/authorized_keys %%h/.ssh/ab2106_test_keys\n' >$DROP_IN_DIR/00-a.conf; $OFF"
check "another key restricted in the second file: password off" test -f "$DROP_IN"
rm -f "$DROP_IN" /root/.ssh/ab2106_test_keys

mkdir -p "$T/off-keys-command"; cp "$T/off-ok/auth.log" "$T/off-keys-command/"
run_case off-keys-command "printf 'AuthorizedKeysCommand /bin/true\nAuthorizedKeysCommandUser nobody\n' >$DROP_IN_DIR/00-a.conf; $OFF"
check "keys from AuthorizedKeysCommand: no drop-in" test ! -e "$DROP_IN"
check "keys from AuthorizedKeysCommand: reason given" out_has "AuthorizedKeysCommand /bin/true"

mkdir -p "$T/off-already-off"
run_case off-already-off "printf 'PasswordAuthentication no\n' >$DROP_IN_DIR/00-a.conf; $OFF"
check "already off elsewhere: note does not claim it is on" out_has "sshd already has it off"
check "already off elsewhere: no 'left ON'" not_out_has "left ON"
check "no sign-in seen: sshd not reloaded" test ! -e "$FAKE/systemctl.log"

mkdir -p "$T/off-other-key"; echo "Accepted publickey for root from 203.0.113.5 port 1 ssh2: ED25519 $FP3" >"$T/off-other-key/auth.log"
run_case off-other-key "$OFF"
check "sign-in with another key does not count" test ! -e "$DROP_IN"

mkdir -p "$T/off-other-user"; echo "Accepted publickey for alma from 203.0.113.5 port 1 ssh2: ED25519 $FP1" >"$T/off-other-user/auth.log"
run_case off-other-user "$OFF"
check "sign-in as another user does not count" test ! -e "$DROP_IN"

mkdir -p "$T/off-key-gone"; echo "Accepted publickey for root from 203.0.113.5 port 1 ssh2: ED25519 $FP1" >"$T/off-key-gone/auth.log"
run_case off-key-gone "SSH_KEY_ARG='$K1'; ssh_key_load && ssh_key_install && : >\"\$ROOT_AUTHORIZED_KEYS\" && ssh_password_login_off"
check "key gone: no drop-in" test ! -e "$DROP_IN"
check "key gone: reason given" out_has "the key is no longer in"

mkdir -p "$T/off-no-root"; cp "$T/off-key-gone/auth.log" "$T/off-no-root/"
printf 'PermitRootLogin no\n' >"$T/no-root.conf"
run_case off-no-root "cp '$T/no-root.conf' $DROP_IN_DIR/00-a.conf; $OFF"
check "root login off: no drop-in" test ! -e "$DROP_IN"
check "root login off: reason given" out_has "root login over SSH is not allowed (PermitRootLogin no)"

mkdir -p "$T/off-match-addr"; cp "$T/off-key-gone/auth.log" "$T/off-match-addr/"
printf 'Match Address 203.0.113.0/24\n    PubkeyAuthentication no\n' >"$T/match.conf"
run_case off-match-addr "cp '$T/match.conf' $DROP_IN_DIR/50-test.conf; $OFF"
check "key login off for the client's address: no drop-in" test ! -e "$DROP_IN"
check "key login off for the client's address: reason names the address" out_has "(for 203.0.113.5)"

mkdir -p "$T/off-overridden"; cp "$T/off-key-gone/auth.log" "$T/off-overridden/"
run_case off-overridden "printf 'Match User root\n    PasswordAuthentication yes\n' >$DROP_IN_DIR/00-a.conf; $OFF"
check "earlier Match block for root wins: ours removed" test ! -e "$DROP_IN"
check "earlier Match block for root wins: reason given" out_has "another sshd setting overrides"
check "earlier Match block for root wins: sshd not reloaded" test ! -e "$FAKE/systemctl.log"

mkdir -p "$T/off-restore"; cp "$T/off-key-gone/auth.log" "$T/off-restore/"
run_case off-restore "printf '# mine\n' >$DROP_IN; printf 'Match User root\n    PasswordAuthentication yes\n' >$DROP_IN_DIR/00-a.conf; $OFF"
eq "previous drop-in put back as it was" "# mine" "$(cat "$DROP_IN" 2>/dev/null)"
check "no leftover temp or backup files" test -z "$(find "$DROP_IN_DIR" -name '00-adminbolt-ssh-key-only.conf.*')"
rm -f "$DROP_IN"

mkdir -p "$T/off-reload-fails"; cp "$T/off-key-gone/auth.log" "$T/off-reload-fails/"; echo 1 >"$T/off-reload-fails/systemctl_rc"
run_case off-reload-fails "$OFF"
eq "failed reload: runs" 0 "$RC"
check "failed reload: drop-in removed" test ! -e "$DROP_IN"
eq "failed reload: reload tried again after removing it" $'reload sshd\nreload sshd' "$(cat "$FAKE/systemctl.log")"
check "failed reload: reason given" out_has "sshd did not reload"

# ---- the option itself ----
run_case opt-empty "ADMINBOLT_INSTALL_SOURCE_ONLY=0 main --ssh-key="
eq "--ssh-key= with no value stops the installer" 1 "$RC"
check "--ssh-key= with no value: says why" out_has "--ssh-key= needs a public key"

for o in --ssh-key-file= --ssh-key-file; do
    run_case opt-file-empty "ADMINBOLT_INSTALL_SOURCE_ONLY=0 main $o"
    eq "$o with no value stops the installer" 1 "$RC"
    check "$o with no value: says why" out_has "--ssh-key-file= needs the path of a file"
done
run_case opt-both "main --ssh-key='$K1' --ssh-key-file=/c4nary"
eq "both options stop the installer" 1 "$RC"
check "both options: says why" out_has "cannot be used together"
run_case opt-both-url "main --ssh-key=https://keys.example.com/k --ssh-key-file=/c4nary"
check "both options, an address: the warning too" out_has WARNING
rm -f "$DROP_IN_DIR"/00-a.conf "$DROP_IN_DIR"/50-test.conf "$DROP_IN"
echo "ssh_key_test: $PASS passed, $FAIL failed"
[[ "$FAIL" -eq 0 ]]
