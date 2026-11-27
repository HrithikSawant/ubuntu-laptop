#!/usr/bin/env bash
#####################################
# Author:       Hrithik Sawant
# Version:      2.0.0
# Description:  Single-file package bootstrap for Debian/Ubuntu (apt-get only).
#               One registry of named groups drives install, remove, check,
#               search, list, show and shell completion.
# Usage:        ./linux.sh --help
#
# Exit codes:   0 ok | 1 failure | 2 usage error
#               3 check found missing packages
#               4 done, but optional profile members were skipped
#
# Registry:     edit registry_data() below, then run: ./linux.sh lint
#####################################

set -Eeuo pipefail
shopt -s inherit_errexit 2>/dev/null || true

if (( BASH_VERSINFO[0] < 4 || (BASH_VERSINFO[0] == 4 && BASH_VERSINFO[1] < 4) )); then
    echo "linux.sh: bash >= 4.4 is required (found ${BASH_VERSION})" >&2
    exit 1
fi

export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
export LC_ALL=C
umask 022

# =========================================================
# Constants and global state
# =========================================================

SCRIPT_VERSION="2.0.0"
PROG="${0##*/}"
SELF="$(readlink -f -- "${BASH_SOURCE[0]}" 2>/dev/null || true)"
ORIG_ARGS=("$@")

readonly EX_FAIL=1 EX_USAGE=2 EX_MISSING=3 EX_PARTIAL=4
readonly PKG_RE='^[a-z0-9][a-z0-9+.-]+$'       # Debian policy package name
readonly NAME_RE='^[a-z0-9][a-z0-9+._-]*$'     # registry group name
readonly POLICY_RC_MARK='# created by linux.sh --no-start'

EXIT_CODE=0
COMMAND=""
TARGETS=()

DRY_RUN=0
ASSUME_YES=0
NO_UPDATE=0
FORCE_UPDATE=0
NO_RECOMMENDS=0
NO_START=0
PURGE=0
AUTOREMOVE=0
FORCE=0
QUIET=0

UPDATE_TTL="${LINUX_SH_UPDATE_TTL:-86400}"
[[ $UPDATE_TTL =~ ^[0-9]+$ ]] || UPDATE_TTL=86400

UPDATED=0
APT_ACTIVE=0
POLICY_RC_ACTIVE=0
DISTRO_DONE=0
DISTRO_ID="unknown"

# apt behaviour: never prompt, wait for the dpkg lock, retry flaky mirrors,
# keep existing conffiles.
APT_OPTS=(
    -o DPkg::Lock::Timeout=120
    -o Acquire::Retries=3
    -o Dpkg::Options::=--force-confdef
    -o Dpkg::Options::=--force-confold
)

# Packages that remove/purge will never touch (globs). Essential:yes packages
# are protected automatically. Edit to taste.
PROTECTED_GLOBS=(
    sudo ssh openssh-server openssh-client
    ubuntu-minimal ubuntu-standard ubuntu-server ubuntu-server-minimal
    '*-desktop*' ubuntu-wsl ubuntu-pro-client
    debian-* systemd systemd-sysv init apt dpkg libc6 bash coreutils
    python3 python3-minimal cloud-init netplan.io network-manager
    'linux-image-*' 'linux-generic*' 'grub-*' shim-signed
)

# Registry (filled by load_registry)
declare -A GROUP_MEMBERS=() GROUP_CAT=() GROUP_DESC=() GROUP_NOTE=()
GROUP_NAMES=()
SORTED_NAMES=()
REG_ERRORS=()

# Expansion plan (filled by expand_*)
declare -A SEEN=() VISITING=() NOTES_SEEN=()
PKG_TOKEN=()
PKG_LABEL=()
PKG_OPT=()
PLAN_NOTES=()
SERVICE_VISITED=0

# System state (filled by load_state / load_candidates)
declare -A INSTALLED=() CAND=()
PICKED=""

TO_INSTALL=()
ALREADY=()
SKIPPED_OPT=()
MISSING_REQ=()

# =========================================================
# Output
# =========================================================

L_RED='' L_GREEN='' L_YELLOW='' L_NC=''
O_RED='' O_GREEN='' O_NC=''

setup_colors() {
    if [[ -n ${NO_COLOR:-} || ${TERM:-dumb} == dumb ]]; then
        return 0
    fi
    if [[ -t 2 ]]; then
        L_RED=$'\033[0;31m' L_GREEN=$'\033[0;32m' L_YELLOW=$'\033[1;33m' L_NC=$'\033[0m'
    fi
    if [[ -t 1 ]]; then
        O_RED=$'\033[0;31m' O_GREEN=$'\033[0;32m' O_NC=$'\033[0m'
    fi
}

disable_colors() {
    L_RED='' L_GREEN='' L_YELLOW='' L_NC=''
    O_RED='' O_GREEN='' O_NC=''
}

# Logs go to stderr; results (lists, check output, plans) go to stdout.
log_info() {
    if (( ! QUIET )); then
        printf '%s[INFO]%s %s\n' "$L_GREEN" "$L_NC" "$*" >&2
    fi
    return 0
}

log_warn() { printf '%s[WARN]%s %s\n' "$L_YELLOW" "$L_NC" "$*" >&2; }
log_err()  { printf '%s[ERROR]%s %s\n' "$L_RED" "$L_NC" "$*" >&2; }

die()       { log_err "$*"; exit "$EX_FAIL"; }
die_usage() { log_err "$*"; log_err "Try: $PROG --help"; exit "$EX_USAGE"; }

quote() { printf '%q' "$1"; }

print_wrapped() {
    printf '%s\n' "$*" | fold -s -w 74 | sed 's/^/    /'
}

# =========================================================
# Traps
# =========================================================

on_err() {
    local rc=$1 line=$2 cmd=$3
    printf '%s[ERROR]%s internal error (exit %s) at line %s: %s\n' \
        "$L_RED" "$L_NC" "$rc" "$line" "$cmd" >&2
}

on_signal() {
    local name=$1 code=$2
    trap - INT TERM
    log_err "Interrupted (SIG$name)"
    if (( APT_ACTIVE )); then
        log_warn "A package operation may have been interrupted. To recover:"
        log_warn "  dpkg --configure -a && apt-get -f install"
    fi
    exit "$code"
}

cleanup() {
    if (( POLICY_RC_ACTIVE )) && grep -qxF "$POLICY_RC_MARK" /usr/sbin/policy-rc.d 2>/dev/null; then
        rm -f /usr/sbin/policy-rc.d
    fi
}

