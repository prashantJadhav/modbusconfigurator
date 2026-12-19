#!/usr/bin/env bash
# =============================================================================
#  Edge Gateway - one-shot setup / update / deploy   (colour checklist + progress bar)
#
#    sudo ./setup.sh                     normal run: install what is missing, update if a new version exists
#    sudo ./setup.sh --check             dry run - report what WOULD be done, change nothing
#    sudo ./setup.sh --force-download    skip the version check, always download from git and deploy
#    sudo ./setup.sh --restart           restart services even if nothing changed
#    sudo ./setup.sh --prereqs-only      only run the system check (OS, Python, tools) and stop
#    sudo ./setup.sh --skip-os-check     run on an OS that is not on the allowed list (at your own risk)
#
#  Steps (dependency-ordered):
#    1 System check (OS, Python, tools - installs Python 3 if missing/too old)
#    2 Deployment folders      5 PostgreSQL database
#    3 Version check           6 Schema + seed (tracked by checksum)
#    4 Download & deploy code  7 Services (systemd)         8 Restart & verify (auto-rollback of code)
#
#  Settings: command line > environment > /etc/edge-gateway/deploy.conf (see deploy.conf.example)
#    GIT_URL  GIT_BRANCH(main)  GIT_SUBDIR  GIT_TOKEN   APP_DIR  CONF_DIR  BACKUP_DIR  LOG_DIR
#    ALLOWED_OS (default "ubuntu>=20.04 debian>=11 raspbian>=11 rhel>=8 rocky>=8 almalinux>=8")
#    MIN_PYTHON (default 3.9)   PY_INSTALL_VERSIONS (default "3.13 3.12 3.11 3.10 3.9")
#  Without GIT_URL the files next to this script are used as the "release" (local mode).
# =============================================================================
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
[ "$(id -u)" -eq 0 ] || exec sudo -E bash "$0" "$@"

# ----------------------------------------------------------------------------- settings
CONF_DIR="${CONF_DIR:-/etc/edge-gateway}"
#[ -f "$CONF_DIR/deploy.conf" ] && . "$CONF_DIR/deploy.conf"
[ -f "./deploy.conf" ] && . "./deploy.conf"
APP_DIR="${APP_DIR:-/opt/edge-gateway}"
REPO_DIR="${REPO_DIR:-/opt/edge-gateway-src}"
BACKUP_DIR="${BACKUP_DIR:-/var/backups/edge-gateway}"
LOG_DIR="${LOG_DIR:-/var/log/edge-gateway}"
GIT_URL="${GIT_URL:-}"; GIT_BRANCH="${GIT_BRANCH:-main}"; GIT_SUBDIR="${GIT_SUBDIR:-}"; GIT_TOKEN="${GIT_TOKEN:-}"
SERVICES=(edge-gateway-ui edge-gateway)
MIN_PYTHON="${MIN_PYTHON:-3.9}"; PY_INSTALL_VERSIONS="${PY_INSTALL_VERSIONS:-3.13 3.12 3.11 3.10 3.9}"
PY_CANDIDATES="${PY_CANDIDATES:-python3 python3.13 python3.12 python3.11 python3.10 python3.9}"
ALLOWED_OS="${ALLOWED_OS:-ubuntu>=20.04 debian>=11 raspbian>=11 rhel>=8 rocky>=8 almalinux>=8}"
ALLOW_ANY_OS="${ALLOW_ANY_OS:-0}"; OS_RELEASE_FILE="${OS_RELEASE_FILE:-/etc/os-release}"
FORCE=0; DRY=0; FORCE_RESTART=0; PLAIN=0; NO_SEED=${NO_SEED:-0}; PREREQS_ONLY=0

usage() { awk '/^# =+$/ {c++; if (c == 2) exit; next} c == 1' "$0" | sed 's/^# \{0,1\}//'; exit "${1:-0}"; }
while [ $# -gt 0 ]; do case "$1" in
    -f|--force-download|--skip-version-check) FORCE=1;;
    --check|--dry-run) DRY=1;;
    --restart) FORCE_RESTART=1;;
    --plain) PLAIN=1;;
    --no-seed) NO_SEED=1;;
    --skip-os-check) ALLOW_ANY_OS=1;;
    --prereqs-only) PREREQS_ONLY=1;;
    -r|--repo) GIT_URL="$2"; shift;;
    -b|--branch) GIT_BRANCH="$2"; shift;;
    -h|--help) usage 0;;
    *) echo "Unknown option: $1" >&2; usage 1;; esac; shift; done

