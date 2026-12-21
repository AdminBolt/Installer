#!/usr/bin/env bash
#
# The installer's contract with bolt-migrate (AB-2331). bolt-migrate downloads
# this script at run time (branch latest) and converts live cPanel servers
# with it. A change here once broke every conversion while all of this
# repository's tests passed, so what bolt-migrate relies on is pinned here:
#   - the flags it passes are parsed: --skip-database, --skip-apache,
#     --version=, --source=, --agent-version=, --package=, --channel=;
#   - --auto-upgrade=1, which bolt-migrate passes on every run, and
#     --show-percentages, which get.adminbolt.com passes next to it, are
#     accepted and do nothing. Any other argument the installer does not know
#     is refused (AB-4554), so an option that is dropped one day stays in the
#     parser without effect: a caller that still passes it must keep working.
#     bolt-migrate itself passes the options above only to an installer whose
#     parser has them (supports() in internal/install);
#   - CloudLinux 9 is accepted;
#   - the closing summary keeps the lines bolt-migrate reads when the
#     installer exits non-zero (AB-2480): "CRITICAL <step>: <reason>",
#     "CONVERSION  <step>: <why>", "STOPPED" and "Stage 3 finished with
#     failed critical components", and --cpanel-conversion is parsed;
#   - the report channel convert is in REPORT_CHANNELS (AB-2447): bolt-migrate
#     passes --channel=convert only to an installer whose line lists it;
#   - a conversion is not stopped by the existing-server check (AB-2109):
#     bolt-migrate's arguments on a cPanel server pass Stage 1 without a
#     backup. Tested in tests/preflight_test.sh, section "cPanel conversion".
# Renaming or removing any of these needs a matching bolt-migrate release
# first. bolt-migrate also checks the published installer every day
# (bolt-migrate .github/workflows/installer-compat.yml).
#
#   bash tests/bolt_migrate_contract_test.sh
# INSTALL_SH=/path/to/install.sh runs the same checks against another copy.
#
set -u

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
INSTALL_SH=${INSTALL_SH:-$HERE/../install.sh}

PASS=0
FAIL=0
ok() { PASS=$((PASS + 1)); echo "ok - $1"; }
nok() { FAIL=$((FAIL + 1)); echo "not ok - $1"; }

bash -n "$INSTALL_SH" && ok "install.sh parses" || nok "install.sh parses"

for arm in '--skip-database)' '--skip-apache)' '--cpanel-conversion)' '--version=*)' '--source=*)' '--agent-version=*)' '--package=*)' '--channel=*)'; do
    if grep -qF -- "$arm" "$INSTALL_SH"; then ok "parser has $arm"; else nok "parser has $arm (bolt-migrate passes it)"; fi
done

# The arguments the callers really pass start the install: the real main runs
# up to a stub of Stage 1. Taken from bolt-migrate internal/install/install.go
# and channel_test.go, and WebInstaller install-script.sh.
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
starts() { # the arguments of main
    cat >"$T/child.sh" <<EOF
ADMINBOLT_INSTALL_SOURCE_ONLY=1
. "$(cd "$(dirname "$INSTALL_SH")" && pwd)/$(basename "$INSTALL_SH")"
REPORT_DIR="$T/spool"
REPORT_UNIT_DIR="$T/units"
REPORT_SENDER="$T/libexec/send"
REPORT_MARKER="$T/install-marker"
REPORT_EUID=0
stage_prerequisites() { echo REACHED-STAGE1; exit 0; }
main $(printf '%q ' "$@")
EOF
    (cd "$T" && ADMINBOLT_NO_TELEMETRY=1 "$BASH" child.sh 2>&1) | grep -q REACHED-STAGE1
}
while read -r caller args; do
    # shellcheck disable=SC2086
    if starts $args; then ok "$caller starts the install: $args"; else nok "$caller starts the install: $args"; fi
done <<'EOF'
bolt-migrate --auto-upgrade=1
bolt-migrate --auto-upgrade=1 --version=1.9.0-v1
bolt-migrate --auto-upgrade=1 --skip-database --skip-apache
bolt-migrate --auto-upgrade=1 --skip-database --skip-apache --cpanel-conversion --channel=convert --version=1.9.6-pr1656.3345 --source=testing
bolt-migrate --auto-upgrade=1 --skip-database --skip-apache --version=1.9.0-v1 --agent-version=2.1.0-1.el9 --source=testing --package=bolt-cloudlinux=1.4.0-2.el9
get.adminbolt.com --auto-upgrade=1 --show-percentages
get.adminbolt.com --auto-upgrade=1 --show-percentages --version=1.9.11 --channel=get-script --email=user@example.com --no-telemetry
EOF
if starts --auto-upgrade=1 --no-such-option; then nok "an unknown option is refused"; else ok "an unknown option is refused"; fi

if grep -qE 'almalinux\|rocky\|cloudlinux\)|cloudlinux\)' "$INSTALL_SH"; then ok "CloudLinux 9 accepted by detect_distribution"; else nok "CloudLinux 9 accepted by detect_distribution"; fi

# AB-2480: what bolt-migrate (internal/install) reads from the summary.
for line in '"${RED}CRITICAL${NC}" "$step"' '"${CYAN}CONVERSION${NC}" "$step"' '"${RED}STOPPED${NC}" "$STOPPED_STEP"' 'print_error "Stage 3 finished with failed critical components"'; do
    if grep -qF -- "$line" "$INSTALL_SH"; then ok "summary prints $line"; else nok "summary prints $line (bolt-migrate reads it)"; fi
done
for owned in 'postfix cpanel-exim' 'dovecot cpanel-dovecot' 'powerdns cpanel-pdns'; do
    if grep -qF -- "\"$owned\"" "$INSTALL_SH"; then ok "conversion leaves $owned to the cutover"; else nok "conversion leaves $owned to the cutover (bolt-migrate expects it)"; fi
done

# AB-2447: bolt-migrate (internal/install) reads this line to decide whether
# it passes --channel=convert.
if grep -qE '^REPORT_CHANNELS="([^"]* )?convert( [^"]*)?"$' "$INSTALL_SH"; then ok "REPORT_CHANNELS lists convert"; else nok "REPORT_CHANNELS lists convert (bolt-migrate passes --channel=convert)"; fi

echo "# passed: $PASS, failed: $FAIL"
[[ $FAIL -eq 0 ]]
