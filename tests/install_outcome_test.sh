#!/usr/bin/env bash
#
# Tests for what the end of an install says and how it exits (AB-1379), and
# for steps that wait for an external repository (AB-472), and for the local
# install log (AB-2233). No network, no
# root: bolt-cli, semanage, curl and the rest are fakes on PATH, and
# install.sh is loaded with ADMINBOLT_INSTALL_SOURCE_ONLY=1 so the install
# itself never runs; single functions and stage_configuration are called.
#
#   Linux:  bash tests/install_outcome_test.sh
#   macOS:  "$(brew --prefix)/bin/bash" tests/install_outcome_test.sh
# INSTALL_SH=/path/to/install.sh runs the same tests against another copy.
#
# shellcheck disable=SC2030,SC2031,SC2034,SC2329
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
eq() { if [[ "$2" == "$3" ]]; then ok "$1"; else nok "$1" "expected '$2', got '$3'"; fi; }
has() { if grep -qF -- "$2" <<<"$3"; then ok "$1"; else nok "$1" "'$2' not in output"; fi; }
hasnt() { if grep -qF -- "$2" <<<"$3"; then nok "$1" "'$2' in output"; else ok "$1"; fi; }

strip() { sed 's/\x1b\[[0-9;]*m//g'; }

mkdir -p "$T/bin"
# bolt-cli: records its arguments; a command listed in $FAKE_DIR/fail fails
# with the text after the first tab of its line, on stderr.
cat >"$T/bin/bolt-cli" <<'EOF'
#!/usr/bin/env bash
echo "$*" >>"$FAKE_DIR/bolt-cli.log"
while IFS=$'\t' read -r pattern message; do
    [[ -n "$pattern" && "$*" == *"$pattern"* ]] || continue
    printf '%s\n' "$message" >&2
    exit 1
done <"$FAKE_DIR/fail"
[[ "$1" == admin-sso-generate ]] && echo "https://203.0.113.5:8443/sso/token"
exit 0
EOF
# rpm: nothing is installed, except the packages $FAKE_DIR/rpm-installed
# lists (rpm -q <name>). curl: every repository answers unless
# $FAKE_DIR/curl-down lists a pattern of its URL.
cat >"$T/bin/rpm" <<'EOF'
#!/usr/bin/env bash
for a in "$@"; do pkg="$a"; done
[[ -f "$FAKE_DIR/rpm-installed" ]] && grep -qxF -- "$pkg" "$FAKE_DIR/rpm-installed" && exit 0
exit 1
EOF
cat >"$T/bin/curl" <<'EOF'
#!/usr/bin/env bash
for a in "$@"; do url="$a"; done
while read -r p; do [[ -n "$p" && "$url" == *"$p"* ]] && exit 7; done <"$FAKE_DIR/curl-down"
exit 0
EOF
printf '#!/usr/bin/env bash\nexit 0\n' >"$T/bin/systemctl"
printf "#!/usr/bin/env bash\nexit 0\n" >"$T/bin/bolt-php"
printf '#!/usr/bin/env bash\nexit 1\n' >"$T/bin/mysqladmin"
cp "$T/bin/mysqladmin" "$T/bin/mariadb-admin"
chmod +x "$T/bin/"*

# Runs stage_configuration; $1 = lines "<bolt-cli pattern>\t<error>", $2 =
# URL patterns that do not answer. Leaves out, err, bolt-cli.log and vars in
# the run directory, whose path it prints.
run_stage3() {
    local dir; dir=$(mktemp -d "$T/run.XXXX")
    printf '%b' "${1:-}" >"$dir/fail"
    printf '%b' "${2:-}" >"$dir/curl-down"
    printf '%b' "${TEST_RPM_INSTALLED:-}" >"$dir/rpm-installed"
    : >"$dir/bolt-cli.log"
    # AB-2480: TEST_CPANEL=1 puts cPanel on the fake server.
    [[ "${TEST_CPANEL:-0}" == 1 ]] && : >"$dir/cpanel"
    (
        export FAKE_DIR="$dir" PATH="$T/bin:$PATH"
        # shellcheck source=../install.sh
        ADMINBOLT_INSTALL_SOURCE_ONLY=1 . "$INSTALL_SH"
        set +e
        report_step_start() { :; }
        report_step_result() { :; }
        report_fail() { :; }
        print_progress() { :; }
        check_agent_setup_at_end() { :; }
        ssh_password_login_off() { :; }
        sleep() { :; }
        ADMIN_EMAIL="${TEST_EMAIL:-}"
        ROOT_MY_CNF="$dir/my.cnf" AGENT_CONF="$dir/agent.conf"
        CPANEL_BINARY="$dir/cpanel"
        SKIP_APACHE="${TEST_SKIP_APACHE:-0}" CPANEL_CONVERSION="${TEST_CPANEL_CONVERSION:-0}"
        stage_configuration >"$dir/out" 2>&1
        {
            echo "CRITICAL_FAILED=$CRITICAL_FAILED"
            echo "FAILED=${#FAILED_STEPS[@]}"
            echo "DEFERRED=${DEFERRED_STEPS[*]:-}"
            echo "REPORT_FAILED_OPTIONAL=${REPORT_FAILED_OPTIONAL:-}"
            echo "REPORT_CUTOVER_STEPS=${REPORT_CUTOVER_STEPS:-}"
            echo "CONVERSION=${#CONVERSION_STEPS[@]}"
        } >"$dir/vars"
    )
    echo "$dir"
}

