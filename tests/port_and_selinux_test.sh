#!/usr/bin/env bash
#
# Tests for what install.sh does before and around its first change: the four
# answers of the port 8443 check, SELinux put back after a failed install, the
# chosen channel and version, and options given without a value. No network, no
# root: ss, getenforce, setenforce, logger and /proc are stand-ins.
set -u
INSTALL_SH="$(cd "$(dirname "${1:-$(dirname "$0")/../install.sh}")" && pwd)/$(basename "${1:-install.sh}")"
PASS=0 FAIL=0
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
ok() { PASS=$((PASS + 1)); echo "ok - $1"; }
nok() { FAIL=$((FAIL + 1)); echo "FAILED - $1"; }
eq() { if [[ "$2" == "$3" ]]; then ok "$1"; else nok "$1 (expected: $2, got: $3)"; fi; }
has() { if [[ "$3" == *"$2"* ]]; then ok "$1"; else nok "$1 (missing: $2, in: $3)"; fi; }
hasnt() { if [[ "$3" != *"$2"* ]]; then ok "$1"; else nok "$1 (found: $2)"; fi; }

HEADER='Netid State  Recv-Q Send-Q Local Address:Port Peer Address:Port Process'
mkdir -p "$T/proc/100" "$T/proc/101" "$T/proc/200" "$T/proc/300"
echo '0::/system.slice/bolt-nginx.service' >"$T/proc/100/cgroup"
echo '0::/system.slice/bolt-nginx.service' >"$T/proc/101/cgroup"
echo '0::/system.slice/nginx.service' >"$T/proc/200/cgroup"
echo '0::/user.slice/user-0.slice/session-1.scope' >"$T/proc/300/cgroup"

# port <exit code of ss> <its output>: sets OUT, RC and STEP (step reason).
port() {
    printf '%s' "$2" >"$T/ss.out"
    cat >"$T/child.sh" <<CHILD
ADMINBOLT_INSTALL_SOURCE_ONLY=1
. "$INSTALL_SH"
PROC_DIR="$T/proc"
ss() { cat "$T/ss.out"; echo "ss: warning" >&2; return $1; }
report_step_start() { :; }
report_fail() { echo "\$1 \$2" >"$T/step"; }
check_port_8443
echo GOES-ON
CHILD
    : >"$T/step"
    OUT=$("$BASH" "$T/child.sh" 2>&1)
    RC=$?
    STEP=$(cat "$T/step")
}
nginx() { printf 'tcp   LISTEN 0      511    %s:8443 0.0.0.0:* users:(%s)' "$1" "$2"; }