# =========================================================
# Registry
#
# name | members | category | description | note
#
#   members   space-separated. "@group" includes another group, a bare word is
#             an apt package. "a,b" means "first of a, b that is available".
#   category  "profile" groups are best-effort: members without an install
#             candidate are skipped with a warning (exit code 4).
#             Everything else is strict: a missing package aborts the run
#             before anything is installed.
#   note      optional text shown after install and by "show".
#
# Keep descriptions and notes free of the '|' character.
# =========================================================

registry_data() {
    cat <<'EOF'
# --- network ------------------------------------------------------------
curl|curl|net|Transfer data with URLs|
wget|wget|net|Non-interactive file downloader|
dns|bind9-dnsutils,dnsutils|net|dig, nslookup and friends|
net-tools|net-tools|net|Legacy ifconfig/netstat/route (superseded by iproute2)|
iproute2|iproute2|net|Modern networking tools: ip, ss, tc|
ping|iputils-ping|net|ping and friends|
telnet|telnet|net|Telnet client|
netcat|netcat-openbsd|net|OpenBSD netcat (nc)|
socat|socat|net|Multipurpose socket relay|
nmap|nmap|net|Network scanner and port mapper|
tcpdump|tcpdump|net|Packet capture and analysis|
traceroute|traceroute|net|Trace the route to a host|
mtr|mtr-tiny|net|Combined ping and traceroute|
iperf3|iperf3|net|Network bandwidth measurement|
ethtool|ethtool|net|NIC settings and statistics|
whois|whois|net|Domain and IP registration lookup|
rsync|rsync|net|Fast incremental file transfer|
ssh-client|openssh-client|net|OpenSSH client|
ca-certificates|ca-certificates|net|Common CA certificates|
gnupg|gnupg|net|GnuPG signing and encryption|

# --- editors, shells, terminals ----------------------------------------
vim|vim|editor|Vi IMproved|
nano|nano|editor|Small, friendly text editor|
tmux|tmux|terminal|Terminal multiplexer|
screen|screen|terminal|GNU screen terminal multiplexer|
terminator|terminator|terminal|Multi-pane terminal emulator (GUI)|
zsh|zsh|shell|Z shell|
bash-completion|bash-completion|shell|Programmable completion for bash|
direnv|direnv|shell|Per-directory environment variables|
sudo|sudo|system|Privilege escalation|

# --- vcs and everyday tools --------------------------------------------
git|git|vcs|Distributed version control|
git-lfs|git-lfs|vcs|Git large file storage|
tig|tig|vcs|Text-mode git browser|
gh|gh|vcs|GitHub command-line client|
jq|jq|util|JSON processor|
tree|tree|util|Directory listing as a tree|
htop|htop|util|Interactive process viewer|
zip|zip|util|Create zip archives|
unzip|unzip|util|Extract zip archives|
p7zip|p7zip-full|util|7-Zip archiver|
xz|xz-utils|util|XZ compression|
bzip2|bzip2|util|bzip2 compression|
pv|pv|util|Pipe progress viewer|
bc|bc|util|Arbitrary precision calculator|
less|less|util|Pager|
file|file|util|Detect file types|
psmisc|psmisc|util|killall, pstree, fuser|
ncdu|ncdu|util|Interactive disk usage analyzer|
fzf|fzf|util|Fuzzy finder|
bat|bat|util|cat with syntax highlighting|The binary is called 'batcat' on Debian/Ubuntu. For the usual name: sudo ln -s "$(command -v batcat)" /usr/local/bin/bat
ripgrep|ripgrep|util|Fast recursive grep (universe on Ubuntu)|
fd|fd-find|util|Fast find alternative (universe on Ubuntu)|The binary is called 'fdfind'. For the usual name: sudo ln -s "$(command -v fdfind)" /usr/local/bin/fd
shellcheck|shellcheck|util|Static analysis for shell scripts|
man-db|man-db|util|Manual page viewer|

# --- languages and toolchains ------------------------------------------
python|python3|lang|Python 3 interpreter|
pip|python3-pip|lang|Python package installer|
venv|python3-venv|lang|Python virtual environments|
pipx|pipx|lang|Install Python CLI apps in isolation|
python-dev|python3-dev|lang|Python 3 headers for building extensions|
go|golang-go|lang|Go toolchain (distro version)|
node|nodejs|lang|Node.js runtime (distro version)|
npm|npm|lang|Node package manager|
java|default-jdk|lang|Default OpenJDK development kit|
maven|maven|lang|Java build and dependency tool|
ruby|ruby|lang|Ruby interpreter|
rust|cargo|lang|Rust package manager and compiler|
build-essential|build-essential|build|Compiler toolchain meta-package|
gcc|gcc|build|GNU C compiler|
g++|g++|build|GNU C++ compiler|
make|make|build|GNU make|
cmake|cmake|build|Cross-platform build system|
ninja|ninja-build|build|Small, fast build system|
pkg-config|pkg-config|build|Compile and link flag helper|
autoconf|autoconf|build|Generate configure scripts|
automake|automake|build|Generate Makefile.in files|
libtool|libtool|build|Generic library support script|
clang|clang|build|LLVM C/C++ compiler|
gdb|gdb|build|GNU debugger|
valgrind|valgrind|build|Memory error detector and profiler|
strace|strace|build|Trace system calls|
ltrace|ltrace|build|Trace library calls|

# --- observability and performance -------------------------------------
lsof|lsof|monitor|List open files and sockets|
sysstat|sysstat|monitor|sar, iostat, mpstat, pidstat|
iotop|iotop|monitor|Per-process disk IO|
iftop|iftop|monitor|Per-connection bandwidth|
atop|atop|monitor|Advanced system and process monitor|
vnstat|vnstat|monitor|Network traffic statistics|
stress|stress|monitor|CPU/memory/IO load generator|
stress-ng|stress-ng|monitor|Extended stress and load testing|
fio|fio|monitor|Flexible disk IO benchmark|
logrotate|logrotate|monitor|Rotate and compress logs|
chrony|chrony|monitor|NTP client and server|

# --- containers and security -------------------------------------------
docker|docker.io|container|Docker engine from the distro|Add yourself to the docker group to run without sudo: sudo usermod -aG docker "$USER" (re-login required).
docker-compose|docker-compose-v2,docker-compose|container|Docker Compose|
podman|podman|container|Daemonless container engine|
ufw|ufw|security|Uncomplicated firewall (installed, not enabled)|
fail2ban|fail2ban|security|Ban hosts with repeated auth failures|

# --- database clients --------------------------------------------------
psql|postgresql-client|dbclient|PostgreSQL command-line client|
redis-cli|redis-tools|dbclient|Redis command-line client and tools|
sqlite|sqlite3|dbclient|SQLite command-line shell|
mariadb-client|mariadb-client|dbclient|MariaDB/MySQL command-line client|

# --- services (start on install unless --no-start) ---------------------
postgres|postgresql|service|PostgreSQL server (meta-package)|Pulls the current postgresql-NN server. Removing only the meta-package leaves the server and its data installed.
redis|redis-server|service|Redis server|
nginx|nginx|service|nginx web server|
node-exporter|prometheus-node-exporter|service|Prometheus node exporter|

# --- profiles -----------------------------------------------------------
base|@curl @wget @git @vim @nano @tmux @jq @tree @htop @zip @unzip @dns @net-tools|profile|Everyday command-line tools|
developer|@base @git-lfs @tig @gh @python @pip @venv @pipx @python-dev @build-essential @gcc @g++ @make @cmake @ninja @pkg-config @clang @gdb @valgrind @strace @ripgrep @fd @bat @fzf @direnv @shellcheck @sqlite @psql @redis-cli @bash-completion|profile|Base tools plus compilers, debuggers and Python tooling|
database|@postgres @redis|profile|PostgreSQL and Redis servers|
sre|@base @iproute2 @ping @netcat @tcpdump @traceroute @mtr @nmap @iperf3 @ethtool @rsync @ssh-client @lsof @strace @sysstat @iotop @iftop @atop @ncdu @stress @stress-ng @fio @logrotate @chrony @psmisc @node-exporter @nginx|profile|Observability, network debugging and load-testing toolkit|
EOF
}