# ---------------------------------------------------------------- AB-1379
echo "# a clean install"
d=$(run_stage3)
out=$(strip <"$d/out")
has "says completed successfully" "Installation Completed Successfully" "$out"
hasnt "lists no failed steps" "Failed steps" "$out"
has "no critical failure" "CRITICAL_FAILED=0" "$(cat "$d/vars")"

echo "# a critical component fails"
d=$(run_stage3 'manage-postfix --action=install\tError: Unable to find a match: postfix\n')
out=$(strip <"$d/out")
has "lists the failed step with its error" "CRITICAL Postfix: Error: Unable to find a match: postfix" "$out"
has "says incomplete" "Installation Incomplete: critical components failed" "$out"
hasnt "does not say completed successfully" "Installation Completed Successfully" "$out"
has "marks the install as failed" "CRITICAL_FAILED=1" "$(cat "$d/vars")"

echo "# a non-critical step fails"
d=$(run_stage3 'manage-redis --action=install\tredis: failed to start\n')
out=$(strip <"$d/out")
has "completes with warnings" "Installation Completed With Warnings" "$out"
has "lists it as a warning" "WARNING  Redis: redis: failed to start" "$out"
has "exit status stays 0" "CRITICAL_FAILED=0" "$(cat "$d/vars")"

echo "# QA finding 2: a refused trial next to a critical failure"
d=$(TEST_EMAIL=lukasz.n+ab1379@adminbolt.com run_stage3 'manage-mariadb\tError: Failed to download metadata for repo mariadb\nrequest-trial-license\trefused\n')
out=$(strip <"$d/out")
has "the trial note is there" "Trial licence not issued" "$out"
hasnt "and does not claim the installation succeeded" "The installation itself succeeded" "$out"
d=$(TEST_EMAIL=lukasz.n+ab1379@adminbolt.com run_stage3 'request-trial-license\trefused\n')
has "a complete install still says it succeeded" "The installation itself succeeded" "$(strip <"$d/out")"

echo "# QA finding 2: an install that stops early still lists what failed"
early() {
    (
        export FAKE_DIR="$1" PATH="$T/bin:$PATH"
        # shellcheck source=../install.sh
        ADMINBOLT_INSTALL_SOURCE_ONLY=1 . "$INSTALL_SH"
        REPORT_MODE=off
        report_fail() { :; }
        report_step_start() { :; }
        report_step_result() { :; }
        trap report_on_exit EXIT
        run_or_warn "bolt-cli manage-redis --action=install" "Redis" redis
        run_or_fail "bolt-cli connect-bolt-agent-with-panel" "Connect bolt-agent to panel" agent_panel_connect
        echo "not reached"
    ) >"$1/out" 2>&1
    echo $? >"$1/rc"
}
d=$(mktemp -d "$T/early.XXXX")
printf 'manage-redis\tredis: failed to start\nconnect-bolt-agent-with-panel\tagent unreachable\n' >"$d/fail"; : >"$d/curl-down"
early "$d"
out=$(strip <"$d/out")
eq "exits non-zero" "1" "$(cat "$d/rc")"
has "names the step that stopped it" "STOPPED  Connect bolt-agent to panel: failed, the installation cannot go on without it" "$out"
has "lists the step that failed before" "WARNING  Redis: redis: failed to start" "$out"
has "says it stopped early" "Installation stopped early (exit status 1)." "$out"
hasnt "nothing after the stop ran" "not reached" "$out"

# ---------------------------------------------------------------- AB-472
echo "# PHP 8.4 while Remi cannot be reached (bolt-agent says so)"
d=$(run_stage3 'manage-php --action=install --php-version=8.4\tRemi repository unreachable: neither cdn.remirepo.net nor any of its fallback mirrors answered\n')
out=$(strip <"$d/out")
vars=$(cat "$d/vars")
has "PHP 8.4 is deferred, not failed" "NOTE: PHP 8.4 deferred: the Remi package repository cannot be reached right now." "$out"
has "the summary lists it as deferred" "DEFERRED  PHP 8.4: waits for the Remi package repository" "$out"
has "and says it finishes on its own" "finishes it as soon as the repository answers" "$out"
has "the install completes" "Installation Completed: deferred parts follow" "$out"
hasnt "nothing is critical" "CRITICAL" "$out"
has "exit status 0" "CRITICAL_FAILED=0" "$vars"
has "no failed step" "FAILED=0" "$vars"
has "reported as an optional failure" "REPORT_FAILED_OPTIONAL=php84" "$vars"
hasnt "the PHP 8.4 profile is not run" "manage-php-default-profile" "$(cat "$d/bolt-cli.log")"
has "the post-install setup is still queued" "post-install-provision" "$(cat "$d/bolt-cli.log")"