mkdir -p "$LOG_DIR" 2>/dev/null; LOG="$LOG_DIR/setup.log"
exec 9>/var/lock/edge-gateway-setup.lock; flock -n 9 || { echo "Another setup is already running." >&2; exit 1; }
RES="$(mktemp)"; trap '[ "$PLAIN" = 1 ] || printf "\033[?25h"; rm -f "$RES"' EXIT

# ----------------------------------------------------------------------------- look & feel
[ -t 1 ] || PLAIN=1
if [ "$PLAIN" = 1 ] || [ -n "${NO_COLOR:-}" ]; then RST= BOLD= DIM= RED= GRN= YEL= CYN= BLU=
else RST=$'\033[0m' BOLD=$'\033[1m' DIM=$'\033[2m' RED=$'\033[31m' GRN=$'\033[32m' YEL=$'\033[33m' CYN=$'\033[36m' BLU=$'\033[34m'; fi
if [[ "${LC_ALL:-${LANG:-}}" == *UTF-8* || "${LC_ALL:-${LANG:-}}" == *utf8* ]]; then
    I_PEND="○" I_OK="✔" I_SKIP="➜" I_FAIL="✘" FULL="█" EMPTY="░"; SPIN_FR=(⠋ ⠙ ⠹ ⠸ ⠼ ⠴ ⠦ ⠧ ⠇ ⠏)
else I_PEND="o" I_OK="v" I_SKIP=">" I_FAIL="x" FULL="#" EMPTY="-"; SPIN_FR=('|' '/' '-' '\'); fi

#STEPS=("System check (OS, Python)" "Deployment folders" "Version check" "Download & deploy code" "PostgreSQL database" "Schema & seed data" "Services (systemd)" "Restart & verify")
STEPS=("Deployment folders" "Version check" "Download & deploy code" "PostgreSQL database" "Schema & seed data" "Services (systemd)" )
N=${#STEPS[@]}; STATE=(); DETAIL=(); for ((i = 0; i < N; i++)); do STATE[i]=pending; DETAIL[i]=""; done
DRAWN=0; SPIN=0; MODE="install / update"; ((DRY)) && MODE="dry run - nothing is changed"

draw() {
    local cols i icon d done=0 pct filled bar buf="" n=0 line
    cols=$(tput cols 2>/dev/null || echo 80); ((cols > 110)) && cols=110
    add() { buf+="$1"$'\n'; n=$((n + 1)); }
    add "${BOLD}${CYN}Edge Gateway${RST}${BOLD} - setup & deployment${RST}  ${DIM}($MODE)${RST}"
    add ""
    for ((i = 0; i < N; i++)); do
        case "${STATE[i]}" in
            pending) icon="${DIM}${I_PEND}${RST}";;
            running) icon="${YEL}${SPIN_FR[SPIN % ${#SPIN_FR[@]}]}${RST}";;
            done)    icon="${GRN}${I_OK}${RST}"; done=$((done + 1));;
            present) icon="${CYN}${I_OK}${RST}"; done=$((done + 1));;
            warn)    icon="${YEL}!${RST}"; done=$((done + 1));;
            skipped) icon="${BLU}${I_SKIP}${RST}"; done=$((done + 1));;
            failed)  icon="${RED}${I_FAIL}${RST}";;
        esac
        d="${DETAIL[i]}"; d="${d:0:$((cols - 38))}"
        local col=""; case "${STATE[i]}" in running) col=$YEL;; failed) col=$RED;; pending) col=$DIM;; esac
        add " $icon  $(printf '%d. %s' $((i + 1)) "${col}$(printf '%-24s' "${STEPS[i]}")${RST}") ${DIM}${d}${RST}"
    done
    add ""
    pct=$((done * 100 / N)); filled=$((done * 36 / N)); bar=""
    for ((i = 0; i < 36; i++)); do ((i < filled)) && bar+="$FULL" || bar+="$EMPTY"; done
    add " ${GRN}${bar:0:$filled}${RST}${DIM}${bar:$filled}${RST} ${BOLD}${pct}%${RST}  ${DIM}(${done}/${N} steps)${RST}"
    ((DRAWN > 0)) && printf '\033[%dA' "$DRAWN"
    printf '\033[J%s' "$buf"; DRAWN=$n
}