trim_into() {
    local -n _tr_ref=$1
    local s=$_tr_ref
    s="${s#"${s%%[![:space:]]*}"}"
    s="${s%"${s##*[![:space:]]}"}"
    _tr_ref=$s
}

valid_pkg()  { [[ $1 =~ $PKG_RE ]]; }
valid_name() { [[ $1 =~ $NAME_RE ]]; }
is_group()   { valid_name "$1" && [[ -n ${GROUP_MEMBERS[$1]+x} ]]; }

contains_ci() { [[ ${1,,} == *"${2,,}"* ]]; }

load_registry() {
    local line name members cat desc note seps lineno=0

    while IFS= read -r line || [[ -n $line ]]; do
        lineno=$((lineno + 1))
        trim_into line
        if [[ -z $line || $line == '#'* ]]; then
            continue
        fi

        seps=${line//[^|]/}
        if (( ${#seps} != 4 )); then
            REG_ERRORS+=("line $lineno: expected 5 fields: name|members|category|description|note")
            continue
        fi

        IFS='|' read -r name members cat desc note <<<"$line"
        trim_into name
        trim_into members
        trim_into cat
        trim_into desc
        trim_into note

        if ! valid_name "$name"; then
            REG_ERRORS+=("line $lineno: invalid group name '$name'")
            continue
        fi
        if [[ -n ${GROUP_MEMBERS[$name]+x} ]]; then
            REG_ERRORS+=("line $lineno: duplicate group '$name'")
            continue
        fi
        if [[ -z $members ]]; then
            REG_ERRORS+=("line $lineno: group '$name' has no members")
            continue
        fi
        if [[ ! $cat =~ ^[a-z0-9-]+$ ]]; then
            REG_ERRORS+=("line $lineno: group '$name' has invalid category '$cat'")
            continue
        fi

        GROUP_MEMBERS[$name]=$members
        GROUP_CAT[$name]=$cat
        GROUP_DESC[$name]=$desc
        GROUP_NOTE[$name]=$note
        GROUP_NAMES+=("$name")
    done < <(registry_data)

    if (( ${#GROUP_NAMES[@]} )); then
        mapfile -t SORTED_NAMES < <(printf '%s\n' "${GROUP_NAMES[@]}" | sort)
    fi
    return 0
}

# Command words. Sets CANON. Real commands always win over alias names.
canon_command() {
    case $1 in
        install|add)        CANON=install ;;
        remove|rm|uninstall) CANON=remove ;;
        purge)              CANON=purge ;;
        check|status)       CANON=check ;;
        search)             CANON=search ;;
        list|ls)            CANON=list ;;
        show)               CANON=show ;;
        update)             CANON=update ;;
        lint)               CANON=lint ;;
        completion)         CANON=completion ;;
        version)            CANON=version ;;
        help|usage)         CANON=help ;;
        *) return 1 ;;
    esac
}

is_reserved() {
    local CANON=""
    if canon_command "$1"; then
        return 0
    fi
    case $1 in
        dry-run|yes|quiet|no-update|force-update|minimal|no-recommends|no-start|autoremove|force|no-color) return 0 ;;
        *) return 1 ;;
    esac
}

# =========================================================
# Expansion: targets -> flat package list
# =========================================================

reset_plan() {
    SEEN=()
    VISITING=()
    NOTES_SEEN=()
    PKG_TOKEN=()
    PKG_LABEL=()
    PKG_OPT=()
    PLAN_NOTES=()
    SERVICE_VISITED=0
}