echo "# port 8443"
port 0 "$HEADER
tcp   LISTEN 0      128    0.0.0.0:22 0.0.0.0:* users:((\"sshd\",pid=300,fd=3))
tcp   LISTEN 0      128    0.0.0.0:18443 0.0.0.0:* users:((\"nginx\",pid=200,fd=3))"
eq "free: goes on" "0 GOES-ON" "$RC ${OUT##*$'\n'}"
port 0 "$HEADER"
eq "nothing listens at all: goes on" "0 GOES-ON" "$RC ${OUT##*$'\n'}"
port 0 "$HEADER
$(nginx 0.0.0.0 '("nginx",pid=101,fd=6),("nginx",pid=100,fd=6)')
$(nginx '[::]' '("nginx",pid=101,fd=7),("nginx",pid=100,fd=7)')"
eq "the bolt-nginx service: goes on" "0 GOES-ON" "$RC ${OUT##*$'\n'}"
has "the bolt-nginx service: says so" "existing bolt-nginx" "$OUT"
port 0 "$HEADER
$(nginx 0.0.0.0 '("nginx",pid=200,fd=6)')"
eq "another nginx: refused" "1 check_port_8443 port_in_use" "$RC $STEP"
has "another nginx: the listener is shown" "pid=200" "$OUT"
hasnt "another nginx: the install does not go on" GOES-ON "$OUT"
port 0 "$HEADER
$(nginx 0.0.0.0 '("httpd",pid=300,fd=6)')"
eq "another program: refused" "1 check_port_8443 port_in_use" "$RC $STEP"
port 0 "$HEADER
$(nginx 127.0.0.1 '("nginx",pid=100,fd=6)')
$(nginx 192.0.2.10 '("nginx",pid=200,fd=6)')"
eq "bolt-nginx on one address, another nginx on the other: refused" "1 check_port_8443 port_in_use" "$RC $STEP"
port 0 "$HEADER
tcp   LISTEN 0      511    0.0.0.0:8443 0.0.0.0:*"
eq "a listener without a process: refused" "1 check_port_8443 port_in_use" "$RC $STEP"
port 0 "$HEADER
$(nginx 0.0.0.0 '("nginx",pid=999,fd=6)')"
eq "a process that is gone: refused" "1 check_port_8443 port_in_use" "$RC $STEP"
port 1 ""
eq "ss failed: refused" "1 check_port_8443 unclassified" "$RC $STEP"
has "ss failed: says the port is not known to be free" "could not be read" "$OUT"
port 1 "$HEADER"
eq "ss failed after its header: refused" "1 check_port_8443 unclassified" "$RC $STEP"
port 0 ""
eq "ss printed nothing: refused" "1 check_port_8443 unclassified" "$RC $STEP"

# selinux <mode> <config line> <commands>: sets OUT, RC, MODE and LINE.
selinux() {
    echo "$1" >"$T/mode"
    printf '# comment\n%s\nSELINUXTYPE=targeted\n' "$2" >"$T/selinux.config"
    cat >"$T/child.sh" <<CHILD
ADMINBOLT_INSTALL_SOURCE_ONLY=1
. "$INSTALL_SH"
REPORT_DIR="$T/spool" REPORT_UNIT_DIR="$T/units" REPORT_SENDER="$T/libexec/send" REPORT_MARKER="$T/marker" REPORT_EUID=0
SELINUX_CONFIG="$T/selinux.config"
SELINUX_ORIGINAL_FILE="$T/state/selinux-before-install"
getenforce() { cat "$T/mode"; }
setenforce() { [ ! -e "$T/setenforce-fails" ] || return 1; [ "\$1" = 1 ] && echo Enforcing >"$T/mode" || echo Permissive >"$T/mode"; }
sed() { if [ "\$1" = -i ]; then command sed "\$2" "\$3" >"$T/sed.tmp" && cat "$T/sed.tmp" >"\$3"; else command sed "\$@"; fi; }
logger() { :; }
ssh_key_install() { :; }
stage_prerequisites() { :; }
stage_configuration() { :; }
report_readiness_check() { :; }
time_total_end() { :; }
stage_install_base_packages() { stage2_prepare_settings; $3
}
main
CHILD
    OUT=$(ADMINBOLT_NO_TELEMETRY=1 "$BASH" "$T/child.sh" 2>&1)
    RC=$?
    MODE=$(cat "$T/mode") LINE=$(grep '^SELINUX=' "$T/selinux.config")
    KEPT=$([[ -e "$T/state/selinux-before-install" ]] && echo kept || echo none)
}

echo "# SELinux"
selinux Enforcing SELINUX=enforcing 'echo "DURING $(getenforce) $(grep ^SELINUX= "$SELINUX_CONFIG")"; exit 1'
has "switched off during the install" "DURING Permissive SELINUX=disabled" "$OUT"
has "the change is stated" "SELinux before the install: Enforcing, SELINUX=enforcing" "$OUT"
eq "failed install: mode and setting are back" "1 Enforcing SELINUX=enforcing none" "$RC $MODE $LINE $KEPT"
has "failed install: says so" "enforcing again, as before the install" "$OUT"
eq "the other lines of the file are kept" "# comment SELINUXTYPE=targeted" "$(grep -v '^SELINUX=' "$T/selinux.config" | paste -sd' ' -)"
selinux Enforcing SELINUX=enforcing 'false'
eq "stopped by a failed command: mode and setting are back" "Enforcing SELINUX=enforcing" "$MODE $LINE"
selinux Enforcing SELINUX=enforcing 'kill -TERM $$; sleep 1'
eq "stopped by a signal: mode and setting are back" "Enforcing SELINUX=enforcing" "$MODE $LINE"
selinux Enforcing SELINUX=enforcing 'kill -HUP $$; sleep 1'
eq "the terminal closed: mode and setting are back" "Enforcing SELINUX=enforcing" "$MODE $LINE"
# Ctrl+C reaches the whole group: the installer, the command of the step and
# the tee that copies its output. What the installer says at its end must not
# get lost with that tee.
interrupted() { # $1 signal, $2 ADMINBOLT_NO_TELEMETRY, $3 the step, $4 reader of all output (default cat to a file); sets OUT and MODE
    local pid
    selinux Enforcing SELINUX=enforcing "$3"
    echo Enforcing >"$T/mode"
    printf 'SELINUX=enforcing\n' >"$T/selinux.config"
    rm -f "$T/ready"
    set -m
    ADMINBOLT_NO_TELEMETRY=$2 ADMINBOLT_INSTALL_REPORT_URL=http://127.0.0.1:9/ "$BASH" -c '"$BASH" "$1" 2>&1 | eval "$2" >"$3"' _ "$T/child.sh" "${4:-trap '' INT TERM; cat}" "$T/out" &
    pid=$!
    set +m
    for _ in $(seq 1 100); do if [[ -e "$T/ready" ]]; then break; fi; sleep 0.1; done
    sleep 0.3
    kill -s "$1" -- "-$pid"
    wait "$pid" 2>/dev/null
    for _ in $(seq 1 60); do if ! pgrep -g "$pid" >/dev/null; then break; fi; sleep 0.1; done
    OUT=$(cat "$T/out") MODE=$(cat "$T/mode")
}
for signal in INT TERM; do
    for quiet in "" 1; do
        for step in "run_or_warn \"touch '$T/ready'; sleep 3\" Step" "run_or_fail \"touch '$T/ready'; sleep 3\" Step"; do
            interrupted "$signal" "$quiet" "$step"
            eq "$signal in ${step%% *} (no telemetry: ${quiet:-0}): SELinux is back" Enforcing "$MODE"
            has "$signal in ${step%% *} (no telemetry: ${quiet:-0}): and the line says so" "SELinux: enforcing again, as before the install." "$OUT"
            interrupted "$signal" "$quiet" "$step" cat
            eq "$signal in ${step%% *} (no telemetry: ${quiet:-0}), the reader of the output is stopped too: SELinux is back" "Enforcing SELINUX=enforcing" "$MODE $(cat "$T/selinux.config")"
        done
    done
done
selinux Enforcing SELINUX=enforcing 'CRITICAL_FAILED=1'
eq "ended with a failed critical component: back" "1 Enforcing SELINUX=enforcing" "$RC $MODE $LINE"
has "and says it before a component is installed by hand" "before you install the failed component by hand" "$OUT"
selinux Enforcing SELINUX=enforcing ':'
eq "succeeded: stays off, nothing kept" "0 Permissive SELINUX=disabled none" "$RC $MODE $LINE $KEPT"
selinux Permissive SELINUX=permissive 'exit 1'
eq "permissive before: permissive after" "1 Permissive SELINUX=permissive" "$RC $MODE $LINE"
selinux Disabled SELINUX=enforcing 'exit 1'
eq "off in the kernel: only the setting goes back" "1 Disabled SELINUX=enforcing" "$RC $MODE $LINE"
selinux Disabled SELINUX=disabled 'exit 1'
eq "off before: nothing changes" "1 Disabled SELINUX=disabled none" "$RC $MODE $LINE $KEPT"
hasnt "off before: nothing is said" "SELinux before the install" "$OUT"
selinux Enforcing SELINUX=enforcing "touch '$T/setenforce-fails'; exit 1"
rm -f "$T/setenforce-fails"
eq "putting back failed: the record stays" "1 SELINUX=enforcing kept" "$RC $LINE $KEPT"
has "putting back failed: says what it was" "could not be put back completely. Before the install it was Enforcing" "$OUT"
selinux Permissive SELINUX=disabled 'exit 1'
eq "after a killed run: a failed rerun puts the first state back" "Enforcing SELINUX=enforcing none" "$MODE $LINE $KEPT"
mkdir -p "$T/state"
printf 'mode=Enforcing\nSELINUX=enforcing\n' >"$T/state/selinux-before-install"
selinux Permissive SELINUX=permissive 'exit 1'
eq "a setting changed since the killed run is kept" "Permissive SELINUX=permissive" "$MODE $LINE"
mkdir -p "$T/state"
printf 'mode=Enforcing\nSELINUX=enforcing\n' >"$T/state/selinux-before-install"
selinux Permissive SELINUX=enforcing 'exit 1'
eq "killed between the mode and the setting: the mode goes back too" "Enforcing SELINUX=enforcing" "$MODE $LINE"
mkdir -p "$T/state"
echo untouched >"$T/target"
ln -s "$T/target" "$T/state/selinux-before-install"
selinux Enforcing SELINUX=enforcing 'exit 1'
eq "a link in place of the record is replaced, not followed" "untouched Enforcing SELINUX=enforcing none" "$(cat "$T/target") $MODE $LINE $KEPT"
mkdir -p "$T/state"
printf 'mode=Enforcing\nSELINUX=x; reboot\n' >"$T/state/selinux-before-install"
selinux Permissive SELINUX=disabled 'exit 1'
eq "a record with another value for the setting does not reach the file" "SELINUX=disabled" "$LINE"
case "$(ADMINBOLT_INSTALL_SOURCE_ONLY=1 bash -c ". '$INSTALL_SH'; echo \$SELINUX_ORIGINAL_FILE")" in
    /var/lib/adminbolt/*) nok "the record is not kept where the panel's web user can write" ;;
    /*) ok "the record is not kept where the panel's web user can write" ;;
    *) nok "the record has a fixed path" ;;
esac

# args <arguments>: main up to Stage 1. Sets OUT, RC, LOGGED and MARKER.
args() {
    rm -f "$T/logged"
    cat >"$T/child.sh" <<CHILD
ADMINBOLT_INSTALL_SOURCE_ONLY=1
. "$INSTALL_SH"
REPORT_DIR="$T/spool" REPORT_UNIT_DIR="$T/units" REPORT_SENDER="$T/libexec/send" REPORT_MARKER="$T/marker" REPORT_EUID=0
logger() { echo "\$* marker=\$INSTALL_MARKER_CREATED" >>"$T/logged"; }
stage_prerequisites() { echo REACHED-STAGE1; exit 0; }
main $( (($# == 0)) || printf '%q ' "$@")
CHILD
    OUT=$(ADMINBOLT_NO_TELEMETRY=1 "$BASH" "$T/child.sh" 2>&1)
    RC=$?
    LOGGED=$(cat "$T/logged" 2>/dev/null)
}
echo "# channel, version and options without a value"
args --source=staging --version=1.9.11-v1
has "channel and version are printed" "Selected: channel staging, bolt-panel 1.9.11-v1" "$OUT"
has "and logged before the first change" "Selected: channel staging, bolt-panel 1.9.11-v1 marker=0" "$LOGGED"
eq "printed before Stage 1" "Selected REACHED-STAGE1" "$(grep -oE '^Selected|^REACHED-STAGE1' <<<"$OUT" | paste -sd' ' -)"
args
has "the defaults are named" "Selected: channel default (the repository set up by bolt-repo), bolt-panel newest in that channel" "$OUT"
for option in --source --version --package; do
    args "$option="
    eq "$option= is refused" "1 " "$RC $LOGGED"
    has "$option=: says why" "$option= needs a value" "$OUT"
    hasnt "$option=: the install does not start" REACHED-STAGE1 "$OUT"
done
args --auto-upgrade=1 --show-percentages --version=
has "an empty --version= from get.adminbolt.com installs the newest, as before" REACHED-STAGE1 "$OUT"
args --auto-upgrade=1 --source=
eq "an empty --source= is refused for everybody" 1 "$RC"
args --source= --source=staging --version= --version=1.9.11-v1
has "the last value of an option counts" "Selected: channel staging, bolt-panel 1.9.11-v1" "$OUT"
args --package= --package=bolt-php=8.4.14-1.el9 --source=staging
eq "an empty --package= is refused next to a good one, and --source= does not hide it" "1 " "$RC $LOGGED"
args --auto-upgrade=1 --package=
eq "an empty --package= is refused for everybody" "1 " "$RC $LOGGED"
args --package=bolt-php=
eq "a --package= without the version is refused" "1 " "$RC $LOGGED"
args --package=bolt-php=8.4.14-1.el9 --package=bolt-nginx=1.30.3-1
has "two pinned packages are accepted" REACHED-STAGE1 "$OUT"
# --channel= only names what started the install and --auto-upgrade= has no
# effect: both go on without a value. Every other option is refused.
for option in $(grep -oE '^ {12}--[a-z-]+=\*' "$INSTALL_SH" | tr -d ' *'); do
    for value in '' ' ' $'\n' $' \t '; do
        args "$option$value"
        case "$option" in
            --channel=|--auto-upgrade=) eq "$option with nothing in it goes on" "0 yes" "$RC $([[ "$OUT" == *REACHED-STAGE1* ]] && echo yes)" ;;
            *) eq "$option with nothing in it ($(printf %q "$value")) is refused before any change" "1  no" "$RC $LOGGED $([[ "$OUT" == *REACHED-STAGE1* ]] && echo yes || echo no)" ;;
        esac
    done
done
args '--version=1.9.11;reboot'
eq "a version with other characters is refused" 1 "$RC"

echo
echo "# passed: $PASS, failed: $FAIL"
((FAIL == 0))