# ----------------------------------------------------------------------------- step runner
# A step function runs in a background subshell (output -> log) so the spinner can animate.
# It reports back through `out KEY VALUE` lines in $RES, which the parent then sources.
out() { printf '%s=%q\n' "$1" "$2" >> "$RES"; }
FAILED=0
run_step() {
    local i=$1 fn=$2 pid rc last
    STATE[i]=running; DETAIL[i]=""; : > "$RES"; unset STEP_DETAIL STEP_OUTCOME
    { echo; echo "===== $(date '+%F %T')  step $((i + 1)): ${STEPS[i]}"; } >> "$LOG"
    ( set -uo pipefail; "$fn" ) >> "$LOG" 2>&1 &
    pid=$!
    if [ "$PLAIN" = 1 ]; then wait $pid; rc=$?
    else
        while kill -0 $pid 2>/dev/null; do
            SPIN=$((SPIN + 1)); last=$(tail -n 1 "$LOG" 2>/dev/null | tr -d '\000-\037' | cut -c1-80)
            DETAIL[i]="$last"; draw; sleep 0.1
        done; wait $pid; rc=$?
    fi
    . "$RES"
    DETAIL[i]="${STEP_DETAIL:-}"
    if [ $rc -ne 0 ]; then STATE[i]=failed; FAILED=1; DETAIL[i]="${STEP_DETAIL:-failed}  (see $LOG)"
    else STATE[i]="${STEP_OUTCOME:-done}"; fi
    if [ "$PLAIN" = 1 ]; then printf '[%-7s] %s - %s\n' "${STATE[i]}" "${STEPS[i]}" "${DETAIL[i]}"; else draw; fi
    return $rc
}

# ----------------------------------------------------------------------------- helpers
git_cmd() {
    export GIT_TERMINAL_PROMPT=0
    if [ -n "$GIT_TOKEN" ]; then git -c "http.extraHeader=Authorization: Basic $(printf 'x-access-token:%s' "$GIT_TOKEN" | base64 -w0)" "$@"
    else git "$@"; fi
}
short() { local v="${1:-none}"; echo "${v:0:12}"; }
local_hash() { (cd "$1" && find gateway.py ui requirements.txt schema.sql schema_v2.sql seed.sql -type f ! -path '*/__pycache__/*' 2>/dev/null | sort | xargs sha256sum | sha256sum | cut -c1-40); }
marker() { sed -n "s/^$1=//p" "$APP_DIR/.deployed_version" 2>/dev/null | head -1; }
project_dir() { if [ -n "$GIT_URL" ] && [ -d "$REPO_DIR/.git" ]; then echo "$REPO_DIR${GIT_SUBDIR:+/$GIT_SUBDIR}"; else echo "$HERE"; fi; }
load_env() { set -a; . "$CONF_DIR/gateway.env"; set +a; }
pg() { PGOPTIONS="-c client_min_messages=warning" PGPASSWORD="$GW_DB_PASSWORD" psql -h "${GW_DB_HOST:-127.0.0.1}" -p "${GW_DB_PORT:-5432}" -U "$GW_DB_USER" -d "$GW_DB_NAME" -v ON_ERROR_STOP=1 -qtA "$@"; }
http_ok() { "${PYTHON_BIN:-python3}" -c 'import sys,urllib.request; urllib.request.urlopen(sys.argv[1], timeout=2)' "$1" >/dev/null 2>&1; }
ver_ge() { [ "$(printf '%s\n%s\n' "$2" "$1" | sort -V | head -1)" = "$2" ]; }          # $1 >= $2 (dotted versions)
py_version() { "$1" -c 'import sys; print("%d.%d.%d" % sys.version_info[:3])' 2>/dev/null; }
find_python() {                                                  # -> "path version" of the first interpreter >= MIN_PYTHON
    local c p v v2
    for c in ${PYTHON_BIN:-} $PY_CANDIDATES $(for v2 in $PY_INSTALL_VERSIONS; do echo "python$v2"; done); do
        p=$(command -v "$c") || continue; v=$(py_version "$p") || continue
        [ -n "$v" ] && ver_ge "$v" "$MIN_PYTHON" && { echo "$p $v"; return 0; }
    done; return 1
}
pkg_mgr() { if command -v apt-get >/dev/null; then echo apt; elif command -v dnf >/dev/null; then echo dnf; elif command -v yum >/dev/null; then echo yum; fi; }
pkg_install() {
    case "$(pkg_mgr)" in
        apt) [ -n "${APT_UPDATED:-}" ] || { apt-get update -y && APT_UPDATED=1; }; DEBIAN_FRONTEND=noninteractive apt-get install -y "$@";;
        dnf) dnf install -y "$@";; yum) yum install -y "$@";; *) return 1;;
    esac
}
need_restart() { [ "${CODE_CHANGED:-0}" = 1 ] || [ "${DB_CHANGED:-0}" = 1 ] || [ "${SCHEMA_CHANGED:-0}" = 1 ] || [ "$FORCE_RESTART" = 1 ]; }