# token is "pkg" or "a,b" (first available alternative wins)
add_token() {
    local tok=$1 label=$2 opt=$3 alt idx
    local -a alts

    IFS=, read -r -a alts <<<"$tok"
    for alt in "${alts[@]}"; do
        if ! valid_pkg "$alt"; then
            die "invalid apt package name $(quote "$alt") (in '$label')"
        fi
    done

    if [[ -n ${SEEN[$tok]+x} ]]; then
        idx=${SEEN[$tok]}
        if (( opt == 0 )); then
            PKG_OPT[idx]=0
        fi
        return 0
    fi
    SEEN[$tok]=${#PKG_TOKEN[@]}
    PKG_TOKEN+=("$tok")
    PKG_LABEL+=("$label")
    PKG_OPT+=("$opt")
    return 0
}

expand_group() {
    local g=$1 opt=$2 m
    local -a members

    if [[ -n ${VISITING[$g]+x} ]]; then
        die "group cycle detected at '$g'"
    fi
    VISITING[$g]=1

    if [[ ${GROUP_CAT[$g]} == profile ]]; then
        opt=1
    fi
    if [[ ${GROUP_CAT[$g]} == service ]]; then
        SERVICE_VISITED=1
    fi
    if [[ -n ${GROUP_NOTE[$g]} && -z ${NOTES_SEEN[$g]+x} ]]; then
        NOTES_SEEN[$g]=1
        PLAN_NOTES+=("$g: ${GROUP_NOTE[$g]}")
    fi

    read -r -a members <<<"${GROUP_MEMBERS[$g]}"
    for m in "${members[@]}"; do
        if [[ $m == @* ]]; then
            if ! is_group "${m#@}"; then
                die "group '$g' references unknown group '$m'"
            fi
            expand_group "${m#@}" "$opt"
        else
            add_token "$m" "$g" "$opt"
        fi
    done

    unset 'VISITING[$g]'
    return 0
}

# One resolver for every command: group name -> its packages, otherwise a
# validated raw apt package name. Anything else is a usage error.
expand_targets() {
    local t
    for t in "${TARGETS[@]}"; do
        if is_group "$t"; then
            expand_group "$t" 0
        elif valid_pkg "$t"; then
            add_token "$t" "$t" 0
        else
            die_usage "invalid package or group name: $(quote "$t")"
        fi
    done
    return 0
}

expand_all_aliases() {
    local g
    for g in "${SORTED_NAMES[@]}"; do
        if [[ ${GROUP_CAT[$g]} != profile ]]; then
            expand_group "$g" 0
        fi
    done
    return 0
}

# =========================================================
# System state
# =========================================================

detect_distro() {
    local id like
    local -a osr=()

    if (( DISTRO_DONE )); then
        return 0
    fi
    if ! command -v apt-get >/dev/null 2>&1 || ! command -v dpkg-query >/dev/null 2>&1; then
        die "apt-get/dpkg not found: this tool supports Debian and Ubuntu only"
    fi
    if [[ -r /etc/os-release ]]; then
        # shellcheck disable=SC1091
        mapfile -t osr < <( . /etc/os-release; printf '%s\n' "${ID:-}" "${ID_LIKE:-}" )
        id=${osr[0]:-}
        like=${osr[1]:-}
        case " $id $like " in
            *" debian "*|*" ubuntu "*) ;;
            *) die "unsupported distribution '$id' (Debian/Ubuntu and derivatives only)" ;;
        esac
        DISTRO_ID=${id:-unknown}
    fi
    DISTRO_DONE=1
    return 0
}

# One dpkg-query for everything; "hold" and other want-states still count as
# installed because only the real status is read.
load_state() {
    local pkg status
    INSTALLED=()
    while IFS=$'\t' read -r pkg status; do
        if [[ $status == installed ]]; then
            INSTALLED[$pkg]=1
        fi
    done < <(dpkg-query -W -f='${Package}\t${db:Status-Status}\n' 2>/dev/null || true)
    return 0
}

