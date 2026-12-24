#!/usr/bin/env bash
#
# Tests for install.sh --database=<mariadb|mysql8.0|mysql8.4>,
# MySQL from AppStream instead of MariaDB. No network, no root: rpm, dnf,
# systemctl, mysql, mysqladmin and bolt-cli are fakes on PATH, and install.sh
# is loaded with ADMINBOLT_INSTALL_SOURCE_ONLY=1 so the install never runs.
#
# Needs bash 4+.
#   Linux:  bash tests/database_engine_test.sh
#   macOS:  "$(brew --prefix)/bin/bash" tests/database_engine_test.sh
# INSTALL_SH=/path/to/install.sh runs the same tests against another copy.
#
set -u

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
INSTALL_SH=${INSTALL_SH:-$HERE/../install.sh}
INSTALL_SH=$(cd "$(dirname "$INSTALL_SH")" && pwd)/$(basename "$INSTALL_SH")

if ((BASH_VERSINFO[0] < 4)); then echo "bash 4 or newer required (this is $BASH_VERSION)" >&2; exit 2; fi

T=$(mktemp -d)
trap '[[ -n "${KEEP_T:-}" ]] || rm -rf "$T"' EXIT
export LC_ALL=C

PASS=0
FAIL=0
ok() { PASS=$((PASS + 1)); echo "ok - $1"; }
nok() { FAIL=$((FAIL + 1)); echo "not ok - $1${2:+  [$2]}"; }
eq() { if [[ "$2" == "$3" ]]; then ok "$1"; else nok "$1" "expected '$2', got '$3'"; fi; }
has() { if grep -qF -- "$2" <<<"$3"; then ok "$1"; else nok "$1" "'$2' not in output"; fi; }
hasnt() { if grep -qF -- "$2" <<<"$3"; then nok "$1" "'$2' in output"; else ok "$1"; fi; }

check_syntax() {
    if "$BASH" -n "$INSTALL_SH"; then ok "bash -n install.sh"; else nok "bash -n install.sh"; fi
}
check_syntax

# ---------------------------------------------------------------------------
# Fakes. Each child has its own $FAKE_DIR:
#   rpm        installed package names, one per line (rpm -q, rpm -qa <glob>)
#   ping       present = a database server answers mysqladmin ping
#   repolist   what `dnf repolist --all` prints
#   avail      package specs `dnf list` finds
#   inactive   systemd units that are not active
# bolt-cli, dnf install and systemctl calls are logged.
# ---------------------------------------------------------------------------
mkdir -p "$T/bin"
cat >"$T/bin/rpm" <<'EOF'
#!/usr/bin/env bash
pkg="${*: -1}"
if [[ "$1" == -qa ]]; then
    while read -r p; do [[ -n "$p" && "$p" == $pkg ]] && echo "$p-8.0.46-1.el9.x86_64"; done <"$FAKE_DIR/rpm" 2>/dev/null
    exit 0
fi
grep -qxF -- "$pkg" "$FAKE_DIR/rpm" 2>/dev/null && { echo "$pkg-1-1.el9.x86_64"; exit 0; }
echo "package $pkg is not installed"
exit 1
EOF
# stale_cnf present = ROOT_MY_CNF holds a password the new server does not
# have: a client that reads it is refused (mysqladmin ping still exits 0, as
# the real one does), one started with --no-defaults or --defaults-file is not.
cat >"$T/bin/mysqladmin" <<'EOF'
#!/usr/bin/env bash
echo "$*" >>"$FAKE_DIR/mysqladmin.log"
if [[ -e "$FAKE_DIR/ping" ]]; then
    [[ -e "$FAKE_DIR/stale_cnf" && "$1" != --no-defaults ]] && echo "mysqladmin: connect to server at 'localhost' failed: Access denied for user 'root'@'localhost' (using password: YES)" >&2
    echo "mysqld is alive"; exit 0
fi
exit 1
EOF
cp "$T/bin/mysqladmin" "$T/bin/mariadb-admin"
# dnf_test_fails present = the transaction test fails, as with the file
# conflict on CloudLinux 9. An install that is not a test puts
# mysql-server into the rpm list, as the real one does.
cat >"$T/bin/dnf" <<'EOF'
#!/usr/bin/env bash
echo "$*" >>"$FAKE_DIR/dnf.log"
case " $* " in
    *" repolist "*) cat "$FAKE_DIR/repolist" 2>/dev/null; exit 0 ;;
    *" list "*) grep -qxF -- "${*: -1}" "$FAKE_DIR/avail" 2>/dev/null; exit ;;
    *" --setopt=tsflags=test "*)
        if [[ -e "$FAKE_DIR/dnf_test_fails" ]]; then
            echo "Error: Transaction test error:" >&2
            echo "  file /usr/share/mysql/charsets/Index.xml conflicts between attempted installs of mysql-common-8.4.13-1.module_el9.9.0+363+276dc84c.noarch and cl-MariaDB100-libs-10.0.38-4.module_el9.0.0+42+9161ab9a.cloudlinux.x86_64" >&2
            exit 1
        fi
        exit 0 ;;
    *" install "*mysql-server*) echo mysql-server >>"$FAKE_DIR/rpm" ;;
esac
exit 0
EOF
# refresh_fails holds how many refresh-database-server calls fail.
cat >"$T/bin/bolt-cli" <<'EOF'
#!/usr/bin/env bash
echo "$*" >>"$FAKE_DIR/bolt-cli.log"
if [[ "$1" == refresh-database-server && -s "$FAKE_DIR/refresh_fails" ]]; then
    n=$(cat "$FAKE_DIR/refresh_fails")
    if ((n > 0)); then echo $((n - 1)) >"$FAKE_DIR/refresh_fails"; exit 1; fi
fi
exit 0
EOF
# is-active --quiet <unit> answers whether this fake started it (start,
# restart) and did not stop it since; started_by_package present = the
# package's scriptlet started mysqld.
cat >"$T/bin/systemctl" <<'EOF'
#!/usr/bin/env bash
echo "$*" >>"$FAKE_DIR/systemctl.log"
case "$*" in
    "is-active --quiet "*) [[ -e "$FAKE_DIR/running-${3}" || -e "$FAKE_DIR/started_by_package" ]]; exit ;;
    "start "*|"restart "*) touch "$FAKE_DIR/running-${2}" ;;
    "stop "*|"disable --now "*) rm -f "$FAKE_DIR/running-${*: -1}" ;;
esac
if [[ "$1" == is-active ]]; then
    shift
    for u in "$@"; do
        if grep -qxF -- "$u" "$FAKE_DIR/inactive" 2>/dev/null; then echo inactive; else echo active; fi
    done
fi
exit 0
EOF
cat >"$T/bin/curl" <<'EOF'
#!/usr/bin/env bash
printf 302
EOF
chmod +x "$T/bin/"*
cat >"$T/bin/mysql" <<'EOF'
#!/usr/bin/env bash
# The command line and, for a call without -e, what came on stdin, each on
# its own ARGS / STDIN line.
echo "ARGS: $*" >>"$FAKE_DIR/mysql.log"
[[ " $* " == *" --no-defaults "* ]] && printf '%s' "${MYSQL_TEST_LOGIN_FILE:-unset}" >"$FAKE_DIR/login-file"
stdin=""
if [[ " $* " != *" -NBe "* && " $* " != *" -e "* ]]; then
    stdin=$(cat)
    echo "STDIN: $stdin" >>"$FAKE_DIR/mysql.log"