# ----------------------------------------------------------------------------- steps
step_system() {
    local ID="" VERSION_ID="" ID_LIKE="" PRETTY_NAME="" spec id min like match=0 tooold="" warn=() installed=()
    local arch mem free d pm py pyv base t missing=() pyinfo
    # ---- operating system
    [ "$(uname -s)" = Linux ] || { out STEP_DETAIL "unsupported kernel: $(uname -s) (Linux required)"; return 1; }
    [ -r "$OS_RELEASE_FILE" ] && . "$OS_RELEASE_FILE"
    for spec in $ALLOWED_OS; do
        id="${spec%%>=*}"; min="${spec#*>=}"
        [ "$ID" = "$id" ] || continue
        if ver_ge "${VERSION_ID:-0}" "$min"; then match=1; else tooold="$spec"; fi
    done
    if [ $match = 0 ] && [ -z "$tooold" ]; then                  # derivatives (Mint, Armbian, vendor images ...)
        for like in ${ID_LIKE:-}; do for spec in $ALLOWED_OS; do
            [ $match = 0 ] && [ "$like" = "${spec%%>=*}" ] && { match=1; warn+=("${PRETTY_NAME:-$ID} is a $like derivative (untested)"); }
        done; done
    fi
    if [ $match = 0 ]; then
        if [ "$ALLOW_ANY_OS" != 1 ]; then
            if [ -n "$tooold" ]; then out STEP_DETAIL "${PRETTY_NAME:-$ID $VERSION_ID} is too old (need $tooold)"
            else out STEP_DETAIL "OS '${ID:-unknown}' is not supported (allowed: $ALLOWED_OS)"; fi
            echo "Override with --skip-os-check or ALLOW_ANY_OS=1 in deploy.conf, at your own risk."; return 1
        fi
        warn+=("OS check skipped (${PRETTY_NAME:-${ID:-unknown}})")
    fi
    pm=$(pkg_mgr)
    if [ -z "$pm" ]; then warn+=("no package manager (apt/dnf/yum): missing software cannot be auto-installed")
    elif [ "$pm" != apt ]; then warn+=("$pm based install is untested"); fi
    # ---- hardware / platform
    arch=$(uname -m); case "$arch" in x86_64|aarch64|arm64|armv7l|armv8l) ;; *) warn+=("architecture $arch is untested");; esac
    [ "$arch" = armv7l ] && warn+=("32-bit ARM: psycopg2-binary may need build tools (gcc, libpq-dev)")
    if ! command -v systemctl >/dev/null || { [ ! -d /run/systemd/system ] && [ "${ALLOW_NO_SYSTEMD:-0}" != 1 ]; }; then
        out STEP_DETAIL "systemd is not running - the services cannot be managed"; return 1
    fi
    d="$APP_DIR"; while [ ! -d "$d" ] && [ "$d" != / ]; do d=$(dirname "$d"); done
    free=$(df -Pm "$d" 2>/dev/null | awk 'NR==2 {print $4}'); free=${free:-99999}
    [ "$free" -lt 300 ] && { out STEP_DETAIL "only ${free} MB free on $d (need 300+)"; return 1; }
    [ "$free" -lt 1000 ] && warn+=("low disk space: ${free} MB free")
    mem=$(awk '/MemTotal/ {print int($2/1024)}' /proc/meminfo 2>/dev/null); mem=${mem:-99999}
    [ "$mem" -lt 512 ] && warn+=("only ${mem} MB RAM - PostgreSQL will be tight (consider SQLite)")
    for t in tar sha256sum base64 awk flock runuser; do command -v "$t" >/dev/null || missing+=("$t"); done
    [ ${#missing[@]} -gt 0 ] && { out STEP_DETAIL "required tools missing: ${missing[*]} (install util-linux / coreutils)"; return 1; }

    # ---- Python 3
    pyinfo=$(find_python) || pyinfo=""
    if [ -z "$pyinfo" ]; then
        echo "Python >= $MIN_PYTHON not found"
        if ((DRY)); then out PYTHON_BIN python3; out STEP_DETAIL "would install Python 3 (>= $MIN_PYTHON) - none found"; return 0; fi
        [ -n "$pm" ] || { out STEP_DETAIL "Python >= $MIN_PYTHON missing and no package manager to install it"; return 1; }
        case "$pm" in apt) pkg_install python3 python3-venv python3-pip;; *) pkg_install python3 python3-pip;; esac || true
        pyinfo=$(find_python) || pyinfo=""
        if [ -z "$pyinfo" ]; then                                # distro default is older than MIN_PYTHON: try a versioned package
            for v in $PY_INSTALL_VERSIONS; do
                ver_ge "$v" "$MIN_PYTHON" || continue
                if [ "$pm" = apt ]; then pkg_install "python$v" "python$v-venv" || continue; else pkg_install "python$v" || continue; fi
                pyinfo=$(find_python) && break
            done
        fi
        [ -n "$pyinfo" ] || { out STEP_DETAIL "could not install Python >= $MIN_PYTHON from the OS repositories (add a PPA / build it, or lower MIN_PYTHON)"; return 1; }
        installed+=("python ${pyinfo#* }")
    fi
    py="${pyinfo% *}"; pyv="${pyinfo#* }"
    if ! "$py" -c 'import venv, ensurepip' 2>/dev/null; then       # Debian/Ubuntu ship venv separately
        base=$(basename "$(readlink -f "$py")")
        if ((DRY)); then warn+=("would install ${base}-venv")
        elif pkg_install "$base-venv" || pkg_install python3-venv; then installed+=("$base-venv")
        else out STEP_DETAIL "Python venv support missing and could not be installed ($base-venv)"; return 1; fi
        "$py" -c 'import venv, ensurepip' 2>/dev/null || ((DRY)) || { out STEP_DETAIL "venv/ensurepip still unavailable for $py"; return 1; }
    fi
    out PYTHON_BIN "$py"; out PY_VER "$pyv"
    # ---- git (only when updates come from a repository)
    if [ -n "$GIT_URL" ] && ! command -v git >/dev/null; then
        if ((DRY)); then warn+=("would install git"); else pkg_install git || { out STEP_DETAIL "git is required for GIT_URL but could not be installed"; return 1; }; installed+=(git); fi
    fi

    local info="${PRETTY_NAME:-$ID $VERSION_ID} | $arch | Python $pyv | systemd | $((free / 1024)) GB free"
    [ ${#warn[@]} -gt 0 ] && out SYS_WARN "$(IFS='|'; echo "${warn[*]}" | sed 's/|/ ; /g')"
    if [ ${#installed[@]} -gt 0 ]; then out STEP_OUTCOME done; out STEP_DETAIL "installed: ${installed[*]} | $info"
    elif [ ${#warn[@]} -gt 0 ]; then out STEP_OUTCOME warn; out STEP_DETAIL "$info | WARN: ${warn[0]}"
    else out STEP_OUTCOME present; out STEP_DETAIL "$info"; fi
}

step_folders() {
    local created=() d
    for d in "$APP_DIR" "$APP_DIR/ui" "$CONF_DIR" "$BACKUP_DIR" "$LOG_DIR" "$(dirname "$REPO_DIR")"; do
        [ -d "$d" ] && continue
        if ((DRY)); then created+=("$d"); else mkdir -p "$d" && created+=("$d"); fi
    done
    chmod 750 "$CONF_DIR" 2>/dev/null
    if [ ${#created[@]} -eq 0 ]; then out STEP_OUTCOME present; out STEP_DETAIL "all folders present ($APP_DIR, $CONF_DIR ...)"
    else out STEP_DETAIL "$( ((DRY)) && echo 'would create' || echo 'created'): ${created[*]}"; fi
}

step_version() {
    local deployed remote new
    deployed=$(marker version)
    out SRC_DIR "$(project_dir)"
    if ((FORCE)); then
        out NEED_DEPLOY 1; out STEP_OUTCOME skipped; out STEP_DETAIL "version check skipped (--force-download)"; return 0
    fi
    if [ -n "$GIT_URL" ]; then
        remote=$(git_cmd ls-remote "$GIT_URL" "refs/heads/$GIT_BRANCH" 2>&1 | cut -f1 | head -1)
        if ! [[ "$remote" =~ ^[0-9a-f]{40}$ ]]; then
            out STEP_DETAIL "cannot read $GIT_URL (branch $GIT_BRANCH): ${remote:0:60}"; return 1
        fi
        new="$remote"
    else new="local-$(local_hash "$HERE")"; fi
    out NEW_VERSION "$new"
    if [ "$deployed" = "$new" ]; then out NEED_DEPLOY 0; out STEP_OUTCOME present; out STEP_DETAIL "up to date ($(short "$deployed"))"
    else out NEED_DEPLOY 1; out STEP_DETAIL "new version $(short "$new")  (deployed: $(short "$deployed"))"; fi
}

step_deploy() {
    local src ver reqhash ts
    if [ "${NEED_DEPLOY:-0}" != 1 ]; then out STEP_OUTCOME skipped; out STEP_DETAIL "nothing to deploy"; return 0; fi
    if ((DRY)); then out CODE_CHANGED 1; out STEP_DETAIL "would $([ -n "$GIT_URL" ] && echo "download from git ($GIT_BRANCH) and ")deploy to $APP_DIR"; return 0; fi

    if [ -n "$GIT_URL" ]; then                                   # ---- download
        if [ -d "$REPO_DIR/.git" ]; then
            git_cmd -C "$REPO_DIR" remote set-url origin "$GIT_URL"
            git_cmd -C "$REPO_DIR" fetch --depth 1 origin "$GIT_BRANCH"
            git_cmd -C "$REPO_DIR" reset --hard FETCH_HEAD
        else
            rm -rf "$REPO_DIR"; git_cmd clone --depth 1 -b "$GIT_BRANCH" "$GIT_URL" "$REPO_DIR"
        fi
        ver=$(git -C "$REPO_DIR" rev-parse HEAD); src="$REPO_DIR${GIT_SUBDIR:+/$GIT_SUBDIR}"
    else src="$HERE"; ver="local-$(local_hash "$HERE")"; fi
    echo "checkig src = ${src} for git ${GIT_URL}"	
    for f in gateway.py requirements.txt app.py schema.sql schema_v2.sql setup_db.sh install_services.sh; do
        [ -e "$src/$f" ] || { out STEP_DETAIL "downloaded release is missing $f (check GIT_SUBDIR)"; return 1; }
    done
    out SRC_DIR "$src"; out NEW_VERSION "$ver"

    if [ -f "$APP_DIR/gateway.py" ]; then                        # ---- backup current code
        ts=$(date +%Y%m%d-%H%M%S); out BACKUP_FILE "$BACKUP_DIR/code-$ts.tgz"
        tar czf "$BACKUP_DIR/code-$ts.tgz" -C "$APP_DIR" gateway.py ui requirements.txt .deployed_version 2>/dev/null
        ls -1t "$BACKUP_DIR"/code-*.tgz 2>/dev/null | tail -n +6 | xargs -r rm -f      # keep last 5
    fi
    reqhash=$(sha256sum "$src/requirements.txt" | cut -c1-16)    # ---- copy
    mkdir -p "$APP_DIR"; rm -rf "$APP_DIR/ui"
    cp -a "$src/ui" "$APP_DIR/ui"; cp -a "$src/gateway.py" "$src/requirements.txt" "$APP_DIR/"
    find "$APP_DIR" -name __pycache__ -prune -exec rm -rf {} + 2>/dev/null
    if [ -x "$APP_DIR/venv/bin/pip" ] && [ "$(marker reqhash)" != "$reqhash" ]; then
        "$APP_DIR/venv/bin/pip" install -q -r "$APP_DIR/requirements.txt"
    fi
    id gateway >/dev/null 2>&1 && chown -R gateway:gateway "$APP_DIR"
    printf 'version=%s\nreqhash=%s\ndate=%s\nsource=%s\n' "$ver" "$reqhash" "$(date -Is)" "${GIT_URL:-local}" > "$APP_DIR/.deployed_version"
    out CODE_CHANGED 1; out STEP_OUTCOME done; out STEP_DETAIL "deployed $(short "$ver") to $APP_DIR"
}

step_database() {
    local src="${SRC_DIR:-$HERE}" ver i
    db_ok() { command -v psql >/dev/null && [ -f "$CONF_DIR/gateway.env" ] && (load_env; pg -c 'select 1' >/dev/null 2>&1); }
    if db_ok; then
        ver=$(load_env; pg -c 'show server_version' | cut -d' ' -f1)
        out STEP_OUTCOME present; out STEP_DETAIL "PostgreSQL $ver running, database reachable"; return 0
    fi
    # Installed and configured but not running? Start the service - never touch the credentials for that.
    if command -v psql >/dev/null && [ -f "$CONF_DIR/gateway.env" ]; then
        if ((DRY)); then out STEP_DETAIL "PostgreSQL not reachable - would try starting the service first"; return 0; fi
        systemctl start postgresql 2>/dev/null || service postgresql start 2>/dev/null || true
        for i in $(seq 1 20); do db_ok && break; sleep 1; done
        if db_ok; then out DB_CHANGED 1; out STEP_OUTCOME done; out STEP_DETAIL "PostgreSQL was not running - service started"; return 0; fi
        echo "PostgreSQL still unreachable after starting the service - falling back to setup_db.sh"
    fi
    if ((DRY)); then out DB_CHANGED 1; out STEP_DETAIL "would install/configure PostgreSQL via setup_db.sh"; return 0; fi
    SKIP_SCHEMA=1 bash "$src/setup_db.sh"                         # schema is handled (and tracked) by the next step
    db_ok || { out STEP_DETAIL "database still unreachable after setup_db.sh"; return 1; }
    out DB_CHANGED 1; out STEP_DETAIL "PostgreSQL installed and database created"
}

step_schema() {
    local src="${SRC_DIR:-$HERE}" f sum rec applied=() current=() devs
    [ -f "$CONF_DIR/gateway.env" ] || { out STEP_OUTCOME skipped; out STEP_DETAIL "database not set up yet (dry run)"; return 0; }
    load_env
    if ! pg -c 'select 1' >/dev/null 2>&1; then out STEP_OUTCOME skipped; out STEP_DETAIL "database unreachable (dry run)"; return 0; fi
    ((DRY)) || pg -c "CREATE TABLE IF NOT EXISTS schema_migrations (filename TEXT PRIMARY KEY, sha256 TEXT NOT NULL, applied_at TIMESTAMPTZ NOT NULL DEFAULT now())"
    for f in schema.sql schema_v2.sql seed.sql; do
        sum=$(sha256sum "$src/$f" | cut -d' ' -f1)
        rec=$(pg -c "SELECT sha256 FROM schema_migrations WHERE filename='$f'" 2>/dev/null || true)
        if [ "$f" = seed.sql ]; then
            devs=$(pg -c "SELECT count(*) FROM modbus_devices" 2>/dev/null || echo 1)
            # sample data only on a pristine DB - never resurrect devices an operator deleted
            if [ "$NO_SEED" = 1 ] || [ -n "$rec" ] || [ "${devs:-1}" != 0 ]; then current+=("$f"); continue; fi
        elif [ "$rec" = "$sum" ]; then current+=("$f"); continue; fi
        if ((DRY)); then applied+=("$f?"); continue; fi
        echo "applying $f"; pg -f "$src/$f"
        pg -c "INSERT INTO schema_migrations(filename, sha256) VALUES ('$f','$sum') ON CONFLICT (filename) DO UPDATE SET sha256=EXCLUDED.sha256, applied_at=now()"
        applied+=("$f")
    done
    if [ ${#applied[@]} -eq 0 ]; then out STEP_OUTCOME present; out STEP_DETAIL "up to date: ${current[*]}"
    else ((DRY)) || out SCHEMA_CHANGED 1; out STEP_DETAIL "$( ((DRY)) && echo 'would apply' || echo 'applied'): ${applied[*]}  |  current: ${current[*]:-none}"; fi
}

step_services() {
    local src="${SRC_DIR:-$HERE}" u missing=()
    for u in "${SERVICES[@]}"; do [ -f "/etc/systemd/system/$u.service" ] || missing+=("$u"); done
    [ -x "$APP_DIR/venv/bin/python" ] || missing+=("venv")
    if [ ${#missing[@]} -eq 0 ]; then
        out STEP_OUTCOME present; out STEP_DETAIL "services are already installed: ${SERVICES[*]}"; return 0
    fi
    if ((DRY)); then out STEP_DETAIL "would run install_services.sh (missing: ${missing[*]})"; return 0; fi
    PYTHON_BIN="${PYTHON_BIN:-python3}" bash "$src/install_services.sh"
    for u in "${SERVICES[@]}"; do [ -f "/etc/systemd/system/$u.service" ] || { out STEP_DETAIL "$u.service not installed"; return 1; }; done
    out SERVICES_INSTALLED 1; out STEP_DETAIL "installed and started: ${SERVICES[*]}"
}

step_restart() {
    local u port i ok=0 gw=0
    if ((DRY)); then out STEP_DETAIL "$(need_restart && echo 'would restart services' || echo 'no restart needed')"; [ "$FORCE_RESTART" = 0 ] && ! need_restart && out STEP_OUTCOME skipped; return 0; fi
    if ! need_restart; then
        if [ "${SERVICES_INSTALLED:-0}" = 1 ]; then out STEP_DETAIL "services were just started - verifying only"
        else
            healed=()                                              # nothing changed: make sure the services are running
            for u in "${SERVICES[@]}"; do systemctl is-active --quiet "$u" || { systemctl start "$u"; healed+=("$u"); }; done
            if [ ${#healed[@]} -gt 0 ]; then out STEP_DETAIL "no restart needed; started stopped service(s): ${healed[*]}"
            else out STEP_OUTCOME skipped; out STEP_DETAIL "nothing changed - services running (use --restart to force)"; fi
        fi
    else
        systemctl daemon-reload
        for u in "${SERVICES[@]}"; do systemctl restart "$u" || true; done
    fi
    port=$(sed -n 's/^UI_PORT=//p' "$CONF_DIR/gateway.env" 2>/dev/null | head -1); port="${port:-8088}"
    for i in $(seq 1 25); do http_ok "http://127.0.0.1:$port/login" && { ok=1; break; }; sleep 1; done
    sleep 3; systemctl is-active --quiet edge-gateway && gw=1
    if [ $ok = 1 ] && [ $gw = 1 ]; then
        out STEP_OUTCOME done; out STEP_DETAIL "UI answers on :$port, gateway active"; return 0
    fi
    if [ -n "${BACKUP_FILE:-}" ] && [ -f "$BACKUP_FILE" ]; then       # ---- roll the CODE back (DB changes are additive)
        echo "health check failed - restoring $BACKUP_FILE"
        rm -rf "$APP_DIR/ui"; tar xzf "$BACKUP_FILE" -C "$APP_DIR"
        id gateway >/dev/null 2>&1 && chown -R gateway:gateway "$APP_DIR"
        for u in "${SERVICES[@]}"; do systemctl restart "$u" || true; done
        out STEP_DETAIL "FAILED health check - previous code restored from backup"
    else out STEP_DETAIL "FAILED health check (ui=$ok gateway=$gw) - see journalctl -u edge-gateway-ui -u edge-gateway"; fi
    return 1
}

# ----------------------------------------------------------------------------- main
#FUNCS=(step_system step_folders step_version step_deploy step_database step_schema step_services step_restart)
FUNCS=(step_folders step_version step_deploy step_database step_schema step_services )
[ "$PLAIN" = 1 ] || { printf '\033[?25l'; draw; }
[ "$PLAIN" = 1 ] && echo "Edge Gateway setup ($MODE)"
for ((i = 0; i < N; i++)); do
    run_step "$i" "${FUNCS[i]}" || break
    ((PREREQS_ONLY)) && [ "$i" = 0 ] && break
done
[ "$PLAIN" = 1 ] || printf '\033[?25h'
echo
if [ "$FAILED" = 1 ]; then
    echo "${RED}${BOLD}Setup stopped - last log lines:${RST}"; tail -n 15 "$LOG" | sed "s/^/  ${DIM}|${RST} /"
    echo; echo "Full log: $LOG"; exit 1
fi
ip=$(hostname -I 2>/dev/null | awk '{print $1}'); port=$(sed -n 's/^UI_PORT=//p' "$CONF_DIR/gateway.env" 2>/dev/null | head -1)
[ -n "${SYS_WARN:-}" ] && echo "${YEL}${BOLD}Warnings:${RST} ${YEL}${SYS_WARN}${RST}"
((PREREQS_ONLY)) && { echo "${GRN}${BOLD}System check complete.${RST} ${DIM}(--prereqs-only: nothing else was run)${RST}"; exit 0; }
echo "${GRN}${BOLD}All done.${RST}  version: $(short "$(marker version)")   UI: http://${ip:-<device-ip>}:${port:-8088}   log: $LOG"
[ -z "$GIT_URL" ] && echo "${DIM}Local mode (no GIT_URL). Set GIT_URL in $CONF_DIR/deploy.conf to enable git updates.${RST}"
exit 0