# One apt-cache call for all names; CAND[pkg]=candidate version.
load_candidates() {
    local pkg ver
    CAND=()
    if (( $# == 0 )); then
        return 0
    fi
    while IFS=$'\t' read -r pkg ver; do
        CAND[$pkg]=$ver
    done < <(apt-cache policy -- "$@" 2>/dev/null \
        | awk '/^[^ ]/ { n = $1; sub(/:$/, "", n) } /^  Candidate:/ { print n "\t" $2 }')
    return 0
}

# Sets PICKED: installed alternative first, then first with a candidate.
pick_pkg() {
    local alt cand
    local -a alts
    PICKED=""
    IFS=, read -r -a alts <<<"$1"
    for alt in "${alts[@]}"; do
        if [[ -n ${INSTALLED[$alt]+x} ]]; then
            PICKED=$alt
            return 0
        fi
    done
    for alt in "${alts[@]}"; do
        cand=${CAND[$alt]:-}
        if [[ -n $cand && $cand != "(none)" ]]; then
            PICKED=$alt
            return 0
        fi
    done
    return 0
}

dpkg_audit() {
    local out
    out=$(dpkg --audit 2>&1 || true)
    if [[ -z $out ]]; then
        return 0
    fi
    printf '%s\n' "$out" >&2
    if (( DRY_RUN )); then
        log_warn "dpkg reports a broken or half-configured state (see above)"
        return 0
    fi
    die "dpkg is in a broken state. Repair first: dpkg --configure -a && apt-get -f install"
}

# =========================================================
# Privilege handling and apt wrapper
# =========================================================

ensure_root() {
    if (( EUID == 0 )); then
        return 0
    fi
    if command -v sudo >/dev/null 2>&1 && [[ -f $SELF && $SELF != /dev/* && $SELF != /proc/* ]]; then
        log_info "Root is required; re-running with sudo"
        exec sudo -- bash "$SELF" "${ORIG_ARGS[@]}"
    fi
    die "root is required. Run as root, e.g.: su -c 'bash ${SELF:-$PROG} ...'"
}

run_apt() {
    local rc=0
    APT_ACTIVE=1
    env DEBIAN_FRONTEND=noninteractive \
        NEEDRESTART_MODE=l \
        APT_LISTCHANGES_FRONTEND=none \
        apt-get "${APT_OPTS[@]}" "$@" || rc=$?
    APT_ACTIVE=0
    return "$rc"
}

apt_lists_empty() {
    [[ -z "$(find /var/lib/apt/lists -maxdepth 1 -type f \
        \( -name '*Packages*' -o -name '*Release' \) -print -quit 2>/dev/null)" ]]
}

# The success stamp exists on Ubuntu (and Debian with apt-daily). Without it,
# staleness is handled lazily: a missing candidate triggers one update.
apt_lists_stale() {
    local stamp=/var/lib/apt/periodic/update-success-stamp
    [[ -e $stamp ]] || return 1
    [[ -n "$(find "$stamp" -mmin "+$((UPDATE_TTL / 60))" 2>/dev/null)" ]]
}

do_update() {
    UPDATED=1
    log_info "Updating package lists (apt-get update)"
    if run_apt -qq update; then
        return 0
    fi
    log_warn "apt-get update failed"
    return 1
}

maybe_update() {
    local reason=""
    if apt_lists_empty; then
        reason="package lists are empty"
    elif (( FORCE_UPDATE )); then
        reason="--force-update given"
    elif apt_lists_stale; then
        reason="package lists are older than ${UPDATE_TTL}s"
    fi
    if [[ -z $reason ]]; then
        return 0
    fi
    if (( NO_UPDATE )); then
        log_warn "$reason, but --no-update was given"
        return 0
    fi
    if (( DRY_RUN )); then
        log_info "Would run apt-get update ($reason)"
        return 0
    fi
    log_info "Refreshing package lists: $reason"
    if ! do_update; then
        if apt_lists_empty; then
            die "apt-get update failed and there are no package lists to work from"
        fi
        log_warn "continuing with the existing package lists"
    fi
    return 0
}

confirm() {
    local answer
    if (( ASSUME_YES )) || [[ ! -t 0 ]]; then
        return 0
    fi
    read -r -p "Proceed? [y/N] " answer || return 1
    [[ ${answer,,} == y || ${answer,,} == yes ]]
}

# Keep daemons from starting during install (containers, image builds).
block_service_start() {
    local f=/usr/sbin/policy-rc.d
    if [[ -e $f ]]; then
        log_warn "$f already exists; leaving it alone (--no-start may not apply)"
        return 0
    fi
    printf '#!/bin/sh\n%s\nexit 101\n' "$POLICY_RC_MARK" >"$f"
    chmod 755 "$f"
    POLICY_RC_ACTIVE=1
    return 0
}

# =========================================================
# install
# =========================================================

plan_install() {
    local i tok pkg label
    local -a names=() alts=()
    local -A queued=()

    TO_INSTALL=()
    ALREADY=()
    SKIPPED_OPT=()
    MISSING_REQ=()

    for tok in "${PKG_TOKEN[@]}"; do
        IFS=, read -r -a alts <<<"$tok"
        names+=("${alts[@]}")
    done
    load_candidates "${names[@]}"

    for i in "${!PKG_TOKEN[@]}"; do
        tok=${PKG_TOKEN[i]}
        label=${PKG_LABEL[i]}
        pick_pkg "$tok"
        pkg=$PICKED
        if [[ -z $pkg ]]; then
            if (( PKG_OPT[i] )); then
                SKIPPED_OPT+=("${tok%%,*}")
            elif [[ $label == "${tok%%,*}" ]]; then
                MISSING_REQ+=("${tok%%,*}")
            else
                MISSING_REQ+=("${tok%%,*} (from '$label')")
            fi
            continue
        fi
        if [[ -n ${queued[$pkg]+x} ]]; then
            continue
        fi
        queued[$pkg]=1
        if [[ -n ${INSTALLED[$pkg]+x} ]]; then
            ALREADY+=("$pkg")
        else
            TO_INSTALL+=("$pkg")
        fi
    done
    return 0
}

# Packages that were already present may only be there as auto-installed
# dependencies; mark them manual so "apt autoremove" will not delete them later.
mark_manual() {
    local -a autos=()
    if (( ${#ALREADY[@]} == 0 )); then
        return 0
    fi
    mapfile -t autos < <(apt-mark showauto "${ALREADY[@]}" 2>/dev/null || true)
    if (( ${#autos[@]} == 0 )); then
        return 0
    fi
    if (( DRY_RUN )); then
        log_info "Would mark as manually installed: ${autos[*]}"
        return 0
    fi
    log_info "Marking as manually installed (protects from autoremove): ${autos[*]}"
    apt-mark manual "${autos[@]}" >/dev/null
    return 0
}

finish_install() {
    local n
    if (( ${#PLAN_NOTES[@]} )); then
        printf '\nNotes:\n'
        for n in "${PLAN_NOTES[@]}"; do
            printf '  - %s\n' "$n"
        done
    fi
    if (( ${#SKIPPED_OPT[@]} )); then
        EXIT_CODE=$EX_PARTIAL
    fi
    return 0
}

cmd_install() {
    local p
    local -a recs=()

    if (( ${#TARGETS[@]} == 0 )); then
        die_usage "install: give at least one alias, profile or apt package (see: $PROG list)"
    fi
    detect_distro
    reset_plan
    expand_targets
    if (( ! DRY_RUN )); then
        ensure_root
    fi
    dpkg_audit
    load_state
    maybe_update
    plan_install

    # Stale lists are the usual reason for "no candidate": update once, re-plan.
    if (( ${#MISSING_REQ[@]} > 0 && ! NO_UPDATE && ! UPDATED && ! DRY_RUN )); then
        log_info "Some packages have no candidate; refreshing package lists once"
        do_update || true
        plan_install
    fi

    if (( ${#MISSING_REQ[@]} )); then
        log_err "No installation candidate for: ${MISSING_REQ[*]}"
        if [[ $DISTRO_ID == ubuntu ]]; then
            log_err "Hint: it may live in the 'universe' component (add-apt-repository universe)."
        fi
        log_err "Nothing was installed. Check the name, run '$PROG update', and verify your apt sources."
        exit "$EX_FAIL"
    fi
    for p in "${SKIPPED_OPT[@]}"; do
        log_warn "skipping '$p': no installation candidate (optional member of a profile)"
    done

    printf '\n'
    if (( ${#TO_INSTALL[@]} )); then
        printf 'Will install (%d):\n' "${#TO_INSTALL[@]}"
        print_wrapped "${TO_INSTALL[*]}"
    fi
    if (( ${#ALREADY[@]} )); then
        printf 'Already installed (%d):\n' "${#ALREADY[@]}"
        print_wrapped "${ALREADY[*]}"
    fi

    if (( SERVICE_VISITED && ${#TO_INSTALL[@]} )); then
        log_info "Service packages usually start on install (use --no-start to prevent that)."
        if [[ ! -d /run/systemd/system ]]; then
            log_info "No systemd detected (container or WSL?): service start-up may be skipped or warn."
        fi
    fi

    if (( NO_RECOMMENDS )); then
        recs=(--no-install-recommends)
    fi

    if (( ${#TO_INSTALL[@]} == 0 )); then
        log_info "Nothing to install"
        mark_manual
        finish_install
        return 0
    fi

    if (( DRY_RUN )); then
        local out
        out=$(run_apt -s install -y --no-remove "${recs[@]}" -- "${TO_INSTALL[@]}" 2>&1) \
            || { printf '%s\n' "$out" >&2; die "dry run: apt reports this install cannot be done as requested"; }
        printf '\nDry run: apt would install:\n'
        printf '%s\n' "$out" | awk '/^Inst /{print "    " $2}'
        mark_manual
        finish_install
        return 0
    fi

    if ! confirm; then
        log_info "Aborted"
        return 0
    fi
    if (( NO_START )); then
        block_service_start
    fi

    local -a cmd=(install -y --no-remove "${recs[@]}" -- "${TO_INSTALL[@]}")
    if ! run_apt "${cmd[@]}"; then
        if (( ! NO_UPDATE && ! UPDATED )); then
            log_warn "install failed; refreshing package lists and retrying once"
            if ! { do_update && run_apt "${cmd[@]}"; }; then
                die "apt-get install failed. If it was interrupted, run: dpkg --configure -a && apt-get -f install"
            fi
        else
            die "apt-get install failed. If it was interrupted, run: dpkg --configure -a && apt-get -f install"
        fi
    fi

    mark_manual
    log_info "Done: ${#TO_INSTALL[@]} installed, ${#ALREADY[@]} already present, ${#SKIPPED_OPT[@]} skipped"
    finish_install
    return 0
}

# =========================================================
# remove / purge
# =========================================================

is_protected() {
    local pkg=$1 glob
    for glob in "${PROTECTED_GLOBS[@]}"; do
        # shellcheck disable=SC2053  # glob match is intended
        if [[ $pkg == $glob ]]; then
            return 0
        fi
    done
    return 1
}

cmd_remove() {
    local tok pkg verb=remove out kind
    local -a want=() sim=() extras=() protected=() ar=()
    local -A wanted=()

    if (( ${#TARGETS[@]} == 0 )); then
        die_usage "remove: give at least one alias, profile or apt package"
    fi
    detect_distro
    reset_plan
    expand_targets
    if (( ! DRY_RUN )); then
        ensure_root
    fi
    dpkg_audit
    load_state
    CAND=()

    for tok in "${PKG_TOKEN[@]}"; do
        pick_pkg "$tok"
        if [[ -z $PICKED ]]; then
            log_warn "${tok%%,*} is not installed"
        elif [[ -z ${wanted[$PICKED]+x} ]]; then
            wanted[$PICKED]=1
            want+=("$PICKED")
        fi
    done
    if (( ${#want[@]} == 0 )); then
        log_info "Nothing to remove"
        return 0
    fi

    if (( PURGE )); then
        verb=purge
    fi
    if (( AUTOREMOVE )); then
        ar=(--autoremove)
    fi

    # Simulate first: this is the real set apt would remove.
    out=$(run_apt -s "$verb" "${ar[@]}" -- "${want[@]}" 2>&1) \
        || { printf '%s\n' "$out" >&2; die "apt cannot simulate this removal"; }
    mapfile -t sim < <(printf '%s\n' "$out" | awk '$1 == "Remv" || $1 == "Purg" { print $2 }')
    for pkg in "${sim[@]}"; do
        if [[ -z ${wanted[$pkg]+x} ]]; then
            extras+=("$pkg")
        fi
    done

    # Protected: globs plus anything dpkg flags Essential.
    for pkg in "${sim[@]}"; do
        if is_protected "$pkg"; then
            protected+=("$pkg")
        fi
    done
    if (( ${#sim[@]} )); then
        while IFS=$'\t' read -r pkg kind; do
            if [[ $kind == yes ]]; then
                protected+=("$pkg")
            fi
        done < <(dpkg-query -W -f='${Package}\t${Essential}\n' -- "${sim[@]}" 2>/dev/null || true)
    fi
    if (( ${#protected[@]} )); then
        log_err "Refusing: this would remove protected packages: ${protected[*]}"
        log_err "Protected packages are never removed by this tool (see PROTECTED_GLOBS)."
        exit "$EX_FAIL"
    fi

    if (( ${#extras[@]} && ! FORCE )); then
        log_err "Removing ${want[*]} would also remove ${#extras[@]} other package(s):"
        print_wrapped "${extras[*]}" >&2
        log_err "Re-run with --force if that is what you want (use --dry-run to preview)."
        exit "$EX_FAIL"
    fi

    printf '\nWill %s (%d):\n' "$verb" "${#sim[@]}"
    print_wrapped "${sim[*]}"

    if (( DRY_RUN )); then
        printf '\nDry run: nothing was changed.\n'
        return 0
    fi
    if (( ! ASSUME_YES )) && [[ ! -t 0 ]]; then
        die "refusing to remove packages non-interactively without --yes"
    fi
    if ! confirm; then
        log_info "Aborted"
        return 0
    fi

    run_apt "$verb" -y "${ar[@]}" -- "${want[@]}" \
        || die "apt-get $verb failed. If it was interrupted, run: dpkg --configure -a && apt-get -f install"
    log_info "Done: ${#sim[@]} package(s) ${verb}d"
    return 0
}

# =========================================================
# check
# =========================================================

cmd_check() {
    local i tok pkg label mark present=0 missing=0

    detect_distro
    reset_plan
    if (( ${#TARGETS[@]} )); then
        expand_targets
    else
        expand_all_aliases
    fi
    load_state
    CAND=()

    printf '\n'
    for i in "${!PKG_TOKEN[@]}"; do
        tok=${PKG_TOKEN[i]}
        label=${PKG_LABEL[i]}
        pick_pkg "$tok"
        if [[ -n $PICKED ]]; then
            present=$((present + 1))
            if (( QUIET )); then
                continue
            fi
            printf '%s[ ok ]%s %-16s %s\n' "$O_GREEN" "$O_NC" "$label" "$PICKED"
        else
            missing=$((missing + 1))
            pkg=${tok%%,*}
            mark="${O_RED}[ -- ]${O_NC}"
            printf '%s %-16s %s\n' "$mark" "$label" "${tok//,/ | }"
        fi
    done
    printf '\nInstalled: %d   Missing: %d\n' "$present" "$missing"

    if (( missing )); then
        EXIT_CODE=$EX_MISSING
    fi
    return 0
}

# =========================================================
# search
# =========================================================

search_one() {
    local term=$1 name pkg hay count=0 esc shown=0
    local -a hits=() lines=()

    printf '\nSearch: %s\n' "$(quote "$term")"

    printf '\nRegistry\n--------\n'
    for name in "${SORTED_NAMES[@]}"; do
        hay="$name ${GROUP_MEMBERS[$name]} ${GROUP_CAT[$name]} ${GROUP_DESC[$name]}"
        if contains_ci "$hay" "$term"; then
            printf '  %-16s %-28s %s\n' "$name" "${GROUP_MEMBERS[$name]:0:28}" "${GROUP_DESC[$name]}"
            count=$((count + 1))
        fi
    done
    if (( count == 0 )); then
        printf '  (no registry matches)\n'
    fi

    printf '\nInstalled\n---------\n'
    for pkg in "${!INSTALLED[@]}"; do
        if contains_ci "$pkg" "$term"; then
            hits+=("$pkg")
        fi
    done
    if (( ${#hits[@]} )); then
        mapfile -t hits < <(printf '%s\n' "${hits[@]}" | sort)
        for pkg in "${hits[@]}"; do
            printf '  %s\n' "$pkg"
            shown=$((shown + 1))
            if (( shown >= 40 )); then
                printf '  ... and %d more\n' $(( ${#hits[@]} - shown ))
                break
            fi
        done
    else
        printf '  (no installed matches)\n'
    fi

    printf '\nAPT repository\n--------------\n'
    # apt-cache search takes a regex: escape the user's text so it is literal.
    esc=$(printf '%s' "$term" | sed 's/[][\.*^$+?(){}|]/\\&/g')
    mapfile -t lines < <(apt-cache search -- "$esc" 2>/dev/null | sort)
    if (( ${#lines[@]} )); then
        shown=0
        for name in "${lines[@]}"; do
            printf '  %s\n' "$name"
            shown=$((shown + 1))
            if (( shown >= 20 )); then
                printf '  ... and %d more (apt-cache search %s)\n' $(( ${#lines[@]} - shown )) "$(quote "$term")"
                break
            fi
        done
    elif apt_lists_empty; then
        printf '  (apt lists are empty: run "%s update" first)\n' "$PROG"
    else
        printf '  (no repository matches)\n'
    fi
    return 0
}

cmd_search() {
    local term
    if (( ${#TARGETS[@]} == 0 )); then
        die_usage "search: give a search term"
    fi
    detect_distro
    load_state
    for term in "${TARGETS[@]}"; do
        search_one "$term"
    done
    printf '\n'
    return 0
}

# =========================================================
# list / show
# =========================================================

cmd_list() {
    local filter=${TARGETS[0]:-} name cat members
    local -a cats=()

    mapfile -t cats < <(for name in "${SORTED_NAMES[@]}"; do printf '%s\n' "${GROUP_CAT[$name]}"; done | sort -u)

    if [[ -n $filter ]]; then
        if [[ $filter == profiles ]]; then
            filter=profile
        fi
        local known=0
        for cat in "${cats[@]}"; do
            if [[ $cat == "$filter" ]]; then
                known=1
            fi
        done
        if (( ! known )); then
            die_usage "no such category: $(quote "$filter") (categories: ${cats[*]})"
        fi
        cats=("$filter")
    else
        # profiles first
        local -a ordered=(profile)
        for cat in "${cats[@]}"; do
            if [[ $cat != profile ]]; then
                ordered+=("$cat")
            fi
        done
        cats=("${ordered[@]}")
    fi

    for cat in "${cats[@]}"; do
        printf '\n[%s]\n' "$cat"
        for name in "${SORTED_NAMES[@]}"; do
            if [[ ${GROUP_CAT[$name]} != "$cat" ]]; then
                continue
            fi
            members=${GROUP_MEMBERS[$name]}
            if (( ${#members} > 30 )); then
                members="${members:0:27}..."
            fi
            printf '  %-16s %-30s %s\n' "$name" "$members" "${GROUP_DESC[$name]}"
        done
    done
    printf '\n%d groups. Details: %s show <name>\n' "${#GROUP_NAMES[@]}" "$PROG"
    return 0
}

print_tree() {
    local g=$1 indent=$2 m
    local -a members
    read -r -a members <<<"${GROUP_MEMBERS[$g]}"
    for m in "${members[@]}"; do
        if [[ $m == @* ]]; then
            printf '%*s%s  (%s)\n' "$indent" '' "$m" "${GROUP_DESC[${m#@}]}"
            print_tree "${m#@}" $((indent + 2))
        else
            printf '%*s%s\n' "$indent" '' "${m//,/ | }"
        fi
    done
    return 0
}

cmd_show() {
    local t
    if (( ${#TARGETS[@]} == 0 )); then
        die_usage "show: give a group name"
    fi
    for t in "${TARGETS[@]}"; do
        if ! is_group "$t"; then
            log_warn "$(quote "$t") is not in the registry (use '$PROG search $(quote "$t")')"
            continue
        fi
        printf '\n%s  [%s]\n  %s\n' "$t" "${GROUP_CAT[$t]}" "${GROUP_DESC[$t]}"
        reset_plan
        expand_group "$t" 0
        printf '\n  Members:\n'
        print_tree "$t" 4
        printf '\n  Packages (%d):\n' "${#PKG_TOKEN[@]}"
        local -a shown=("${PKG_TOKEN[@]//,/ | }")
        print_wrapped "${shown[*]}"
        if [[ -n ${GROUP_NOTE[$t]} ]]; then
            printf '\n  Note: %s\n' "${GROUP_NOTE[$t]}"
        fi
    done
    printf '\n'
    return 0
}

# =========================================================
# update / lint / completion / version / help
# =========================================================

cmd_update() {
    detect_distro
    ensure_root
    if ! do_update; then
        exit "$EX_FAIL"
    fi
    return 0
}

cmd_lint() {
    local name m alt out errs=0 e
    local -a members alts

    for e in "${REG_ERRORS[@]}"; do
        log_err "registry: $e"
        errs=$((errs + 1))
    done

    for name in "${SORTED_NAMES[@]}"; do
        if is_reserved "$name"; then
            log_err "group '$name' collides with a command or option word and is unreachable as '$PROG $name'"
            errs=$((errs + 1))
        fi
        read -r -a members <<<"${GROUP_MEMBERS[$name]}"
        for m in "${members[@]}"; do
            if [[ $m == @* ]]; then
                if ! is_group "${m#@}"; then
                    log_err "group '$name' references unknown group '$m'"
                    errs=$((errs + 1))
                fi
            else
                IFS=, read -r -a alts <<<"$m"
                for alt in "${alts[@]}"; do
                    if ! valid_pkg "$alt"; then
                        log_err "group '$name' has invalid package name '$alt'"
                        errs=$((errs + 1))
                    fi
                done
            fi
        done
        # cycles / deeper expansion problems, isolated in a subshell
        if ! out=$( ( reset_plan; expand_group "$name" 0 ) 2>&1 ); then
            printf '%s\n' "$out" >&2
            errs=$((errs + 1))
        fi
    done

    if (( errs )); then
        log_err "lint: $errs problem(s) found"
        exit "$EX_FAIL"
    fi
    printf 'lint: OK (%d groups)\n' "${#GROUP_NAMES[@]}"
    return 0
}

cmd_completion() {
    local words
    words="install add remove rm purge check status search list ls show update lint completion version help"
    words+=" --dry-run --yes --quiet --no-update --force-update --minimal --no-start --purge --autoremove --force --no-color --help --version"
    words+=" ${GROUP_NAMES[*]}"
    printf '_linux_sh_complete() {\n'
    # shellcheck disable=SC2016  # emitted verbatim
    printf '    local cur=${COMP_WORDS[COMP_CWORD]}\n'
    # shellcheck disable=SC2016
    printf '    mapfile -t COMPREPLY < <(compgen -W "%s" -- "$cur")\n' "$words"
    printf '}\n'
    printf 'complete -F _linux_sh_complete %s ./%s\n' "$PROG" "$PROG"
    return 0
}

cmd_version() {
    printf '%s %s\n' "$PROG" "$SCRIPT_VERSION"
    return 0
}

cmd_help() {
    local name profiles="" cats
    for name in "${SORTED_NAMES[@]}"; do
        if [[ ${GROUP_CAT[$name]} == profile ]]; then
            profiles+="$name "
        fi
    done
    cats=$(for name in "${SORTED_NAMES[@]}"; do printf '%s\n' "${GROUP_CAT[$name]}"; done | sort -u | tr '\n' ' ')

    cat <<EOF

Linux Bootstrap v${SCRIPT_VERSION}  (Debian/Ubuntu, apt-get only)

Usage
  $PROG [options] <command> [names...]
  $PROG [options] <name>...            same as: install <name>...
  $PROG [options] --<name>...          same as: install <name>...

A <name> is a registry group (an alias such as 'git', or a profile such as
'developer'). Plain apt package names are accepted too.

Commands
  install <names...>    Install groups/packages in one apt transaction
  remove  <names...>    Remove (checks what apt would remove; --purge, --autoremove)
  check   [names...]    Show installed/missing (all aliases if none); exit 3 if any missing
  search  <terms...>    Search registry, installed packages and the apt repository
  list    [category]    List groups ('profiles' for profiles only)
  show    <names...>    Members and resolved packages of a group
  update                Run apt-get update
  lint                  Validate the built-in registry
  completion            Print a bash completion script: source <($PROG completion)
  version | help

Options
  -n, --dry-run         Simulate with apt, change nothing (no root needed)
  -y, --yes             Do not ask for confirmation
  -q, --quiet           Only warnings, errors and results
      --no-update       Never run apt-get update
      --force-update    Run apt-get update even if lists look fresh
      --minimal         Install without recommended packages
      --no-start        Do not start services during install
      --purge           remove: also delete configuration files
      --autoremove      remove: also remove now-unused dependencies
      --force           remove: allow removing more than was requested
      --no-color        Disable colors (also honors NO_COLOR)
      --                End of options

Profiles
  ${profiles% }
Categories
  ${cats% }

Examples
  sudo $PROG --git --vim
  sudo $PROG install git vim jq
  sudo $PROG --developer --database
  $PROG --dry-run developer
  $PROG check developer
  $PROG --search redis
  sudo $PROG remove --purge nginx
  $PROG show developer

Environment
  LINUX_SH_UPDATE_TTL   seconds before package lists count as stale (default 86400)

EOF
}

# =========================================================
# Argument parsing
# =========================================================

set_command() {
    local new=$1
    if [[ $new == purge ]]; then
        new=remove
        PURGE=1
    fi
    if [[ -n $COMMAND && $COMMAND != "$new" ]]; then
        die_usage "conflicting actions: '$COMMAND' and '$new' (run them as separate commands)"
    fi
    COMMAND=$new
    return 0
}

add_target() {
    local t=${1,,}
    if [[ -z $COMMAND ]]; then
        COMMAND=install
    fi
    TARGETS+=("$t")
    return 0
}

parse_args() {
    local arg name endopts=0 CANON=""

    while (( $# )); do
        arg=$1
        shift
        if (( endopts )); then
            add_target "$arg"
            continue
        fi
        case $arg in
            --)                      endopts=1 ;;
            -h|--help)               set_command help ;;
            -V|--version)            set_command version ;;
            -n|--dry-run)            DRY_RUN=1 ;;
            -y|--yes)                ASSUME_YES=1 ;;
            -q|--quiet)              QUIET=1 ;;
            --no-update)             NO_UPDATE=1 ;;
            --force-update)          FORCE_UPDATE=1 ;;
            --minimal|--no-recommends) NO_RECOMMENDS=1 ;;
            --no-start)              NO_START=1 ;;
            --purge)                 set_command purge ;;
            --autoremove)            AUTOREMOVE=1 ;;
            --force)                 FORCE=1 ;;
            --no-color)              disable_colors ;;
            --*)
                name=${arg#--}
                name=${name,,}
                if canon_command "$name"; then
                    set_command "$CANON"
                elif is_group "$name"; then
                    add_target "$name"
                else
                    die_usage "unknown option: $(quote "$arg")"
                fi
                ;;
            -?*)
                die_usage "unknown option: $(quote "$arg")"
                ;;
            *)
                name=${arg,,}
                if [[ -z $COMMAND && ${#TARGETS[@]} -eq 0 ]] && canon_command "$name"; then
                    set_command "$CANON"
                else
                    add_target "$arg"
                fi
                ;;
        esac
    done
    return 0
}

validate_options() {
    case $COMMAND in
        help|version|update|lint|completion)
            if (( ${#TARGETS[@]} )); then
                die_usage "$COMMAND takes no arguments"
            fi
            ;;
    esac
    if [[ $COMMAND != remove ]] && (( AUTOREMOVE || FORCE )); then
        die_usage "--autoremove and --force only apply to remove"
    fi
    return 0
}

# =========================================================
# Main
# =========================================================

main() {
    setup_colors
    trap 'on_err "$?" "$LINENO" "$BASH_COMMAND"' ERR
    trap 'on_signal INT 130' INT
    trap 'on_signal TERM 143' TERM
    trap cleanup EXIT

    load_registry

    if (( $# == 0 )); then
        cmd_help
        exit 0
    fi

    parse_args "$@"
    if [[ -z $COMMAND ]]; then
        die_usage "no command given"
    fi
    validate_options

    if [[ $COMMAND != lint ]] && (( ${#REG_ERRORS[@]} )); then
        die "the built-in registry is malformed (${#REG_ERRORS[@]} problem(s)); run: $PROG lint"
    fi

    # Commands never run inside "||" lists, so "set -e" stays active in them.
    "cmd_$COMMAND"
    exit "$EXIT_CODE"
}

main "$@"