fi
if [[ -e "$FAKE_DIR/stale_cnf" && "$1" != --no-defaults && "$1" != --defaults-file=* ]]; then
    echo "ERROR 1045 (28000): Access denied for user 'root'@'localhost' (using password: YES)" >&2
    exit 1
fi
if [[ -e "$FAKE_DIR/no_connect" ]]; then
    echo "ERROR 2002 (HY000): Can't connect to local MySQL server through socket '/var/lib/mysql/mysql.sock' (2)" >&2
    exit 1
fi
if [[ -e "$FAKE_DIR/root_has_password" && "$1" == --no-defaults ]]; then
    echo "ERROR 1045 (28000): Access denied for user 'root'@'localhost' (using password: NO)" >&2
    exit 1
fi
case "$* $stdin" in
    *"SELECT VERSION()"*) cat "$FAKE_DIR/version" 2>/dev/null; exit 0 ;;
    *"ALTER USER"*) [[ -e "$FAKE_DIR/alter_fails" ]] && exit 1; exit 0 ;;
esac
exit 0
EOF
chmod +x "$T/bin/mysql"

# $1 name, $2 code to run after install.sh is loaded. Helpers called in
# $(...) set D in the subshell only; at() points D at a child's directory again.
at() { D="$T/$1"; }
child() {
    D="$T/$1"
    rm -rf "$D"
    mkdir -p "$D/fake"
    cat >"$D/child.sh" <<EOF
ADMINBOLT_INSTALL_SOURCE_ONLY=1
. "$INSTALL_SH"
set +e
REPORT_DIR="$D/spool"
REPORT_UNIT_DIR="$D/units"
REPORT_SENDER="$D/libexec/send"
REPORT_MARKER="$D/install-marker"
REPORT_EUID=0
OS_RELEASE_FILE="$D/os-release"
ROOT_MY_CNF="$D/my.cnf"
MYSQL_ROOT_OPEN_MARKER="$D/root-open-marker"
MYSQL_DATADIR="$D/datadir"
MYSQL_FIRST_START_CNF="$D/first-start.cnf"
MYSQL_FIRST_START_DIR="$D/first-start"
MYSQL_FIRST_START_END_MARKER="$D/first-start-ending"
chown() { echo "chown \$*" >>"$D/fake/chown.log"; }
AGENT_CONF="$D/agent.conf"
$2
EOF
}
run() { (cd "$D" && FAKE_DIR="$D/fake" PATH="$T/bin:$PATH" "$BASH" child.sh >"$D/out" 2>&1); RC=$?; }
out() { cat "$D/out"; }


# ---------------------------------------------------------------------------
echo "# arguments"
# ---------------------------------------------------------------------------
parse() {
    local a q=""
    for a in "$@"; do q+=" $(printf '%q' "$a")"; done
    child parse 'stage_prerequisites() { echo "STAGE1 engine=${DATABASE_ENGINE:-none} db=$SKIP_DATABASE"; exit 0; }
main --no-telemetry'"$q"
    run
}
parse --database=mysql8.4
has "--database=mysql8.4 accepted" "STAGE1 engine=mysql8.4 db=0" "$(out)"
parse --database=mysql8.0
has "--database=mysql8.0 accepted" "STAGE1 engine=mysql8.0 db=0" "$(out)"
parse --database=mariadb
has "--database=mariadb accepted" "STAGE1 engine=mariadb db=0" "$(out)"
parse --database=postgresql
eq "unknown engine refused" "1" "$RC"
has "unknown engine: says why" "Invalid --database=postgresql (supported: mariadb, mysql8.0, mysql8.4)" "$(out)"
parse --database=
eq "empty --database= refused" "1" "$RC"
has "empty --database=: says why" "Invalid --database= (supported: mariadb, mysql8.0, mysql8.4)" "$(out)"
hasnt "empty --database=: the install does not start" "STAGE1" "$(out)"
parse --database= --database=mysql8.4
has "the last --database wins: mysql8.4 after an empty one" "STAGE1 engine=mysql8.4 db=0" "$(out)"
parse
has "no --database: the default (MariaDB) install starts" "STAGE1 engine=none db=0" "$(out)"
parse --database=mysql8.4 --skip-database
eq "mysql with --skip-database refused" "1" "$RC"
has "mysql with --skip-database: says why" "cannot be combined with --skip-database or --mariadb-version" "$(out)"
parse --database=mysql8.0 --mariadb-version=11.4
eq "mysql with --mariadb-version refused" "1" "$RC"

# ---------------------------------------------------------------------------
echo "# the MySQL install"
# ---------------------------------------------------------------------------
STUBS='report_step_start() { :; }; report_step_result() { :; }; report_fail() { echo "FAIL $*"; }
sleep() { :; }'
mysql_install() { # $1 engine, $2 version the server reports
    child mysqlinst "$STUBS
DATABASE_ENGINE=$1
install_mysql_engine
echo \"DONE skip=\$SKIP_DATABASE reason=\$DATABASE_SKIP_REASON\""
    echo "$2" >"$D/fake/version"
    touch "$D/fake/ping"
    run
}
mysql_install mysql8.4 8.4.3
has "8.4: finished" "DONE skip=1 reason=MySQL 8.4 installed by --database=mysql8.4" "$(out)"
has "8.4: the module stream is enabled" "-y -q module enable mysql:8.4" "$(cat "$D/fake/dnf.log")"
has "8.4: mysql-server installed" "-y install mysql-server" "$(cat "$D/fake/dnf.log")"
has "8.4: with the distribution's /etc/my.cnf" "-y install mysql-server mariadb-connector-c-config" "$(cat "$D/fake/dnf.log")"
has "8.4: mysqld started" "start mysqld" "$(cat "$D/fake/systemctl.log")"
has "8.4: mysqld enabled" "enable mysqld" "$(cat "$D/fake/systemctl.log")"
hasnt "8.4: never enabled with --now (before root's password)" "enable --now mysqld" "$(cat "$D/fake/systemctl.log")"
[[ ! -e "$D/root-open-marker" ]] && ok "8.4: no root-open marker once root has its password" || nok "8.4: no root-open marker once root has its password"
pw=$(sed -n 's/^password="\([0-9a-f]*\)"$/\1/p' "$D/my.cnf")
eq "8.4: a 48-hex root password in my.cnf" "48" "${#pw}"
has "8.4: root's password set to it, on stdin" "STDIN: ALTER USER 'root'@'localhost' IDENTIFIED BY '${pw}'" "$(cat "$D/fake/mysql.log")"
hasnt "8.4: the password is not on the mysql command line" "$pw" "$(grep '^ARGS: ' "$D/fake/mysql.log")"
has "8.4: my.cnf names root" "user=root" "$(cat "$D/my.cnf")"
mode=$(stat -c %a "$D/my.cnf" 2>/dev/null || stat -f %Lp "$D/my.cnf")
eq "8.4: my.cnf is 0600" "600" "$mode"

mysql_install mysql8.0 8.0.46
has "8.0: finished" "DONE skip=1" "$(out)"
hasnt "8.0: no module stream" "module enable" "$(cat "$D/fake/dnf.log")"

mysql_install mysql8.4 8.0.46
eq "a server reporting another version stops the install" "1" "$RC"
has "the wrong version is named" "the server reports version '8.0.46', not MySQL 8.4" "$(out)"
has "reported as a failed database step" "FAIL mariadb package_install_failed" "$(out)"