echo "# PHP 8.4 while Remi cannot be reached (an older agent: dnf's words, Remi down now)"
d=$(run_stage3 "manage-php --action=install --php-version=8.4\tError: Failed to download metadata for repo 'remi-safe': Cannot download repomd.xml\n" 'remirepo.net\nmirror.23m.com\nukfast\nteam-cymru\n')
has "deferred as well" "DEFERRED  PHP 8.4" "$(strip <"$d/out")"
has "exit status 0" "CRITICAL_FAILED=0" "$(cat "$d/vars")"
d=$(run_stage3 "manage-php --action=install --php-version=8.4\tError: Failed to download metadata for repo 'remi-safe': Cannot download repomd.xml\n")
has "but critical when Remi answers by now" "CRITICAL PHP 8.4" "$(strip <"$d/out")"

echo "# PHP 8.4: Remi answers but dnf failed on its metadata (review of AB-472)"
d=$(run_stage3 'manage-php --action=install --php-version=8.4\tThe Remi repository answers, but dnf could not load its metadata: rpmdb open failed\nReason code: remi_metadata_failed\n' 'remirepo.net\nmirror.23m.com\nukfast\nteam-cymru\n')
has "it is critical, not deferred" "CRITICAL PHP 8.4" "$(strip <"$d/out")"
has "exit status 1" "CRITICAL_FAILED=1" "$(cat "$d/vars")"

echo "# Stage 1 probe waits only for its own checks"
has "the probe waits for its own pids" 'wait "${pids[@]}"' "$(sed -n '/^probe_external_repositories() {/,/^}/p' "$INSTALL_SH")"
hasnt "no bare wait" "$(printf '    wait\n')" "$(sed -n '/^probe_external_repositories() {/,/^}/p' "$INSTALL_SH" | grep -x '    wait')"

echo "# PHP 8.4 fails for another reason"
d=$(run_stage3 'manage-php --action=install --php-version=8.4\tError: Unable to find a match: php84-php-fpm\n')
out=$(strip <"$d/out")
has "it stays critical" "CRITICAL PHP 8.4: Error: Unable to find a match: php84-php-fpm" "$out"
has "the install is incomplete" "Installation Incomplete" "$out"
has "exit status 1" "CRITICAL_FAILED=1" "$(cat "$d/vars")"
hasnt "the profile is not applied to a missing PHP" "manage-php-default-profile" "$(cat "$d/bolt-cli.log")"

echo "# Remi only: another step mentioning a down repository is not deferred"
d=$(run_stage3 'manage-postfix --action=install\tRemi repository unreachable\n')
has "Postfix stays critical" "CRITICAL Postfix" "$(strip <"$d/out")"

echo "# Stage 1 probe"
probe() {
    local dir; dir=$(mktemp -d "$T/probe.XXXX")
    printf '%b' "$1" >"$dir/curl-down"
    (
        export FAKE_DIR="$dir" PATH="$T/bin:$PATH"
        # shellcheck source=../install.sh
        ADMINBOLT_INSTALL_SOURCE_ONLY=1 . "$INSTALL_SH"
        probe_external_repositories
        echo "rc=$?"
    ) 2>&1 | strip
}
out=$(probe '')
has "all answer" "External package repositories answer (Remi, EPEL, MariaDB)" "$out"
out=$(probe 'remirepo.net\nmirror.23m.com\nukfast\nteam-cymru\nmariadb\n')
has "Remi down is said" "The Remi package repository does not answer. The panel installs without it" "$out"
has "MariaDB down is said" "The MariaDB package repository does not answer." "$out"
hasnt "EPEL answers" "EPEL" "$out"
has "the probe never stops the install" "rc=0" "$out"
out=$(probe 'cdn.remirepo.net\n')
has "one Remi mirror is enough" "External package repositories answer" "$out"

echo "# QA finding 1: SELinux policy store"
selinux() {
    local mode="$1" semanage="$2" store="$3" dir; dir=$(mktemp -d "$T/se.XXXX")
    printf 'SELINUX=%s\nSELINUXTYPE=targeted\n' "$mode" >"$dir/config"
    mkdir -p "$dir/bin" "$dir/store"
    [[ "$store" == yes ]] && mkdir -p "$dir/store/targeted/active"
    case "$semanage" in
        ok) printf '#!/usr/bin/env bash\necho "Login Name  SELinux User"\nexit 0\n' >"$dir/bin/semanage" ;;
        nostore) printf '#!/usr/bin/env bash\necho "ValueError: SELinux policy is not managed or store cannot be accessed." >&2\nexit 1\n' >"$dir/bin/semanage" ;;
        other) printf '#!/usr/bin/env bash\necho "semanage: something else" >&2\nexit 1\n' >"$dir/bin/semanage" ;;
    esac
    [[ -f "$dir/bin/semanage" ]] && chmod +x "$dir/bin/semanage"
    (
        # Only the fakes and the coreutils the check uses: no semanage of the host.
        export PATH="$dir/bin:/usr/bin:/bin"
        # shellcheck source=../install.sh
        ADMINBOLT_INSTALL_SOURCE_ONLY=1 . "$INSTALL_SH"
        SELINUX_CONFIG_FILE="$dir/config" SELINUX_STORE_ROOT="$dir/store"
        export SELINUX_CONFIG_FILE SELINUX_STORE_ROOT
        check_selinux_state
    ) >"$dir/out" 2>&1
    echo "$?:$dir"
}
r=$(selinux enforcing ok yes); eq "enforcing with a usable store (selinux=0 on a stock image) installs" "0" "${r%%:*}"
r=$(selinux enforcing nostore no); eq "enforcing without a usable store is refused" "1" "${r%%:*}"
has "and says what to do" "set SELINUX=disabled" "$(cat "${r#*:}/out")"
r=$(selinux permissive nostore no); eq "permissive without a usable store is refused" "1" "${r%%:*}"
r=$(selinux enforcing other yes); eq "another semanage error is left to the package steps" "0" "${r%%:*}"
r=$(selinux disabled nostore no); eq "SELINUX=disabled needs no store" "0" "${r%%:*}"
r=$(selinux enforcing none yes); eq "without semanage, the store directory is enough" "0" "${r%%:*}"
r=$(selinux enforcing none no); eq "without semanage and without the store, refused" "1" "${r%%:*}"
hasnt "the kernel command line is not read" "selinux=0" "$(sed -n '/^check_selinux_state() {/,/^}/p' "$INSTALL_SH" | grep -v '^\s*#')"

# ---------------------------------------------------------------- AB-2480
# bolt-migrate converts a live cPanel server in place by running this
# installer next to cPanel, whose packages still own mail and DNS. The dnf
# errors are the ones of the AB-2338 live run.
conv_fail='manage-powerdns --action=install\tProblem: package cpanel-pdns-5.1.5-1.cp138~el9.x86_64 from @System conflicts with pdns provided by pdns-5.0.8-1pdns.el9.x86_64\n'
conv_fail+='manage-postfix --action=install\t- installed package cpanel-exim-4.100.1-1.cp130~el9.x86_64 obsoletes postfix provided by postfix-2:3.5.25-3.el9_8.x86_64 from appstream\n'
conv_fail+='manage-dovecot --action=install\tfile /etc/dovecot/dovecot.conf from install of dovecot-1:2.3.16-18.el9_8.8.x86_64 conflicts with file from package cpanel-dovecot-2.4.5-1.cp132~el9.x86_64\n'
conv_fail+='manage-postfix-profiles --action=install\tFailed to apply Postfix default settings: postfix: command not found\n'
cpanel_pkgs='cpanel-pdns\ncpanel-exim\ncpanel-dovecot\n'

echo "# a conversion of a live cPanel server (cPanel installed, --skip-apache as every bolt-migrate passes)"
d=$(TEST_CPANEL=1 TEST_SKIP_APACHE=1 TEST_RPM_INSTALLED="$cpanel_pkgs" run_stage3 "$conv_fail")
out=$(strip <"$d/out")
vars=$(cat "$d/vars")
has "Postfix is left to the conversion" "CONVERSION  Postfix: cPanel's cpanel-exim still owns it, installed at the cutover" "$out"
has "Dovecot is left to the conversion" "CONVERSION  Dovecot: cPanel's cpanel-dovecot still owns it, installed at the cutover" "$out"
has "PowerDNS is left to the conversion" "CONVERSION  PowerDNS: cPanel's cpanel-pdns still owns it, installed at the cutover" "$out"
has "the Postfix profiles follow Postfix" "CONVERSION  Postfix profiles: cPanel's cpanel-exim still owns it" "$out"
# AB-2618: one line each, said before anything runs; dnf is never asked, so
# no red failure and no rpm conflict list on a live cPanel server.
has "each step says so in one line" "CONVERSION: Postfix: cPanel's cpanel-exim owns it now, installed at the cutover" "$out"
has "PowerDNS in one line" "CONVERSION: PowerDNS: cPanel's cpanel-pdns owns it now, installed at the cutover" "$out"
has "Dovecot in one line" "CONVERSION: Dovecot: cPanel's cpanel-dovecot owns it now, installed at the cutover" "$out"
has "Postfix profiles in one line" "CONVERSION: Postfix profiles: cPanel's cpanel-exim owns it now, installed at the cutover" "$out"
has "Dovecot profiles in one line" "CONVERSION: Dovecot profiles: cPanel's cpanel-dovecot owns it now, installed at the cutover" "$out"
has "System email in one line" "CONVERSION: System email: cPanel's cpanel-exim owns it now, installed at the cutover" "$out"
hasnt "no rpm conflict line" "conflicts with" "$out"
hasnt "no obsoletes line" "obsoletes postfix" "$out"
hasnt "no failure line" "failed (continuing)" "$out"
log=$(cat "$d/bolt-cli.log")
for c in manage-powerdns manage-postfix manage-dovecot manage-postfix-profiles manage-dovecot-profiles manage-system-email-account; do
    hasnt "$c is not run" "$c --action=install" "$log"
done
has "Redis still runs" "manage-redis --action=install" "$log"
has "the summary names the section" "Left to the conversion: cPanel still owns them (6)" "$out"
has "the install completes" "Installation Completed: mail and DNS follow at cutover" "$out"
hasnt "nothing is critical" "CRITICAL" "$out"
hasnt "nothing is listed as failed" "Failed steps" "$out"
has "exit status 0" "CRITICAL_FAILED=0" "$vars"
has "no failed step" "FAILED=0" "$vars"
has "six steps left to the conversion" "CONVERSION=6" "$vars"
# AB-2447: reported as left to the cutover, not as failed optional steps.
has "reported as left to the cutover" "REPORT_CUTOVER_STEPS=powerdns postfix dovecot postfix_profiles dovecot_profiles system_email" "$vars"
has "not reported as optional failures" "REPORT_FAILED_OPTIONAL=" "$(grep '^REPORT_FAILED_OPTIONAL=' <<<"$vars")"
hasnt "no step left to the cutover among the optional failures" "postfix" "$(grep '^REPORT_FAILED_OPTIONAL=' <<<"$vars")"
has "the Stage 3 line says it completed" "Stage 3 completed: all post-install actions done" "$out"

echo "# the same with --cpanel-conversion (bolt-migrate with AB-2480 passes it)"
d=$(TEST_CPANEL=1 TEST_CPANEL_CONVERSION=1 TEST_RPM_INSTALLED="$cpanel_pkgs" run_stage3 "$conv_fail")
has "Postfix is left to the conversion" "CONVERSION  Postfix: cPanel's cpanel-exim" "$(strip <"$d/out")"
has "exit status 0" "CRITICAL_FAILED=0" "$(cat "$d/vars")"

echo "# a fresh install without cPanel: a failed Postfix still fails the install (AB-1379)"
d=$(TEST_SKIP_APACHE=1 run_stage3 "$conv_fail")
out=$(strip <"$d/out")
has "Postfix is critical" "CRITICAL Postfix: - installed package cpanel-exim" "$out"
has "Dovecot is critical" "CRITICAL Dovecot:" "$out"
has "the install is incomplete" "Installation Incomplete: critical components failed" "$out"
hasnt "nothing is left to a conversion" "CONVERSION" "$out"
has "exit status 1" "CRITICAL_FAILED=1" "$(cat "$d/vars")"
d=$(TEST_CPANEL_CONVERSION=1 run_stage3 'manage-postfix --action=install\tError: Unable to find a match: postfix\n')
has "--cpanel-conversion on a server without cPanel's packages changes nothing" "CRITICAL Postfix: Error: Unable to find a match: postfix" "$(strip <"$d/out")"
has "exit status 1" "CRITICAL_FAILED=1" "$(cat "$d/vars")"

echo "# a conversion where cPanel does not own the failed component"
d=$(TEST_CPANEL=1 TEST_SKIP_APACHE=1 TEST_RPM_INSTALLED='cpanel-pdns\ncpanel-dovecot\n' run_stage3 'manage-postfix --action=install\tError: Unable to find a match: postfix\n')
has "Postfix is critical without cpanel-exim" "CRITICAL Postfix: Error: Unable to find a match: postfix" "$(strip <"$d/out")"
has "exit status 1" "CRITICAL_FAILED=1" "$(cat "$d/vars")"

echo "# cPanel installed but no conversion (no --skip-apache, no --cpanel-conversion)"
d=$(TEST_CPANEL=1 TEST_RPM_INSTALLED="$cpanel_pkgs" run_stage3 "$conv_fail")
has "Postfix stays critical" "CRITICAL Postfix" "$(strip <"$d/out")"
has "exit status 1" "CRITICAL_FAILED=1" "$(cat "$d/vars")"

echo "# a conversion where a component cPanel does not own fails"
d=$(TEST_CPANEL=1 TEST_SKIP_APACHE=1 TEST_RPM_INSTALLED="$cpanel_pkgs" run_stage3 "${conv_fail}manage-php --action=install --php-version=8.4\tError: Unable to find a match: php84-php-fpm\nmanage-redis --action=install\tredis: failed to start\n")
out=$(strip <"$d/out")
has "PHP 8.4 stays critical" "CRITICAL PHP 8.4: Error: Unable to find a match: php84-php-fpm" "$out"
has "Redis stays a warning" "WARNING  Redis: redis: failed to start" "$out"
has "Postfix is still left to the conversion" "CONVERSION  Postfix:" "$out"
has "the install is incomplete" "Installation Incomplete: critical components failed" "$out"
has "exit status 1" "CRITICAL_FAILED=1" "$(cat "$d/vars")"

# ---------------------------------------------------------------------------
# The local install log (AB-2233): the real main() with the stages replaced,
# once through pipes and once at a terminal. REPORT_EUID fakes root and the log
# goes to a temporary directory.
# ---------------------------------------------------------------------------
check() { local n="$1"; shift; if "$@"; then ok "$n"; else nok "$n"; fi; }
# Not cmp: diffutils may be missing where this runs.
same_bytes() { [[ "$(sha256sum <"$1")" == "$(sha256sum <"$2")" ]]; }
file_has() { if grep -qF -e "$2" "$3"; then ok "$1"; else nok "$1" "'$2' not in $(cat "$3" 2>/dev/null)"; fi; }
file_lacks() { if grep -qF -e "$2" "$3"; then nok "$1" "'$2' in $(grep -F -e "$2" "$3")"; else ok "$1"; fi; }

# script_for <name> <body of Stage 1> [extra setup]: a run of the real main
# whose first stage is the body. The log is $T/<name>/log.
script_for() {
    local d="$T/$1"
    mkdir -p "$d"
    cat >"$d/run.sh" <<EOF
export ADMINBOLT_INSTALL_SOURCE_ONLY=1
source "$INSTALL_SH"
REPORT_EUID=0; INSTALL_LOG="$d/log"; REPORT_MARKER="$d/marker"; D="$d"
time_section_end() { :; }; time_total_end() { :; }; report_readiness_check() { :; }
stage_install_base_packages() { :; }; stage_configuration() { :; }
stage_prerequisites() {
$2
}
${3:-}
main --no-telemetry "\$@"
EOF
}
# run <name> [main arguments]: stdout and stderr to files of their own.
run() {
    local d="$T/$1"
    shift
    bash "$d/run.sh" "$@" >"$d/out" 2>"$d/err" </dev/null
    RC=$?
}
# tty_run <name> [main arguments]: at a terminal; what it showed goes to out.
tty_run() {
    local d="$T/$1"
    shift
    python3 -c 'import os, pty, sys
status = pty.spawn(sys.argv[1:])
sys.exit(os.waitstatus_to_exitcode(status))' bash "$d/run.sh" "$@" >"$d/out" </dev/null
    RC=$?
}
# The log without the header and the timestamps.
body() { grep -v '^=====' "$1" | sed -E 's/^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]{8}Z //'; }
NO_LOG='install_log_start() { :; }'

# ---------------------------------------------------------------------------
# What the screen shows and how the run ends do not change
# ---------------------------------------------------------------------------
STAGE='
    print_info "to stdout"
    echo "to stderr" >&2
    print_success "stdout again"
    printf "Downloading 10%%\rDownloading 100%%\n"
    if [[ -t 1 ]]; then echo "stdout is a terminal"; fi
    if [[ -t 2 ]]; then echo "stderr is a terminal"; fi
    printf "no newline at the end"
    exit "${WANT_RC:-0}"'
script_for same "$STAGE"
script_for same-off "$STAGE" "$NO_LOG"
for rc in 0 3; do
    export WANT_RC=$rc
    run same
    eq "pipes, exit $rc: exit code" "$rc" "$RC"
    run same-off
    cp "$T/same/out" "$T/same/seen"
    # A failed run adds the path of the log and nothing else.
    ((rc == 0)) || printf '\nThe full log of this install is in %s\n' "$T/same/log" >>"$T/same-off/out"
    check "pipes, exit $rc: stdout byte for byte" same_bytes "$T/same-off/out" "$T/same/seen"
    check "pipes, exit $rc: stderr byte for byte" same_bytes "$T/same-off/err" "$T/same/err"
    tty_run same
    eq "terminal, exit $rc: exit code" "$rc" "$RC"
    cp "$T/same/out" "$T/same/seen"
    tty_run same-off
    ((rc == 0)) || printf '\r\nThe full log of this install is in %s\r\n' "$T/same/log" >>"$T/same-off/out"
    check "terminal, exit $rc: screen byte for byte" same_bytes "$T/same-off/out" "$T/same/seen"
    file_has "terminal, exit $rc: stdout stays a terminal" "stdout is a terminal" "$T/same/seen"
    file_has "terminal, exit $rc: stderr stays a terminal" "stderr is a terminal" "$T/same/seen"
done
unset WANT_RC

# ---------------------------------------------------------------------------
# What the log holds
# ---------------------------------------------------------------------------
script_for content "$STAGE"
run content
log="$T/content/log"
eq "mode 0600" 600 "$(stat -c %a "$log")"
eq "owned by the user that installs (root on a server)" "$(id -u)" "$(stat -c %u "$log")"
file_has "stderr is in the log" "to stderr" "$log"
file_has "the notice printed before the first stage is in the log" "Install report is off" "$log"
file_has "a redrawn line is kept as it ended" "Z Downloading 100%" "$log"
file_lacks "not as it was before" "Downloading 10%D" "$log"
file_has "an unterminated last line is kept" "no newline at the end" "$log"
check "no escape characters" bash -c '! grep -q $'\''\e'\'' "$1"' _ "$log"
check "every line after the header has a UTC timestamp" \
    bash -c '! tail -n +2 "$1" | grep -qvE "^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z "' _ "$log"
header_re='^===== AdminBolt install started [0-9-]{10}T[0-9:]{8}Z, install ID [0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12} =====$'
check "header with start time and install ID, also with --no-telemetry" grep -qE "$header_re" <(head -n 1 "$log")

# A second run appends.
first=$(cat "$log")
chmod 644 "$log"
run content
eq "a second run keeps the first" "$first" "$(head -n "$(wc -l <<<"$first")" "$log")"
eq "a second run: two headers" 2 "$(grep -cE "$header_re" "$log")"
eq "a second run: two install IDs" 2 "$(grep -E "$header_re" "$log" | awk '{print $(NF-1)}' | sort -u | wc -l)"
eq "a second run restores mode 0600" 600 "$(stat -c %a "$log")"

# With the install report on, the header carries the ID that is reported.
script_for reported 'echo "REPORTED=$INSTALL_ID"' '_report_install_timer() { :; }
REPORT_DIR="$D/spool"; REPORT_URL=http://127.0.0.1:1/x; REPORT_DEFAULT_URL="$REPORT_URL"'
sed -i 's/^main --no-telemetry /main /' "$T/reported/run.sh"
run reported
id=$(sed -n 's/^REPORTED=//p' "$T/reported/out")
check "report on: there is an install ID" test -n "$id"
file_has "report on: the header has the reported install ID" "install ID ${id} =====" "$T/reported/log"

# ---------------------------------------------------------------------------
# Passwords, keys and sign-in links
# ---------------------------------------------------------------------------
SECRET=S3cretValue
cat >"$T/secrets.txt" <<EOF
https://203.0.113.7:8443/admin/sso-login/${SECRET}1
https://panel.example.com:8443/reseller/sso-login/${SECRET}2
https://example.com/login?token=${SECRET}3
password=${SECRET}4
DB_PASSWORD="${SECRET}5 with space"
+ MYSQL_PWD_SECRET=${SECRET}6
APP_KEY=base64:${SECRET}7
licence_key: ${SECRET}8
--password ${SECRET}9
--license-key=${SECRET}10
redis://admin:${SECRET}11/a@b@127.0.0.1:6379
ALTER USER 'root'@'localhost' IDENTIFIED BY '${SECRET}12';
Authorization: Bearer ${SECRET}13
{"api_key": "${SECRET}14"}
Could not download the SSH key from https://keys.example.com/${SECRET}15
-----BEGIN OPENSSH PRIVATE KEY-----
${SECRET}16
-----END OPENSSH PRIVATE KEY-----
'password' => '${SECRET}17',
after the key
EOF
cat >"$T/plain.txt" <<'EOF'
Password: the one you set in the setup wizard that opens with the link above
Reset the admin password:  bolt-cli reset-admin-account-password
SSH password login for root left on: sshd did not reload
set [dbservers.mariadb] user= and password= there
(MariaDB-server, /root/.my.cnf [client] user= and password=) copied into
  passwd-0.80-12.el9.x86_64
--ssh-key=<public key|https URL>
New one-time sign-in link: bolt-cli admin-sso-generate
https://mirror.adminbolt.com/pulp/content/adminbolt/processors/x.rpm
EOF
script_for secrets 'cat "'"$T"'/secrets.txt" "'"$T"'/plain.txt"'
run secrets
log="$T/secrets/log"
file_lacks "no secret reaches the log" "$SECRET" "$log"
eq "the screen still shows them all" 17 "$(grep -o "${SECRET}[0-9]*" "$T/secrets/out" | wc -l)"
file_has "a removed sign-in link is marked" "<sign-in link removed>" "$log"
file_has "the line after a private key is kept" "after the key" "$log"
while IFS= read -r line; do
    file_has "kept as printed: $line" "$line" "$log"
done <"$T/plain.txt"

# The closing banner of the real Stage 3 prints the link this way.
script_for banner 'echo -e "${BOLD}${CYAN}--- Access ---${NC}\n${GREEN}Admin Panel:${NC}\n${BOLD}https://198.51.100.2:8443/admin/sso-login/'"$SECRET"'${NC}\n"'
run banner
file_lacks "banner: the sign-in link is not logged" "$SECRET" "$T/banner/log"

# ---------------------------------------------------------------------------
# A log that cannot be written does not stop the install
# ---------------------------------------------------------------------------
BIG='
    for i in $(seq 1 200); do echo "line $i ........................................"; done
    exit "${WANT_RC:-0}"'
# The file size limit stands in for a full disk: the writes fail part way.
script_for full "$BIG" 'ulimit -f 2'
for rc in 0 3; do
    rm -f "$T/full/log"
    WANT_RC=$rc bash "$T/full/run.sh" </dev/null 2>"$T/full/err" | cat >"$T/full/out"
    eq "disk full part way, exit $rc: same exit code" "$rc" "${PIPESTATUS[0]}"
    file_has "disk full part way, exit $rc: all output still shown" "line 200 " "$T/full/out"
    check "disk full part way, exit $rc: the log did stop short" bash -c '! grep -q "line 200 " "$1"' _ "$T/full/log"
done

script_for nodir 'echo ran' 'INSTALL_LOG="$D/no/such/log"'
run nodir
eq "log cannot be opened: exit code" 0 "$RC"
file_has "log cannot be opened: the install goes on" "ran" "$T/nodir/out"
file_has "log cannot be opened: says so" "cannot be written; this install goes on without a log" "$T/nodir/out"

script_for nopython 'echo ran' 'python3() { return 127; }'
run nopython
eq "no python3: exit code" 0 "$RC"
file_has "no python3: the install goes on" "ran" "$T/nopython/out"

# A link at the path is not followed.
for kind in symbolic hard; do
    script_for "link-$kind" 'echo ran'
    echo original >"$T/link-$kind/target"
    chmod 644 "$T/link-$kind/target"
    if [[ $kind == symbolic ]]; then ln -s target "$T/link-$kind/log"; else ln "$T/link-$kind/target" "$T/link-$kind/log"; fi
    run "link-$kind"
    eq "$kind link: exit code" 0 "$RC"
    eq "$kind link: the target is not written" original "$(cat "$T/link-$kind/target")"
    eq "$kind link: the target keeps its mode" 644 "$(stat -c %a "$T/link-$kind/target")"
done

script_for fifo 'echo ran'
mkfifo "$T/fifo/log"
timeout 20 bash "$T/fifo/run.sh" >"$T/fifo/out" 2>&1 </dev/null
eq "a pipe at the path does not hang the install" 0 "$?"

# ---------------------------------------------------------------------------
# A process left behind
# ---------------------------------------------------------------------------
script_for background '
    (sleep 8; echo "from the background") &
    echo $! >"$D/bg.pid"'
start=$SECONDS
bash "$T/background/run.sh" >"$T/background/out" 2>&1 </dev/null
eq "background: exit code" 0 "$?"
check "background: does not delay the end of the installer" test $((SECONDS - start)) -lt 6
bg=$(cat "$T/background/bg.pid")
check "background: still running" kill -0 "$bg"
check "background: does not hold the log open" \
    bash -c '! ls -l "/proc/$1/fd" | grep -qF "$2"' _ "$bg" "$T/background/log"
for _ in $(seq 1 60); do grep -q "from the background" "$T/background/out" && break; sleep 0.2; done
file_has "background: what it prints later is still shown" "from the background" "$T/background/out"
file_lacks "background: and is not added to the log" "from the background" "$T/background/log"

# ---------------------------------------------------------------------------
# Signals, refused arguments, image builds
# ---------------------------------------------------------------------------
script_for killed 'echo before; kill -TERM $$; sleep 1; echo after'
script_for killed-off 'echo before; kill -TERM $$; sleep 1; echo after' "$NO_LOG"
run killed
with=$RC
run killed-off
eq "killed by TERM: same exit status" "$RC" "$with"
for _ in $(seq 1 25); do grep -q "Z before" "$T/killed/log" && break; sleep 0.2; done
file_has "killed by TERM: the log has what was shown" "Z before" "$T/killed/log"

script_for refused 'echo not-reached'
run refused --nonsense
eq "refused argument: exit code" 1 "$RC"
file_has "refused argument: the error is in the log" 'Unknown option "--nonsense"' "$T/refused/log"
eq "refused argument: the path of the log is the last line" \
    "The full log of this install is in $T/refused/log" "$(tail -n 1 "$T/refused/out")"

script_for image 'echo ran' '_report_new_uuid() { echo "a1b2c3d4-e5f6-4a7b-8c9d-0e1f2a3b4c5d"; }'
run image --channel=image-build
eq "image build: exit code" 0 "$RC"
check "image build: no log" test ! -e "$T/image/log"
file_lacks "image build: no install ID shown or kept" "a1b2c3d4" "$T/image/out"

script_for notroot 'echo ran' 'REPORT_EUID=1000'
run notroot
check "not root: no log" test ! -e "$T/notroot/log"

echo "# $PASS passed, $FAIL failed"
((FAIL == 0))