child mysqlalter "$STUBS
DATABASE_ENGINE=mysql8.4
install_mysql_engine
echo DONE"
echo 8.4.3 >"$D/fake/version"; touch "$D/fake/ping" "$D/fake/alter_fails"
run
eq "a root password that cannot be set stops the install" "1" "$RC"
[[ ! -e "$D/my.cnf" ]] && ok "no my.cnf is written then" || nok "no my.cnf is written then"

child mysqlnoping "$STUBS
MYSQL_READY_WAIT_SECONDS=2
DATABASE_ENGINE=mysql8.0
install_mysql_engine
echo DONE"
echo 8.0.46 >"$D/fake/version"
run
eq "a server that never answers stops the install" "1" "$RC"
has "says it did not answer" "mysqld did not answer within 2 seconds" "$(out)"

# mysqld must never be left running with
# root's empty password, on any way out of the install.
stopped() { grep -qxF "disable --now mysqld" "$D/fake/systemctl.log" 2>/dev/null; }
altered() { grep -q "^STDIN: ALTER USER 'root'@'localhost'" "$D/fake/mysql.log" 2>/dev/null; }

child mysqlstale "$STUBS
DATABASE_ENGINE=mysql8.4
install_mysql_engine
echo \"DONE skip=\$SKIP_DATABASE\""
echo 8.4.3 >"$D/fake/version"; touch "$D/fake/ping" "$D/fake/stale_cnf"
printf '[client]\nuser=root\npassword="stale"\n' >"$D/my.cnf"
run
eq "stale my.cnf: the install goes on" "0" "$RC"
has "stale my.cnf: finished" "DONE skip=1" "$(out)"
altered && ok "stale my.cnf: root gets its password" || nok "stale my.cnf: root gets its password" "$(cat "$D/fake/mysql.log")"
has "stale my.cnf: the password is set with --no-defaults" "ARGS: --no-defaults --socket=$D/first-start/mysql.sock -uroot --connect-timeout=10 -NB" "$(cat "$D/fake/mysql.log")"
has "stale my.cnf: the ping skips it" "--no-defaults --socket=/var/lib/mysql/mysql.sock -uroot --connect-timeout=5 ping" "$(cat "$D/fake/mysqladmin.log")"
eq "stale my.cnf: ~/.mylogin.cnf is not read either" "/dev/null" "$(cat "$D/fake/login-file" 2>/dev/null)"
pw=$(sed -n 's/^password="\([0-9a-f]*\)"$/\1/p' "$D/my.cnf")
eq "stale my.cnf: replaced by the new login" "48" "${#pw}"
ls "$D"/my.cnf.bak-* >/dev/null 2>&1 && ok "stale my.cnf: the old file is kept" || nok "stale my.cnf: the old file is kept"
grep -q 'password="stale"' "$D"/my.cnf.bak-* 2>/dev/null && ok "stale my.cnf: the copy holds the old login" || nok "stale my.cnf: the copy holds the old login"
stopped && nok "stale my.cnf: mysqld keeps running" || ok "stale my.cnf: mysqld keeps running"

mysql_install mysql8.4 8.0.46
stopped && nok "wrong version: mysqld with root's password is not stopped" || ok "wrong version: mysqld with root's password is not stopped"
altered && ok "wrong version: root got its password before the check" || nok "wrong version: root got its password before the check"
pw=$(sed -n 's/^password="\([0-9a-f]*\)"$/\1/p' "$D/my.cnf")
eq "wrong version: the login is in my.cnf" "48" "${#pw}"

at mysqlalter
stopped && ok "ALTER USER fails: mysqld is stopped and disabled" || nok "ALTER USER fails: mysqld is stopped and disabled" "$(cat "$D/fake/systemctl.log")"
grep -qxF "enable mysqld" "$D/fake/systemctl.log" && nok "ALTER USER fails: mysqld was never enabled" || ok "ALTER USER fails: mysqld was never enabled"
[[ -e "$D/root-open-marker" ]] && ok "ALTER USER fails: the root-open marker stays" || nok "ALTER USER fails: the root-open marker stays"
has "ALTER USER fails: says how to go on" "dnf -y remove mysql-server" "$(out)"

# The next run, with or without --database, refuses that server while the
# marker is there; once the package is gone it goes on.
decide() { # $1: rpm list
    child decide "report_fail() { echo \"FAIL \$*\"; }
database_skip_decide
echo \"DECIDED skip=\$SKIP_DATABASE\""
    touch "$D/root-open-marker"
    printf '[mysqld]\nskip-networking\n' >"$D/first-start.cnf"
    printf '%s\n' "$1" >"$D/fake/rpm"
    run
}
decide mysql-server
eq "marker and mysql-server: the next run is refused" "1" "$RC"
has "marker and mysql-server: says why" "stopped before root had a password" "$(out)"
hasnt "marker and mysql-server: the server is not kept" "DECIDED" "$(out)"
[[ -e "$D/first-start.cnf" ]] && ok "marker and mysql-server: the first start's settings stay" || nok "marker and mysql-server: the first start's settings stay"
decide ""
has "marker, server removed: the run goes on" "DECIDED skip=0" "$(out)"
[[ ! -e "$D/root-open-marker" ]] && ok "marker, server removed: the marker is cleared" || nok "marker, server removed: the marker is cleared"
# A kill during the package install left the first start's
# settings too; with nothing else left they go with the marker.
child decidecnf "report_fail() { echo \"FAIL \$*\"; }
database_skip_decide
echo \"DECIDED skip=\$SKIP_DATABASE\""
touch "$D/root-open-marker"; : >"$D/fake/rpm"; printf '[mysqld]\nskip-networking\n' >"$D/first-start.cnf"; mkdir -p "$D/first-start"
run
has "marker and first start settings, nothing else: the run goes on" "DECIDED skip=0" "$(out)"
[[ ! -e "$D/first-start.cnf" && ! -e "$D/first-start" && ! -e "$D/root-open-marker" ]] && ok "marker and first start settings, nothing else: all of it is removed" || nok "marker and first start settings, nothing else: all of it is removed"
# ...but not while dnf installs mysql-server: another installer run may have
# just written them. The marker explains the settings, so both stay; the next
# run, with no dnf, removes both. The fake pgrep answers as pgrep -a does.
child decidednf "report_fail() { echo \"FAIL \$*\"; }
pgrep() { [[ \"\$*\" == *dnf* ]] && echo '4242 /usr/bin/python3 /usr/bin/dnf -y install mysql-server mariadb-connector-c-config'; }
database_skip_decide
echo \"DECIDED skip=\$SKIP_DATABASE\"
[[ -e \"\$MYSQL_FIRST_START_CNF\" && -e \"\$MYSQL_FIRST_START_DIR\" && -e \"\$MYSQL_ROOT_OPEN_MARKER\" ]] && echo KEPT_TOGETHER
unset -f pgrep
pgrep() { return 1; }
DATABASE_SKIP_DECIDED=0
database_skip_decide
[[ ! -e \"\$MYSQL_FIRST_START_CNF\" && ! -e \"\$MYSQL_FIRST_START_DIR\" && ! -e \"\$MYSQL_ROOT_OPEN_MARKER\" ]] && echo REMOVED_TOGETHER"
touch "$D/root-open-marker"; : >"$D/fake/rpm"; printf '[mysqld]\nskip-networking\n' >"$D/first-start.cnf"; mkdir -p "$D/first-start"
run
has "marker and first start settings while dnf runs: the run goes on" "DECIDED skip=0" "$(out)"
has "marker and first start settings while dnf runs: the marker and the settings stay together" "KEPT_TOGETHER" "$(out)"
has "marker and first start settings left while dnf ran: the next run without dnf removes all of it" "REMOVED_TOGETHER" "$(out)"
# A dnf that does not install mysql-server (the makecache timer, another
# package) keeps nothing: this run installs MariaDB, and the run after it must
# find no marker, or it would refuse that MariaDB as the open MySQL server.
for other_dnf in "makecache --timer" "-y install tar"; do
    child decideotherdnf "report_fail() { echo \"FAIL \$*\"; }
pgrep() { [[ \"\$*\" == *dnf* ]] && echo '4242 /usr/bin/python3 /usr/bin/dnf $other_dnf'; }
database_skip_decide
echo \"DECIDED skip=\$SKIP_DATABASE\"
[[ ! -e \"\$MYSQL_FIRST_START_CNF\" && ! -e \"\$MYSQL_FIRST_START_DIR\" && ! -e \"\$MYSQL_ROOT_OPEN_MARKER\" ]] && echo REMOVED_TOGETHER
echo MariaDB-server >\"\$FAKE_DIR/rpm\"
DATABASE_SKIP_DECIDED=0
database_skip_decide
echo \"RERUN skip=\$SKIP_DATABASE\""
    touch "$D/root-open-marker"; : >"$D/fake/rpm"; printf '[mysqld]\nskip-networking\n' >"$D/first-start.cnf"; mkdir -p "$D/first-start"
    run
    has "marker left, dnf $other_dnf runs: the run goes on" "DECIDED skip=0" "$(out)"
    has "marker left, dnf $other_dnf runs: the marker and the settings are removed" "REMOVED_TOGETHER" "$(out)"
    has "marker left, dnf $other_dnf ran, MariaDB installed: the next run keeps it" "RERUN skip=1" "$(out)"
    hasnt "marker left, dnf $other_dnf ran, MariaDB installed: the next run is not refused" "FAIL" "$(out)"
done

# A kill no trap sees, while mysqld waits to answer: the marker stays, and
# mysqld was only started, never enabled.
child mysqlkill "$STUBS
DATABASE_ENGINE=mysql8.0
sleep() { kill -9 \$\$; }
install_mysql_engine
echo DONE"
run
hasnt "killed while waiting: did not finish" "DONE" "$(out)"
[[ -e "$D/root-open-marker" ]] && ok "killed while waiting: the root-open marker stays" || nok "killed while waiting: the root-open marker stays"
grep -qxF "enable mysqld" "$D/fake/systemctl.log" && nok "killed while waiting: mysqld not enabled" || ok "killed while waiting: mysqld not enabled"

# root already has a password (a data directory kept from an earlier install):
# root is not open, mysqld keeps running, the message says why.
child mysqlkept "$STUBS
DATABASE_ENGINE=mysql8.0
install_mysql_engine
echo DONE"
echo 8.0.46 >"$D/fake/version"; touch "$D/fake/ping" "$D/fake/root_has_password"
mkdir -p "$D/datadir/mysql"; touch "$D/datadir/ibdata1"
run
eq "kept data directory: the install stops" "1" "$RC"
has "kept data directory: says why" "root already has a password on this server's data directory" "$(out)"
has "kept data directory: says how to keep it" "To keep that server: put its root login into" "$(out)"
has "kept data directory: says how to remove it" "systemctl disable --now mysqld, dnf -y remove mysql-server" "$(out)"
stopped && nok "kept data directory: mysqld is not stopped" || ok "kept data directory: mysqld is not stopped"
[[ ! -e "$D/root-open-marker" ]] && ok "kept data directory: no root-open marker" || nok "kept data directory: no root-open marker"

# mysqld gone between the ping and the ALTER (ERROR 2002 to every client):
# that is no password on root, so mysqld is stopped and the marker stays.
child mysqlgone "$STUBS
DATABASE_ENGINE=mysql8.0
install_mysql_engine
echo DONE"
echo 8.0.46 >"$D/fake/version"; touch "$D/fake/ping" "$D/fake/no_connect"
run
eq "mysqld gone before the ALTER: the install stops" "1" "$RC"
stopped && ok "mysqld gone before the ALTER: mysqld is stopped and disabled" || nok "mysqld gone before the ALTER: mysqld is stopped and disabled"
[[ -e "$D/root-open-marker" ]] && ok "mysqld gone before the ALTER: the root-open marker stays" || nok "mysqld gone before the ALTER: the root-open marker stays"

# A failed package install that left no mysql-server: no server was
# installed, so no marker is left behind. One that left the package
# installed (a failed scriptlet) keeps it: the next run refuses that server.
child mysqlpkg "$STUBS
DATABASE_ENGINE=mysql8.0
dnf() { [[ \" \$* \" == *\" install \"* ]] && { [[ -e \"\$FAKE_DIR/half\" ]] && echo mysql-server >>\"\$FAKE_DIR/rpm\"; return 1; }; return 0; }
rm() { [[ \" \$* \" == *root-open-marker* ]] && echo \"MARKER-REMOVED\"; command rm \"\$@\"; }
install_mysql_engine
echo DONE"
run
eq "package install fails: the install stops" "1" "$RC"
has "package install fails: the marker was written before it" "MARKER-REMOVED" "$(out)"
[[ ! -e "$D/root-open-marker" ]] && ok "package install fails, no package: no marker is left" || nok "package install fails, no package: no marker is left"
child mysqlhalf "$STUBS
DATABASE_ENGINE=mysql8.0
dnf() { [[ \" \$* \" == *\" install \"* ]] && { echo mysql-server >>\"\$FAKE_DIR/rpm\"; return 1; }; return 0; }
install_mysql_engine
echo DONE"
run
eq "package install fails, package left: the install stops" "1" "$RC"
[[ -e "$D/root-open-marker" ]] && ok "package install fails, package left: the marker stays" || nok "package install fails, package left: the marker stays"
at mysqlalter
has "ALTER USER fails: says so" "mysqld was stopped and disabled" "$(out)"
ls "$D"/my.cnf.new.* >/dev/null 2>&1 && nok "ALTER USER fails: no new login file is left" || ok "ALTER USER fails: no new login file is left"

# A signal after the new login was written but before the ALTER: the EXIT
# trap stops mysqld and removes that login (its password was never set).
child mysqlsig "$STUBS
trap report_on_exit EXIT
REPORT_MODE=off
DATABASE_ENGINE=mysql8.0
mysql() { [[ \" \$* \" == *\" -NB \"* ]] && { kill -TERM \$\$; sleep 2; }; command mysql \"\$@\"; }
install_mysql_engine
echo DONE"
echo 8.0.46 >"$D/fake/version"; touch "$D/fake/ping"
run
stopped && ok "cut before the ALTER: mysqld is stopped" || nok "cut before the ALTER: mysqld is stopped"
ls "$D"/my.cnf.new.* >/dev/null 2>&1 && nok "cut before the ALTER: no new login file is left" || ok "cut before the ALTER: no new login file is left"

at mysqlnoping
stopped && ok "no answer: mysqld is stopped and disabled" || nok "no answer: mysqld is stopped and disabled" "$(cat "$D/fake/systemctl.log" 2>/dev/null)"

child mysqlbackup "$STUBS
DATABASE_ENGINE=mysql8.0
cp() { return 1; }
install_mysql_engine
echo DONE"
echo 8.0.46 >"$D/fake/version"; touch "$D/fake/ping"
printf '[client]\nuser=root\npassword="old"\n' >"$D/my.cnf"
run
eq "old my.cnf cannot be backed up: the install stops" "1" "$RC"
has "old my.cnf cannot be backed up: says so" "could not be backed up" "$(out)"
altered && nok "old my.cnf cannot be backed up: root's password is not changed" || ok "old my.cnf cannot be backed up: root's password is not changed"
grep -q 'password="old"' "$D/my.cnf" && ok "old my.cnf cannot be backed up: it is left as it was" || nok "old my.cnf cannot be backed up: it is left as it was"
stopped && ok "old my.cnf cannot be backed up: mysqld is stopped" || nok "old my.cnf cannot be backed up: mysqld is stopped"

# Any other way out (a signal, set -e) goes through the EXIT trap.
child mysqlexit "$STUBS
trap report_on_exit EXIT
REPORT_MODE=off
MYSQL_READY_WAIT_SECONDS=5
DATABASE_ENGINE=mysql8.0
sleep() { exit 130; }
install_mysql_engine
echo DONE"
run
hasnt "cut off while waiting: did not finish" "DONE" "$(out)"
stopped && ok "cut off while waiting: the EXIT trap stops mysqld" || nok "cut off while waiting: the EXIT trap stops mysqld" "$(cat "$D/fake/systemctl.log" 2>/dev/null)"
[[ -e "$D/first-start.cnf" ]] && ok "cut off while waiting: root still open, the first start's settings stay" || nok "cut off while waiting: root still open, the first start's settings stay"
grep -qxF "restart mysqld" "$D/fake/systemctl.log" && nok "cut off while waiting: mysqld is not started again for every user" || ok "cut off while waiting: mysqld is not started again for every user"

mysql_install mysql8.0 8.0.46
has "8.0: the mysql module is reset" "-y -q module reset mysql" "$(cat "$D/fake/dnf.log")"

# Root of a new data
# directory has no password until the installer sets it. The first start
# takes no network connection, no X protocol, and its socket is in a 0700
# directory of the mysql user: no local user reaches root in that window.
# After the password the settings go and mysqld restarts with its own.
child mysqlfirst "$STUBS
DATABASE_ENGINE=mysql8.4
systemctl() { echo \"\$*\" >>\"\$FAKE_DIR/systemctl.log\"; [[ \"\$1\" == is-active ]] && return 3; [[ \"\$1\" == start ]] && cp \"\$MYSQL_FIRST_START_CNF\" \"\$FAKE_DIR/cnf-at-start\" 2>/dev/null; [[ \"\$1\" == restart ]] && { [[ -e \"\$MYSQL_FIRST_START_CNF\" ]] && echo still >\"\$FAKE_DIR/cnf-at-restart\"; }; return 0; }
install_mysql_engine
echo DONE"
echo 8.4.3 >"$D/fake/version"; touch "$D/fake/ping"
run
has "first start: the install finishes" "DONE" "$(out)"
cnf=$(cat "$D/fake/cnf-at-start" 2>/dev/null)
has "first start: no network connection" "skip-networking" "$cnf"
has "first start: no X protocol, also on a build without the X plugin" "loose-mysqlx=OFF" "$cnf"
has "first start: its socket is in the private directory" "socket=$D/first-start/mysql.sock" "$cnf"
has "first start: the directory belongs to the mysql user" "chown mysql:mysql $D/first-start" "$(cat "$D/fake/chown.log" 2>/dev/null)"
has "first start: root's password is set over that socket" "ARGS: --no-defaults --socket=$D/first-start/mysql.sock -uroot --connect-timeout=10 -NB" "$(cat "$D/fake/mysql.log")"
[[ ! -e "$D/fake/cnf-at-restart" ]] && ok "first start: its settings are gone before the restart" || nok "first start: its settings are gone before the restart"
grep -qxF "restart mysqld" "$D/fake/systemctl.log" && ok "first start: mysqld restarts with its own settings" || nok "first start: mysqld restarts with its own settings"
[[ ! -e "$D/first-start.cnf" && ! -e "$D/first-start" ]] && ok "first start: nothing of it is left" || nok "first start: nothing of it is left"
# Gate M1: enabled before the restart, so a restart that fails or a cut
# after it does not leave the server with root's password disabled.
[[ "$(grep -n '^enable mysqld' "$D/fake/systemctl.log" | cut -d: -f1)" -lt "$(grep -n '^restart mysqld' "$D/fake/systemctl.log" | cut -d: -f1)" ]] && ok "first start: enabled before the restart" || nok "first start: enabled before the restart"

# A cut in the window keeps the first start's settings: the server stays
# reachable by root alone, and the advice says to remove them.
at mysqlkill
[[ -e "$D/first-start.cnf" ]] && ok "killed while waiting: the first start's settings stay" || nok "killed while waiting: the first start's settings stay"
at mysqlalter
has "ALTER USER fails: the advice names the first start's settings" "rm -f $D/first-start.cnf" "$(out)"

child mysqlrestart "$STUBS
DATABASE_ENGINE=mysql8.0
systemctl() { echo \"\$*\" >>\"\$FAKE_DIR/systemctl.log\"; [[ \"\$1\" == is-active ]] && return 3; [[ \"\$1\" == restart ]] && return 1; return 0; }
install_mysql_engine
echo DONE"
echo 8.0.46 >"$D/fake/version"; touch "$D/fake/ping"
run
eq "mysqld does not start again after the first start: the install stops" "1" "$RC"
has "mysqld does not start again after the first start: says so" "mysqld did not start again with its own settings" "$(out)"
grep -qxF "enable mysqld" "$D/fake/systemctl.log" && ok "mysqld does not start again: root has its password and it is enabled" || nok "mysqld does not start again: root has its password and it is enabled"
[[ ! -e "$D/first-start.cnf" ]] && ok "mysqld does not start again: the first start's settings are gone" || nok "mysqld does not start again: the first start's settings are gone"
grep -q 'password="' "$D/my.cnf" 2>/dev/null && ok "mysqld does not start again: root's login is in my.cnf" || nok "mysqld does not start again: root's login is in my.cnf"

# root of a new data directory with a password (ERROR 1045): nobody but root
# could reach the first start, so it is no kept data directory; mysqld stops.
child mysqlhostile "$STUBS
DATABASE_ENGINE=mysql8.0
install_mysql_engine
echo DONE"
echo 8.0.46 >"$D/fake/version"; touch "$D/fake/ping" "$D/fake/root_has_password"
run
eq "new data directory and ERROR 1045: the install stops" "1" "$RC"
hasnt "new data directory and ERROR 1045: not taken for a kept data directory" "kept from an earlier install" "$(out)"
stopped && ok "new data directory and ERROR 1045: mysqld is stopped and disabled" || nok "new data directory and ERROR 1045: mysqld is stopped and disabled"
[[ -e "$D/root-open-marker" ]] && ok "new data directory and ERROR 1045: the marker stays" || nok "new data directory and ERROR 1045: the marker stays"
child mysqllost "$STUBS
DATABASE_ENGINE=mysql8.0
install_mysql_engine
echo DONE"
echo 8.0.46 >"$D/fake/version"; touch "$D/fake/ping" "$D/fake/root_has_password"
mkdir -p "$D/datadir/lost+found"
run
hasnt "a data directory with lost+found only is a new one" "kept from an earlier install" "$(out)"

# Gate H2: a kept data directory whose root has a password goes on with its
# own settings, as before the private first start; nothing of it is left.
at mysqlkept
[[ ! -e "$D/first-start.cnf" && ! -e "$D/first-start" ]] && ok "kept data directory: nothing of the first start is left" || nok "kept data directory: nothing of the first start is left"
grep -qxF "restart mysqld" "$D/fake/systemctl.log" && ok "kept data directory: mysqld restarts with its own settings" || nok "kept data directory: mysqld restarts with its own settings"
grep -qxF "enable mysqld" "$D/fake/systemctl.log" && nok "kept data directory: not enabled" || ok "kept data directory: not enabled"

# Gate M1: a cut after root has its password and before the end of the first
# start goes through the EXIT trap, which ends it: the login in place, the
# settings gone, mysqld enabled and started with its own settings.
child mysqlcutset "$STUBS
trap report_on_exit EXIT
REPORT_MODE=off
DATABASE_ENGINE=mysql8.0
rm() { [[ \" \$* \" == *root-open-marker* ]] && kill -TERM \$\$; command rm \"\$@\"; }
install_mysql_engine
echo DONE"
echo 8.0.46 >"$D/fake/version"; touch "$D/fake/ping"
run
hasnt "cut after the password: did not finish" "DONE" "$(out)"
grep -q 'password="[0-9a-f]\{48\}"' "$D/my.cnf" 2>/dev/null && ok "cut after the password: root's login is in my.cnf" || nok "cut after the password: root's login is in my.cnf" "$(ls "$D")"
ls "$D"/my.cnf.new.* >/dev/null 2>&1 && nok "cut after the password: no new login file is left" || ok "cut after the password: no new login file is left"
[[ ! -e "$D/first-start.cnf" ]] && ok "cut after the password: the first start's settings are gone" || nok "cut after the password: the first start's settings are gone"
grep -qxF "enable mysqld" "$D/fake/systemctl.log" && ok "cut after the password: mysqld is enabled" || nok "cut after the password: mysqld is enabled"
grep -qxF "restart mysqld" "$D/fake/systemctl.log" && ok "cut after the password: mysqld restarts with its own settings" || nok "cut after the password: mysqld restarts with its own settings"
stopped && nok "cut after the password: mysqld is not stopped" || ok "cut after the password: mysqld is not stopped"

# Gate L4: a mysqld its package started is no private first start.
child mysqlpkgstart "$STUBS
DATABASE_ENGINE=mysql8.4
install_mysql_engine
echo DONE"
echo 8.4.3 >"$D/fake/version"; touch "$D/fake/ping" "$D/fake/started_by_package"
run
eq "started by its package: the install stops" "1" "$RC"
has "started by its package: says so" "mysqld was started by its package before the installer started it" "$(out)"
stopped && ok "started by its package: mysqld is stopped and disabled" || nok "started by its package: mysqld is stopped and disabled"
altered && nok "started by its package: no password is set over it" || ok "started by its package: no password is set over it"
[[ -e "$D/root-open-marker" ]] && ok "started by its package: the marker stays" || nok "started by its package: the marker stays"
at mysqlpkg
[[ ! -e "$D/first-start.cnf" ]] && ok "package install fails, no package: the first start's settings are gone too" || nok "package install fails, no package: the first start's settings are gone too"

# Gate L3: the marker keeps refusing while the data directory stays.
child decidedir "report_fail() { echo \"FAIL \$*\"; }
database_skip_decide
echo \"DECIDED skip=\$SKIP_DATABASE\""
touch "$D/root-open-marker"; : >"$D/fake/rpm"; mkdir -p "$D/datadir/mysql"; printf '[mysqld]\nskip-networking\n' >"$D/first-start.cnf"
run
eq "marker and a data directory left: the next run is refused" "1" "$RC"
[[ -e "$D/root-open-marker" ]] && ok "marker and a data directory left: the marker stays" || nok "marker and a data directory left: the marker stays"
[[ -e "$D/first-start.cnf" ]] && ok "marker and a data directory left: the first start's settings stay" || nok "marker and a data directory left: the first start's settings stay"

# A TERM while the installer enables mysqld left it running on
# the first start's private socket, its settings already removed, because the
# EXIT trap took the first start for ended. It is ended only once mysqld was
# restarted, so the trap does all of it again.
# A systemctl that sends the given signal to the installer on its first
# "enable mysqld", and otherwise acts as the fake on PATH.
SYSTEMCTL_CUT='systemctl() {
    echo "$*" >>"$FAKE_DIR/systemctl.log"
    case "$*" in
        "is-active --quiet "*) [[ -e "$FAKE_DIR/running-$3" ]]; return ;;
        "enable mysqld") [[ -e "$FAKE_DIR/cut" ]] || { touch "$FAKE_DIR/cut"; kill -"$CUT_SIGNAL" $$; } ;;
        "start "*|"restart "*) touch "$FAKE_DIR/running-$2" ;;
        "stop "*|"disable --now "*) rm -f "$FAKE_DIR/running-${*: -1}" ;;
    esac
    return 0
}'
child mysqltermenable "$STUBS
trap report_on_exit EXIT
REPORT_MODE=off
DATABASE_ENGINE=mysql8.0
CUT_SIGNAL=TERM
$SYSTEMCTL_CUT
install_mysql_engine
echo DONE"
echo 8.0.46 >"$D/fake/version"; touch "$D/fake/ping"
run
hasnt "TERM while mysqld is enabled: did not finish" "DONE" "$(out)"
[[ -e "$D/fake/cut" ]] && ok "TERM while mysqld is enabled: the signal came during systemctl enable" || nok "TERM while mysqld is enabled: the signal came during systemctl enable"
eq "TERM while mysqld is enabled: enabled again by the EXIT trap" "2" "$(grep -cxF "enable mysqld" "$D/fake/systemctl.log")"
grep -qxF "restart mysqld" "$D/fake/systemctl.log" && ok "TERM while mysqld is enabled: mysqld restarts with its own settings" || nok "TERM while mysqld is enabled: mysqld restarts with its own settings" "$(cat "$D/fake/systemctl.log")"
[[ "$(grep -n '^enable mysqld' "$D/fake/systemctl.log" | tail -n 1 | cut -d: -f1)" -lt "$(grep -n '^restart mysqld' "$D/fake/systemctl.log" | tail -n 1 | cut -d: -f1)" ]] && ok "TERM while mysqld is enabled: the restart comes after the enable" || nok "TERM while mysqld is enabled: the restart comes after the enable"
[[ ! -e "$D/first-start.cnf" && ! -e "$D/first-start" ]] && ok "TERM while mysqld is enabled: nothing of the first start is left" || nok "TERM while mysqld is enabled: nothing of the first start is left"
[[ ! -e "$D/first-start-ending" && ! -e "$D/root-open-marker" ]] && ok "TERM while mysqld is enabled: no marker is left" || nok "TERM while mysqld is enabled: no marker is left"
grep -q 'password="[0-9a-f]\{48\}"' "$D/my.cnf" 2>/dev/null && ok "TERM while mysqld is enabled: root's login is in my.cnf" || nok "TERM while mysqld is enabled: root's login is in my.cnf"
stopped && nok "TERM while mysqld is enabled: mysqld is not stopped" || ok "TERM while mysqld is enabled: mysqld is not stopped"

# A kill no trap sees there (SIGKILL, a reboot): the ending marker stays and
# says what is left; root's login is already in place.
child mysqlkillenable "$STUBS
DATABASE_ENGINE=mysql8.0
CUT_SIGNAL=KILL
$SYSTEMCTL_CUT
install_mysql_engine
echo DONE"
echo 8.0.46 >"$D/fake/version"; touch "$D/fake/ping"
run
hasnt "killed while mysqld is enabled: did not finish" "DONE" "$(out)"
eq "killed while mysqld is enabled: the ending marker says enable" "enable" "$(sed -n 1p "$D/first-start-ending" 2>/dev/null)"
[[ ! -e "$D/root-open-marker" ]] && ok "killed while mysqld is enabled: no root-open marker (root has its password)" || nok "killed while mysqld is enabled: no root-open marker (root has its password)"
grep -q 'password="[0-9a-f]\{48\}"' "$D/my.cnf" 2>/dev/null && ok "killed while mysqld is enabled: root's login is in my.cnf" || nok "killed while mysqld is enabled: root's login is in my.cnf"

# A kill where the root-open marker goes: the ending marker is already there,
# with the file that holds root's new login.
child mysqlkillmark "$STUBS
DATABASE_ENGINE=mysql8.0
rm() { [[ \" \$* \" == *root-open-marker* ]] && kill -KILL \$\$; command rm \"\$@\"; }
install_mysql_engine
echo DONE"
echo 8.0.46 >"$D/fake/version"; touch "$D/fake/ping"
run
eq "killed at the root-open marker: the ending marker says enable" "enable" "$(sed -n 1p "$D/first-start-ending" 2>/dev/null)"
login=$(sed -n 2p "$D/first-start-ending" 2>/dev/null)
[[ "$login" == "$D/my.cnf.new."* && -f "$login" ]] && ok "killed at the root-open marker: it names root's new login" || nok "killed at the root-open marker: it names root's new login" "$login"
grep -q 'password="[0-9a-f]\{48\}"' "$login" 2>/dev/null && ok "killed at the root-open marker: that file holds the login" || nok "killed at the root-open marker: that file holds the login"

# Every other way out leaves no ending marker.
mysql_install mysql8.4 8.4.3
[[ ! -e "$D/first-start-ending" ]] && ok "a finished install leaves no ending marker" || nok "a finished install leaves no ending marker"
for c in mysqlcutset mysqlkept mysqlalter mysqlpkg mysqlsig; do
    at "$c"
    [[ ! -e "$D/first-start-ending" ]] && ok "$c: no ending marker is left" || nok "$c: no ending marker is left"
done
at mysqlrestart
eq "mysqld does not start again: the ending marker stays for the next run" "enable" "$(sed -n 1p "$D/first-start-ending" 2>/dev/null)"

# The next run ends what the killed run left.
ending() { # $1 name, $2 mode, $3 rpm list, $4 extra code before the decision
    child "$1" "report_fail() { echo \"FAIL \$*\"; }
${4:-}
database_skip_decide
echo \"DECIDED skip=\$SKIP_DATABASE\""
    printf '%s\n' "$3" >"$D/fake/rpm"
    printf '[client]\nuser=root\npassword="%s"\n' "$(printf 'a%.0s' {1..48})" >"$D/my.cnf.new.Ab12Cd"
    printf '%s\n%s\n' "$2" "$D/my.cnf.new.Ab12Cd" >"$D/first-start-ending"
    printf '[mysqld]\nskip-networking\n' >"$D/first-start.cnf"
    mkdir -p "$D/first-start"
    printf '[client]\nuser=root\npassword="old"\n' >"$D/my.cnf"
    touch "$D/fake/ping"
}
ending endenable enable mysql-server
run
eq "ending marker: the next run goes on" "0" "$RC"
has "ending marker: says what it does" "stopped while the first start of its MySQL server was ending" "$(out)"
grep -q "password=\"$(printf 'a%.0s' {1..48})\"" "$D/my.cnf" && ok "ending marker: root's login goes into my.cnf" || nok "ending marker: root's login goes into my.cnf"
[[ ! -e "$D/my.cnf.new.Ab12Cd" ]] && ok "ending marker: no login file is left" || nok "ending marker: no login file is left"
[[ ! -e "$D/first-start.cnf" && ! -e "$D/first-start" ]] && ok "ending marker: the first start's settings are gone" || nok "ending marker: the first start's settings are gone"
grep -qxF "enable mysqld" "$D/fake/systemctl.log" && ok "ending marker: mysqld is enabled" || nok "ending marker: mysqld is enabled"
grep -qxF "restart mysqld" "$D/fake/systemctl.log" && ok "ending marker: mysqld restarts with its own settings" || nok "ending marker: mysqld restarts with its own settings"
[[ ! -e "$D/first-start-ending" ]] && ok "ending marker: removed once done" || nok "ending marker: removed once done"
has "ending marker: the server is then kept" "DECIDED skip=1" "$(out)"

ending endkeep keep mysql-server
run
grep -qxF "enable mysqld" "$D/fake/systemctl.log" && nok "ending marker of a kept data directory: mysqld is not enabled" || ok "ending marker of a kept data directory: mysqld is not enabled"
grep -qxF "restart mysqld" "$D/fake/systemctl.log" && ok "ending marker of a kept data directory: mysqld restarts with its own settings" || nok "ending marker of a kept data directory: mysqld restarts with its own settings"

ending endopen enable mysql-server
touch "$D/root-open-marker"
run
has "ending and root-open markers: root has its password, the run goes on" "DECIDED skip=1" "$(out)"
hasnt "ending and root-open markers: not refused" "stopped before root had a password" "$(out)"
[[ ! -e "$D/root-open-marker" ]] && ok "ending and root-open markers: the root-open marker goes" || nok "ending and root-open markers: the root-open marker goes"

ending endgone enable ""
rm -f "$D/fake/ping"
run
has "ending marker, mysql-server removed: the run goes on" "DECIDED skip=0" "$(out)"
[[ ! -e "$D/first-start-ending" && ! -e "$D/first-start.cnf" && ! -e "$D/first-start" ]] && ok "ending marker, mysql-server removed: all of it is removed" || nok "ending marker, mysql-server removed: all of it is removed"
[[ -e "$D/fake/systemctl.log" ]] && nok "ending marker, mysql-server removed: mysqld is not touched" || ok "ending marker, mysql-server removed: mysqld is not touched"

ending endfail enable mysql-server 'systemctl() { echo "$*" >>"$FAKE_DIR/systemctl.log"; [[ "$1" == restart ]] && return 1; return 0; }'
run
eq "ending marker, mysqld does not start: the install stops" "1" "$RC"
has "ending marker, mysqld does not start: says so" "mysqld did not start again with its own settings" "$(out)"
has "ending marker, mysqld does not start: reported" "FAIL check_existing_server existing_server" "$(out)"
[[ -e "$D/first-start-ending" ]] && ok "ending marker, mysqld does not start: the marker stays for the next run" || nok "ending marker, mysqld does not start: the marker stays for the next run"

# Only a login file of the installer's own name is moved.
for bad in "$D/elsewhere" "$D/my.cnf.new.Ab12Cd/../elsewhere" "$D/my.cnf.new.link"; do
    ending endbadlogin enable mysql-server
    printf 'x\n' >"$D/elsewhere"
    ln -s "$D/elsewhere" "$D/my.cnf.new.link"
    printf 'enable\n%s\n' "$bad" >"$D/first-start-ending"
    run
    grep -q 'password="old"' "$D/my.cnf" && ok "ending marker naming ${bad#"$D"/}: my.cnf is not replaced" || nok "ending marker naming ${bad#"$D"/}: my.cnf is not replaced"
    [[ -f "$D/elsewhere" ]] && ok "ending marker naming ${bad#"$D"/}: that file stays" || nok "ending marker naming ${bad#"$D"/}: that file stays"
done

# ---------------------------------------------------------------------------
echo "# Stage 1: dnf's test of the MySQL install"
# ---------------------------------------------------------------------------
precheck() { # $1 engine, $2 "fail" for a transaction test that fails
    child precheck "$STUBS
DATABASE_ENGINE=$1
mysql_engine_precheck
echo PRECHECKED"
    [[ "${2:-}" == fail ]] && touch "$D/fake/dnf_test_fails"
    run
}
precheck mysql8.4 fail
eq "a MySQL install dnf cannot run: refused in Stage 1" "1" "$RC"
has "a MySQL install dnf cannot run: says nothing was installed" "MySQL 8.4 cannot be installed on this server: dnf's test of the install failed. Nothing was installed." "$(out)"
has "a MySQL install dnf cannot run: shows dnf's reason" "conflicts between attempted installs of mysql-common" "$(out)"
has "a MySQL install dnf cannot run: reported as the database step" "FAIL mariadb package_install_failed" "$(out)"
hasnt "a MySQL install dnf cannot run: stops there" "PRECHECKED" "$(out)"
has "the test names the packages the install takes" "-y --setopt=tsflags=test install mysql-server mariadb-connector-c-config" "$(cat "$D/fake/dnf.log")"
grep -v -- "--setopt=tsflags=test" "$D/fake/dnf.log" | grep -q " install " && nok "nothing is installed by the test" || ok "nothing is installed by the test"
eq "the module stream is reset again after a refusal" "-y -q module reset mysql" "$(tail -n 1 "$D/fake/dnf.log")"
[[ ! -e "$D/root-open-marker" ]] && ok "a refused install leaves no marker" || nok "a refused install leaves no marker"
precheck mysql8.4
has "a MySQL install dnf can run: Stage 1 goes on" "PRECHECKED" "$(out)"
has "8.4: the test runs with the mysql:8.4 stream" "-y -q module enable mysql:8.4" "$(cat "$D/fake/dnf.log")"
eq "8.4: the module stream is reset after the test" "-y -q module reset mysql" "$(tail -n 1 "$D/fake/dnf.log")"
precheck mysql8.0
has "8.0: Stage 1 goes on" "PRECHECKED" "$(out)"
hasnt "8.0: no module stream" "module enable" "$(cat "$D/fake/dnf.log")"
child prestage 'declare -f stage_prerequisites'
run
pre=$(grep -n "mysql_engine_precheck" "$D/out" | head -n 1 | cut -d: -f1)
dec=$(grep -n "database_skip_decide" "$D/out" | head -n 1 | cut -d: -f1)
chk=$(grep -n "check_existing_server" "$D/out" | head -n 1 | cut -d: -f1)
[[ -n "$pre" && -n "$dec" && -n "$chk" && "$dec" -lt "$pre" && "$pre" -lt "$chk" ]] && ok "Stage 1 tests the MySQL install after the database decision, before anything else" || nok "Stage 1 tests the MySQL install after the database decision, before anything else" "pre=$pre dec=$dec chk=$chk"

# ---------------------------------------------------------------------------
echo "# Stage 3 with MySQL"
# ---------------------------------------------------------------------------
child stage3mysql 'report_step_start() { :; }; report_step_result() { :; }; report_fail() { :; }
set +e
sleep() { :; }
ssh_password_login_off() { :; }
check_agent_setup_at_end() { :; }
# Stage 1 decided on a box without a database server.
DATABASE_SKIP_DECIDED=1
DATABASE_ENGINE=mysql8.4
stage_configuration'
echo 8.4.3 >"$D/fake/version"; touch "$D/fake/ping"
printf '[security]\ntoken=abc\n\n[dbservers.mariadb]\ntype=mysql\nhost=localhost\nport=3306\nuser=root\npassword=old\n' >"$D/agent.conf"
run
log=$(cat "$D/fake/bolt-cli.log")
hasnt "no MariaDB install" "manage-mariadb --action=install" "$log"
hasnt "no MariaDB profile" "manage-mariadb-default-profile" "$log"
has "the panel reads the database server" "refresh-database-server" "$log"
pw=$(sed -n 's/^password="\([0-9a-f]*\)"$/\1/p' "$D/my.cnf")
has "the agent gets root's new login" "password=\"${pw}\"" "$(cat "$D/agent.conf")"

# A bolt-agent login that was not written, and a
# refresh that failed twice, are listed as failed steps; one failed refresh
# is tried again.
stage3() { # $1 agent.conf present (1/0), $2 refresh failures
    child stage3fail 'report_step_start() { :; }; report_step_result() { :; }; report_fail() { :; }
set +e
sleep() { :; }
ssh_password_login_off() { :; }
check_agent_setup_at_end() { :; }
DATABASE_SKIP_DECIDED=1
DATABASE_ENGINE=mysql8.4
stage_configuration
printf "STEP %s\n" "${FAILED_STEPS[@]}"'
    echo 8.4.3 >"$D/fake/version"; touch "$D/fake/ping"
    [[ "$1" == 1 ]] && printf '[security]\ntoken=abc\n\n[dbservers.mariadb]\ntype=mysql\nhost=localhost\nport=3306\nuser=root\npassword=old\n' >"$D/agent.conf"
    echo "$2" >"$D/fake/refresh_fails"
    run
}
stage3 0 0
has "no agent.conf: the agent's login is a failed step" "STEP bolt-agent database login: " "$(out)"
stage3 1 1
hasnt "one failed refresh: tried again, no failed step" "STEP Database server refresh" "$(out)"
eq "one failed refresh: tried twice" "2" "$(grep -c '^refresh-database-server' "$D/fake/bolt-cli.log")"
hasnt "agent.conf there: no failed login step" "STEP bolt-agent database login" "$(out)"
stage3 1 2
has "two failed refreshes: a failed step with the command" "STEP Database server refresh: the panel could not read the database server; run bolt-cli refresh-database-server before Connect Database" "$(out)"

# A database server that is kept (a rerun after an earlier --database run
# stopped before the panel read its server, a converted server): the panel
# reads it too; a refresh that fails twice is a warning, as for the login.
stage3skip() { # $1 refresh failures
    child stage3skip 'report_step_start() { :; }; report_step_result() { :; }; report_fail() { :; }
set +e
sleep() { :; }
ssh_password_login_off() { :; }
check_agent_setup_at_end() { :; }
DATABASE_SKIP_DECIDED=1
SKIP_DATABASE=1
stage_configuration
printf "STEP %s\n" "${FAILED_STEPS[@]}"'
    printf '[client]\nuser=root\npassword="pw"\n' >"$D/my.cnf"
    printf '[security]\ntoken=abc\n\n[dbservers.mariadb]\ntype=mysql\nhost=localhost\nport=3306\nuser=root\npassword=old\n' >"$D/agent.conf"
    echo "$1" >"$D/fake/refresh_fails"
    run
}
stage3skip 0
has "kept database server: the panel reads it" "refresh-database-server" "$(cat "$D/fake/bolt-cli.log")"
hasnt "kept database server: no MariaDB install" "manage-mariadb --action=install" "$(cat "$D/fake/bolt-cli.log")"
stage3skip 2
has "kept database server, refresh fails twice: a warning with the command" "the panel could not read the database server; run bolt-cli refresh-database-server" "$(out)"
hasnt "kept database server, refresh fails twice: no failed step" "STEP Database server refresh" "$(out)"

echo "# ${PASS} passed, ${FAIL} failed"
((FAIL == 0))
