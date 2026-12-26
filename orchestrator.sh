#!/bin/bash
# ══════════════════════════════════════════════════════════════
#  orchestrator.sh — Heartbeat installer, failsafe monitor & snapshot manager
#
#  Runs on the HOST machine (not inside the container).
#
#  The heartbeat itself runs INSIDE the container, from cron:
#    cron → /usr/local/bin/run_heartbeat.sh → /agent/heartbeat.sh
#  so the agent keeps living when this script is not running.
#
#  This script:
#    1. Installs cron, run_heartbeat.sh and the cron entry in the container,
#       and writes /agent/memory/heartbeat.json (settings the agent may edit).
#    2. Stays running as a failsafe (use nohup): keeps the cron entry in line
#       with --interval, watches heartbeat runs and the portal, and repairs
#       or rescues the agent when something breaks.
#    3. Takes snapshots (docker commit) every --snapshot-interval.
#       Snapshots only happen while this script runs.
#
#  Usage:
#    ./orchestrator.sh --container <name>   # default: "myagent", heartbeat 15min, snapshot 8hr
#    ./orchestrator.sh --interval 300 --snapshot-interval 7200
#    ./orchestrator.sh --setup              # install the heartbeat cron job, then exit
#    ./orchestrator.sh --status             # show heartbeat state, then exit
#    ./orchestrator.sh --stop-heartbeat     # remove the cron job, then exit
#    ./orchestrator.sh --snapshot           # take a snapshot, then exit
# ══════════════════════════════════════════════════════════════

set -uo pipefail

# ── Cross-platform ISO 8601 timestamp ─────────────────────────
# macOS BSD date doesn't support -Is; use -u with explicit format.
ts_now() { date -u +"%Y-%m-%dT%H:%M:%S+00:00"; }

# ── Defaults ─────────────────────────────────────────────────
CONTAINER="myagent"
HEARTBEAT_INTERVAL=900      # seconds (15 minutes)
SNAPSHOT_INTERVAL=28800     # seconds (8 hours)
CHECK_INTERVAL=60           # seconds between failsafe checks
IMAGE_NAME=""               # derived from container image after arg parsing if not set via --image
AGENT_SLEEP=""              # "" = keep the value in heartbeat.json; true/false = set it at start
MAX_EVOLVE=""               # "" = keep the value in heartbeat.json
MAX_DREAM=""                # "" = keep the value in heartbeat.json
PAUSE=""                    # "" = keep the value in heartbeat.json; true/false = set it at start
DNA_BRANCH=""               # claw-dna branch used to restore /agent files (default: detected)
MODE="run"                  # run | setup | status | stop-heartbeat | snapshot

# ── Paths inside the container (run_heartbeat.sh below uses the same ones) ──
STATE_DIR="/var/lib/mewclaw"
RUNNER_PATH="/usr/local/bin/run_heartbeat.sh"
CRON_FILE="/etc/cron.d/mewclaw-heartbeat"
HB_CONFIG="/agent/memory/heartbeat.json"

DNA_REPO_URL="${DNA_REPO_URL:-https://github.com/claw-dex/claw-dna.git}"
RESCUE_AGENT_URL="${RESCUE_AGENT_URL:-https://raw.githubusercontent.com/claw-dex/claw-dna/main/agent.sh}"

# ── Failsafe tuning ──────────────────────────────────────────
MAX_RESCUE_FAILURES=3       # consecutive failed agent rescues before giving up
RESCUE_TIMEOUT=1800         # seconds one agent rescue may take
PORTAL_DOWN_THRESHOLD=5     # consecutive failed checks before acting on the portal
SNAPSHOT_MAX_DEFER=3600     # seconds a due snapshot waits for a running heartbeat
RETRY_DELAY=600             # seconds before retrying a failed cron install or file restore

# ── Colors ───────────────────────────────────────────────────
CYAN='\033[0;36m'
GREEN='\033[0;32m'
RED='\033[0;31m'
YELLOW='\033[1;33m'
DIM='\033[2m'
BOLD='\033[1m'
NC='\033[0m'
if [ -n "${NO_COLOR:-}" ]; then
    CYAN=''; GREEN=''; RED=''; YELLOW=''; DIM=''; BOLD=''; NC=''
fi

log()  { echo -e "${CYAN}[$(ts_now)]${NC} $*"; }
ok()   { echo -e "${GREEN}[$(ts_now)]${NC} $*"; }
warn() { echo -e "${YELLOW}[$(ts_now)]${NC} $*"; }
err()  { echo -e "${RED}[$(ts_now)]${NC} $*"; }

is_uint() { [[ "$1" =~ ^[0-9]+$ ]]; }

need_value() {
    if [[ $# -lt 2 ]]; then echo "Option $1 needs a value."; exit 1; fi
}

need_number() {
    if ! is_uint "$2" || (( $2 < 1 )); then echo "Option $1 needs a whole number above 0."; exit 1; fi
}

# ── Parse arguments ──────────────────────────────────────────
while [[ $# -gt 0 ]]; do
    case "$1" in
        --interval)          need_value "$@"; need_number "$1" "$2"; HEARTBEAT_INTERVAL="$2"; shift 2 ;;
        --snapshot-interval) need_value "$@"; need_number "$1" "$2"; SNAPSHOT_INTERVAL="$2"; shift 2 ;;
        --check-interval)    need_value "$@"; need_number "$1" "$2"; CHECK_INTERVAL="$2"; shift 2 ;;
        --container)         need_value "$@"; CONTAINER="$2"; shift 2 ;;
        --image)             need_value "$@"; IMAGE_NAME="$2"; shift 2 ;;
        --dna-branch)        need_value "$@"; DNA_BRANCH="$2"; shift 2 ;;
        --agent-sleep)       AGENT_SLEEP=true; shift ;;
        --no-agent-sleep)    AGENT_SLEEP=false; shift ;;
        --max-evolve)        need_value "$@"; need_number "$1" "$2"; MAX_EVOLVE="$2"; shift 2 ;;
        --max-dream)         need_value "$@"; need_number "$1" "$2"; MAX_DREAM="$2"; shift 2 ;;
        --pause)             PAUSE=true; shift ;;
        --no-pause)          PAUSE=false; shift ;;
        --setup)             MODE="setup"; shift ;;
        --status)            MODE="status"; shift ;;
        --stop-heartbeat)    MODE="stop-heartbeat"; shift ;;
        --snapshot)          MODE="snapshot"; shift ;;
        --help|-h)
            echo "Usage: ./orchestrator.sh [options]"
            echo ""
            echo "Options:"
            echo "  --container NAME      Container name (default: myagent)"
            echo "  --interval N          Heartbeat interval in seconds (default: 900, minimum: 60)"
            echo "  --snapshot-interval N Snapshot interval in seconds (default: 28800)"
            echo "  --check-interval N    Seconds between failsafe checks (default: 60)"
            echo "  --image NAME          Image name for snapshots (default: derived from container image)"
            echo "  --dna-branch NAME     claw-dna branch used to restore /agent files (default: detected)"
            echo ""
            echo "Agent settings (written to ${HB_CONFIG} at start;"
            echo "without the option, the value the agent has there is kept):"
            echo "  --agent-sleep         Turn sleep mode on (night idle cycles run the dream prompt)"
            echo "  --no-agent-sleep      Turn sleep mode off"
            echo "  --max-evolve N        Max consecutive evolve cycles before skipping (default: 5)"
            echo "  --max-dream N         Max consecutive dream cycles before skipping (default: 5)"
            echo "  --pause               Pause the heartbeat (cron keeps firing, no cycle runs)"
            echo "  --no-pause            Resume a paused heartbeat"
            echo ""
            echo "Run once and exit:"
            echo "  --setup               Install the heartbeat cron job in the container"
            echo "  --status              Show the heartbeat state"
            echo "  --stop-heartbeat      Remove the heartbeat cron job"
            echo "  --snapshot            Take a manual snapshot"
            echo "  --help                Show this help"
            exit 0
            ;;
        *) echo "Unknown option: $1"; exit 1 ;;
    esac
done

if (( HEARTBEAT_INTERVAL < 60 )); then
    echo "Heartbeat interval ${HEARTBEAT_INTERVAL}s is below what cron can do. Using 60s."
    HEARTBEAT_INTERVAL=60
fi

# ── Derive IMAGE_NAME from container if not explicitly set ───
if [[ -z "$IMAGE_NAME" ]]; then
    _raw=$(docker inspect -f '{{.Config.Image}}' "$CONTAINER" 2>/dev/null || true)
    IMAGE_NAME="${_raw%%:*}"   # strip tag (e.g. "myagent:latest" → "myagent")
    IMAGE_NAME="${IMAGE_NAME:-myagent}"  # fallback if container not found yet
    unset _raw
fi

# ══════════════════════════════════════════════════════════════
#  Scripts that run inside the container
# ══════════════════════════════════════════════════════════════

# ── run_heartbeat.sh: the wrapper cron calls ──────────────────
IFS= read -r -d '' RUNNER_SCRIPT <<'RUNNER_EOF' || true
#!/bin/bash
# ══════════════════════════════════════════════════════════════
#  run_heartbeat.sh — cron wrapper around /agent/heartbeat.sh
#
#  Installed and kept up to date by orchestrator.sh (on the host).
#  Do not edit: the orchestrator overwrites this file when it differs.
#
#  Called by cron (/etc/cron.d/mewclaw-heartbeat). Each call:
#    1. loads the container environment (cron starts jobs without it)
#    2. reads the agent's settings from /agent/memory/heartbeat.json
#    3. runs /agent/heartbeat.sh and records the result in /var/lib/mewclaw
#
#  Usage: run_heartbeat.sh [--every SECONDS] [--force]
#    --every N   skip the run if the last one started less than N seconds ago
#    --force     run now, ignoring --every (a paused heartbeat still does not run)
# ══════════════════════════════════════════════════════════════

set -uo pipefail

STATE_DIR="/var/lib/mewclaw"
CONFIG="/agent/memory/heartbeat.json"
HEARTBEAT="/agent/heartbeat.sh"
KEEP_RUN_LOGS=20
AGENT_TIMEOUT=1800          # heartbeat.sh default for --agent-timeout

EVERY=0
FORCE=false
while [[ $# -gt 0 ]]; do
    case "$1" in
        --every) EVERY="${2:-0}"; shift; [[ $# -gt 0 ]] && shift ;;
        --force) FORCE=true; shift ;;
        *) shift ;;
    esac
done
[[ "$EVERY" =~ ^[0-9]+$ ]] || EVERY=0

if ! mkdir -p "$STATE_DIR" 2>/dev/null || [ ! -w "$STATE_DIR" ]; then
    sudo -n install -d -o "$(id -un)" -m 755 "$STATE_DIR" 2>/dev/null || exit 1
fi

note() { echo "[$(date -Is)] $*" >> "$STATE_DIR/heartbeat.log"; }

# ── Pause ────────────────────────────────────────────────────
# "pause": true in heartbeat.json stops the heartbeat until it is false again.
# The agent sets it to pause itself; the orchestrator's --pause / --no-pause
# set it from the host. Nothing runs while paused, not even with --force.
if [ "$(jq -r '.pause' "$CONFIG" 2>/dev/null)" = "true" ]; then
    if [ ! -e "$STATE_DIR/paused" ]; then
        date +%s > "$STATE_DIR/paused"
        note "paused: \"pause\" is true in $CONFIG"
    fi
    exit 0
fi
if [ -e "$STATE_DIR/paused" ]; then
    rm -f "$STATE_DIR/paused"
    note "resumed: \"pause\" is no longer true in $CONFIG"
fi

# ── Interval gate ────────────────────────────────────────────
# Cron cannot express every interval, so the entry may fire more often than
# asked. 30s of slack absorbs cron starting a job a little early or late.
START=$(date +%s)
LAST_START=$(cat "$STATE_DIR/last_start" 2>/dev/null)
[[ "$LAST_START" =~ ^[0-9]+$ ]] || LAST_START=0
(( LAST_START > START )) && LAST_START=0    # clock moved backwards
if ! $FORCE && (( EVERY > 0 )) && (( START - LAST_START < EVERY - 30 )); then
    exit 0
fi

# ── One run at a time ────────────────────────────────────────
# The orchestrator takes the same lock while it rescues the agent.
exec 8>"$STATE_DIR/run.lock"
if ! flock -n 8; then
    note "skipped: the previous run (or a rescue) is still in progress"
    exit 0
fi

# ── Container environment ────────────────────────────────────
# PID 1 (bootstrap.sh) has the environment the image and `docker run -e` set.
if [ -r /proc/1/environ ]; then
    while IFS= read -r -d '' kv; do
        key="${kv%%=*}"
        [[ "$key" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || continue
        case "$key" in PWD|OLDPWD|SHLVL|_|HOME|USER|LOGNAME|SHELL) continue ;; esac
        # shellcheck disable=SC2163  # $kv is NAME=value
        export "$kv"
    done < /proc/1/environ
else
    export PATH="/home/agent/.claude/bin:/home/agent/.local/bin:/opt/google-cloud-sdk/bin:/usr/local/cargo/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
fi
export HOME="${HOME:-/home/agent}"

# ── Agent settings ───────────────────────────────────────────
# Wrong or missing values are ignored, so heartbeat.sh uses its own defaults.
# (FLAGS is expanded with ${FLAGS[@]+...} because an empty array is an error
# under `set -u` before bash 4.4.)
FLAGS=()
setting() { jq -r "$1" "$CONFIG" 2>/dev/null; }
if jq -e 'type == "object"' "$CONFIG" >/dev/null 2>&1; then
    [ "$(setting '.agent_sleep')" = "true" ] && FLAGS+=(--agent-sleep)
    value=$(setting '.max_evolve')
    [[ "$value" =~ ^[1-9][0-9]*$ ]] && FLAGS+=(--max-evolve "$value")
    value=$(setting '.max_dream')
    [[ "$value" =~ ^[1-9][0-9]*$ ]] && FLAGS+=(--max-dream "$value")
    value=$(setting '.agent_timeout')
    if [[ "$value" =~ ^[1-9][0-9]*$ ]] && (( value >= 300 )); then
        FLAGS+=(--agent-timeout "$value")
        AGENT_TIMEOUT="$value"
    fi
fi

# ── Run ──────────────────────────────────────────────────────
echo "$START" > "$STATE_DIR/last_start"
PREV_FAILURES=$(jq -r '.failures // 0' "$STATE_DIR/status.json" 2>/dev/null)
[[ "$PREV_FAILURES" =~ ^[0-9]+$ ]] || PREV_FAILURES=0
RUN_LOG="$STATE_DIR/run-$(date -u +%Y%m%dT%H%M%SZ).log"

# write_status STATE ENDED EXIT DURATION FAILURES
write_status() {
    local tmp="$STATE_DIR/.status.$$"
    printf '{"state":"%s","pid":%d,"started":%d,"ended":%d,"exit":%d,"duration":%d,"failures":%d,"every":%d,"flags":"%s","log":"%s"}\n' \
        "$1" "$$" "$START" "$2" "$3" "$4" "$5" "$EVERY" "${FLAGS[*]-}" "$RUN_LOG" > "$tmp" \
        && mv -f "$tmp" "$STATE_DIR/status.json"
}
write_status running 0 0 0 "$PREV_FAILURES"

if [ -x "$HEARTBEAT" ]; then
    # Output goes to a file, never a pipe: heartbeat.sh can leave the agent
    # running after a timeout, and a pipe would keep this script waiting.
    # The lock (fd 8) is closed for the same reason. The hard cap stops a
    # heartbeat that hangs before heartbeat.sh's own --agent-timeout applies.
    timeout -k 30 "$(( AGENT_TIMEOUT + 900 ))" "$HEARTBEAT" ${FLAGS[@]+"${FLAGS[@]}"} \
        > "$RUN_LOG" 2>&1 < /dev/null 8>&-
    EXIT=$?
else
    echo "[$(date -Is)] $HEARTBEAT is missing or not executable." > "$RUN_LOG"
    EXIT=127
fi

END=$(date +%s)
if (( EXIT == 0 )); then FAILURES=0; else FAILURES=$(( PREV_FAILURES + 1 )); fi
write_status "done" "$END" "$EXIT" "$(( END - START ))" "$FAILURES"
note "exit=${EXIT} duration=$(( END - START ))s flags=[${FLAGS[*]-}] log=${RUN_LOG}"

# ── Keep the state directory small ───────────────────────────
ls -1t "$STATE_DIR"/run-*.log 2>/dev/null | tail -n +"$(( KEEP_RUN_LOGS + 1 ))" | xargs -r rm -f
if [ "$(wc -c < "$STATE_DIR/heartbeat.log" 2>/dev/null || echo 0)" -gt 1048576 ]; then
    tail -n 2000 "$STATE_DIR/heartbeat.log" > "$STATE_DIR/.heartbeat.log.$$" \
        && mv -f "$STATE_DIR/.heartbeat.log.$$" "$STATE_DIR/heartbeat.log"
fi

exit "$EXIT"
RUNNER_EOF
RUNNER_SCRIPT="${RUNNER_SCRIPT%$'\n'}"

# ── Probe: print the state of the container as key=value lines ──
IFS= read -r -d '' PROBE_SCRIPT <<'PROBE_EOF' || true
STATE_DIR=/var/lib/mewclaw
CFG=/agent/memory/heartbeat.json
STATUS="$STATE_DIR/status.json"
sum() { if [ -f "$1" ]; then cksum < "$1" | awk '{print $1":"$2}'; else echo missing; fi; }
flag() { if "$@" >/dev/null 2>&1; then echo 1; else echo 0; fi; }

echo "now=$(date +%s)"
echo "user=$(id -un)"

echo "cron_installed=$(flag command -v cron)"
echo "cron_running=$(flag pgrep -x cron)"
echo "runner_sum=$(sum /usr/local/bin/run_heartbeat.sh)"
echo "runner_exec=$(flag test -x /usr/local/bin/run_heartbeat.sh)"
echo "cron_sum=$(sum /etc/cron.d/mewclaw-heartbeat)"
echo "state_dir=$(flag test -d "$STATE_DIR" -a -w "$STATE_DIR")"

if [ ! -f "$CFG" ]; then
    echo "config=missing"
elif jq -e 'type == "object"' "$CFG" >/dev/null 2>&1; then
    echo "config=ok"
    echo "config_interval=$(jq -r '.interval_seconds // 0' "$CFG" 2>/dev/null)"
    echo "config_settings=$(jq -c '{pause, agent_sleep, max_evolve, max_dream}' "$CFG" 2>/dev/null)"
    [ "$(jq -r '.pause' "$CFG" 2>/dev/null)" = "true" ] && echo "paused=1"
else
    echo "config=invalid"
fi

missing=""
for p in heartbeat.sh agent.sh bootstrap.sh constitution.md system.md server.py pyproject.toml scripts prompts app; do
    [ -e "/agent/$p" ] || missing="$missing $p"
done
echo "missing=${missing# }"
echo "hb_exec=$(flag test -x /agent/heartbeat.sh)"

# Remember the DNA branch while /agent is healthy; it is needed to restore it.
branch=$(git -C /agent rev-parse --abbrev-ref HEAD 2>/dev/null)
if [ -n "$branch" ] && [ "$branch" != "HEAD" ]; then
    echo "$branch" > "$STATE_DIR/dna_branch" 2>/dev/null
else
    branch=$(cat "$STATE_DIR/dna_branch" 2>/dev/null)
fi
echo "dna_branch=$branch"

running=0
if [ -f "$STATUS" ]; then
    jq -r '"st_state=\(.state // "")", "st_started=\(.started // 0)", "st_ended=\(.ended // 0)",
           "st_exit=\(.exit // 0)", "st_duration=\(.duration // 0)", "st_failures=\(.failures // 0)",
           "st_log=\(.log // "")"' "$STATUS" 2>/dev/null
    pid=$(jq -r 'select(.state == "running") | .pid // 0' "$STATUS" 2>/dev/null)
    if [ -n "$pid" ] && [ "$pid" -gt 0 ] 2>/dev/null && kill -0 "$pid" 2>/dev/null; then running=1; fi
fi
echo "running=$running"
last_start=$(cat "$STATE_DIR/last_start" 2>/dev/null)
echo "last_start=${last_start:-0}"

echo "bootstrapped=$(flag test -f /agent/memory/bootstrap.json)"
code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 http://localhost:8080/ 2>/dev/null)
echo "caddy=${code:-000}"
echo "portal=$(curl -s --max-time 5 http://localhost:8081/app/healthz 2>/dev/null | head -c 16 | tr -cd 'a-zA-Z0-9')"
PROBE_EOF

# ── Write or update heartbeat.json ────────────────────────────
# Args: INTERVAL AGENT_SLEEP MAX_EVOLVE MAX_DREAM PAUSE ("" keeps the agent's value)
IFS= read -r -d '' CONFIG_SCRIPT <<'CONFIG_EOF' || true
f=/agent/memory/heartbeat.json
mkdir -p /agent/memory || exit 1
if jq -e 'type == "object"' "$f" >/dev/null 2>&1; then
    base=$(cat "$f")
else
    [ -s "$f" ] && cp -f "$f" "$f.invalid"
    base='{}'
fi
tmp=$(mktemp "$f.XXXXXX") || exit 1
if printf '%s' "$base" | jq --argjson interval "$1" --arg sleep "$2" --arg evolve "$3" --arg dream "$4" --arg pause "$5" '
        {pause: false, agent_sleep: false, max_evolve: 5, max_dream: 5} + .
        | if $pause  != "" then .pause = ($pause == "true") else . end
        | if $sleep  != "" then .agent_sleep = ($sleep == "true") else . end
        | if $evolve != "" then .max_evolve = ($evolve | tonumber) else . end
        | if $dream  != "" then .max_dream = ($dream | tonumber) else . end
        | .interval_seconds = $interval
        | ._note = "The agent may edit pause (true stops the heartbeat until it is false again), agent_sleep (true/false), max_evolve, max_dream (whole numbers above 0) and agent_timeout (seconds, 300 or more, optional). They are read before every heartbeat. interval_seconds is set by the orchestrator: changing it here does nothing."
    ' > "$tmp"; then
    chmod 644 "$tmp" && mv -f "$tmp" "$f"
else
    rm -f "$tmp"
    exit 1
fi
CONFIG_EOF

# ── Restore missing /agent files ──────────────────────────────
# Args: DNA_BRANCH REPO_URL. Never overwrites a file that exists.
IFS= read -r -d '' RESTORE_SCRIPT <<'RESTORE_EOF' || true
branch="$1"
repo="$2"
CRITICAL="heartbeat.sh agent.sh bootstrap.sh constitution.md system.md server.py pyproject.toml scripts prompts app"
missing() {
    local p out=""
    for p in $CRITICAL; do [ -e "/agent/$p" ] || out="$out $p"; done
    echo "${out# }"
}

if [ ! -d /agent ] || [ ! -w /agent ]; then
    sudo -n install -d -o "$(id -un)" -m 755 /agent || { echo "cannot create /agent"; exit 1; }
fi

# 1. Tracked files deleted from /agent come back from its own git clone.
left=$(missing)
if [ -n "$left" ] && git -C /agent rev-parse --git-dir >/dev/null 2>&1; then
    for p in $left; do
        git -C /agent checkout HEAD -- "$p" 2>/dev/null && echo "restored from the local git clone: $p"
    done
    left=$(missing)
fi

# 2. What is still missing is copied from a fresh clone of the DNA branch.
if [ -n "$left" ]; then
    if [ -z "$branch" ]; then
        echo "the DNA branch is unknown; start the orchestrator with --dna-branch"
        exit 2
    fi
    tmp=$(mktemp -d /tmp/dna-restore.XXXXXX) || exit 1
    if git clone -q --depth 1 --branch "$branch" --single-branch "$repo" "$tmp/dna"; then
        [ -e /agent/.git ] && rm -rf "$tmp/dna/.git"
        cp -a -n "$tmp/dna/." /agent/ 2>/dev/null
        echo "copied the missing files from $repo ($branch)"
    else
        echo "could not clone $repo ($branch)"
    fi
    rm -rf "$tmp"
fi

# 3. What the image build sets up besides the DNA files.
mkdir -p /agent/memory/logs /agent/messages /agent/workspace /agent/web /agent/.claude
for f in /agent/messages/inbox.json /agent/messages/outbox.json /agent/memory/goal.json; do
    [ -f "$f" ] || echo '[]' > "$f"
done
[ -e /agent/.claude/skills ] || [ ! -d /agent/skills ] || ln -s /agent/skills /agent/.claude/skills
[ -e /agent/.claude/CLAUDE.md ] || [ ! -f /agent/AGENTS.md ] || ln -s /agent/AGENTS.md /agent/.claude/CLAUDE.md
chmod +x /agent/bootstrap.sh /agent/heartbeat.sh /agent/agent.sh /agent/scripts/*.sh 2>/dev/null

left=$(missing)
if [ -n "$left" ]; then
    echo "still missing: $left"
    exit 3
fi
RESTORE_EOF

# ══════════════════════════════════════════════════════════════
#  Host-side helpers
# ══════════════════════════════════════════════════════════════

container_running() {
    [ "$(docker inspect -f '{{.State.Running}}' "$CONTAINER" 2>/dev/null)" = "true" ]
}

# Run a script from this file inside the container as its default user.
in_container_script() {
    local script="$1"; shift
    docker exec "$CONTAINER" bash -c "$script" mewclaw "$@"
}

# Same checksum the probe prints for a file with this content.
content_sum() { printf '%s\n' "$1" | cksum | awk '{print $1":"$2}'; }

# install_file CONTENT PATH MODE — write a root-owned file in the container.
install_file() {
    printf '%s\n' "$1" | docker exec -i -u root "$CONTAINER" sh -c \
        'cat > "$1.tmp" && chmod "$2" "$1.tmp" && mv -f "$1.tmp" "$1"' sh "$2" "$3"
}

PROBE=""
probe() {
    PROBE=$(in_container_script "$PROBE_SCRIPT" 2>/dev/null) || true
    [ -n "$(pget now)" ]
}
pget() { printf '%s\n' "$PROBE" | sed -n "s/^$1=//p" | head -n 1; }

# Cron schedule for an interval in seconds. Intervals cron cannot express run
# every minute, and run_heartbeat.sh --every skips the calls that come too soon.
interval_to_cron() {
    local seconds="$1" minutes hours
    if (( seconds % 60 == 0 )); then
        minutes=$(( seconds / 60 ))
        if (( minutes < 60 && 60 % minutes == 0 )); then
            if (( minutes == 1 )); then echo "* * * * *"; else echo "*/${minutes} * * * *"; fi
            return
        fi
        if (( minutes % 60 == 0 )); then
            hours=$(( minutes / 60 ))
            if (( hours == 1 )); then echo "0 * * * *"; return; fi
            if (( hours == 24 )); then echo "0 0 * * *"; return; fi
            if (( hours < 24 && 24 % hours == 0 )); then echo "0 */${hours} * * *"; return; fi
        fi
    fi
    echo "* * * * *"
}
CRON_SCHEDULE=$(interval_to_cron "$HEARTBEAT_INTERVAL")
AGENT_USER="agent"   # replaced by the container's default user after the first probe

cron_file_content() {
    cat <<EOF
# Managed by orchestrator.sh on the host. Do not edit: it is rewritten when it differs.
# Heartbeat every ${HEARTBEAT_INTERVAL}s. To remove: ./orchestrator.sh --container ${CONTAINER} --stop-heartbeat
SHELL=/bin/bash
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
${CRON_SCHEDULE} ${AGENT_USER} ${RUNNER_PATH} --every ${HEARTBEAT_INTERVAL} >/dev/null 2>&1
EOF
}

sync_config() {
    in_container_script "$CONFIG_SCRIPT" "$HEARTBEAT_INTERVAL" "$1" "$2" "$3" "${4:-}"
}

trigger_heartbeat() {
    docker exec -d "$CONTAINER" "$RUNNER_PATH" --every "$HEARTBEAT_INTERVAL" --force
}

# ── Keep the heartbeat setup in place ─────────────────────────
# Uses the last probe. $1 is the word used in log lines ("Setup" or "Repair").
RUNNER_SUM=$(content_sum "$RUNNER_SCRIPT")
CRON_INSTALL_RETRY_AT=0
RESTORE_RETRY_AT=0
CONFIG_INVALID_CHECKS=0

ensure_setup() {
    local label="$1" now_host value output
    now_host=$(date +%s)

    AGENT_USER=$(pget user)
    AGENT_USER="${AGENT_USER:-agent}"
    value=$(pget dna_branch)
    [ -n "$value" ] && [ -z "$DNA_BRANCH_FIXED" ] && DNA_BRANCH="$value"

    if [ "$(pget state_dir)" != "1" ]; then
        log "${label}: creating ${STATE_DIR}"
        docker exec -u root "$CONTAINER" install -d -o "$AGENT_USER" -m 755 "$STATE_DIR" \
            || err "${label}: could not create ${STATE_DIR}"
    fi

    if [ "$(pget runner_sum)" != "$RUNNER_SUM" ] || [ "$(pget runner_exec)" != "1" ]; then
        log "${label}: installing ${RUNNER_PATH}"
        install_file "$RUNNER_SCRIPT" "$RUNNER_PATH" 755 || err "${label}: could not install ${RUNNER_PATH}"
    fi

    local cron_installed
    cron_installed=$(pget cron_installed)
    if [ "$cron_installed" != "1" ] && (( now_host >= CRON_INSTALL_RETRY_AT )); then
        log "${label}: installing cron in the container (apt-get)..."
        if docker exec -u root -e DEBIAN_FRONTEND=noninteractive "$CONTAINER" sh -c \
            'apt-get update -qq && apt-get install -y -qq --no-install-recommends cron' >/dev/null 2>&1; then
            ok "${label}: cron installed"
            cron_installed=1
        else
            err "${label}: could not install cron. Trying again in ${RETRY_DELAY}s. No heartbeat runs until then."
            CRON_INSTALL_RETRY_AT=$(( now_host + RETRY_DELAY ))
        fi
    fi

    value=$(cron_file_content)
    if [ "$(pget cron_sum)" != "$(content_sum "$value")" ]; then
        log "${label}: writing ${CRON_FILE} (${CRON_SCHEDULE}, every ${HEARTBEAT_INTERVAL}s)"
        install_file "$value" "$CRON_FILE" 644 || err "${label}: could not write ${CRON_FILE}"
    fi

    if [ "$cron_installed" = "1" ] && [ "$(pget cron_running)" != "1" ]; then
        log "${label}: starting the cron daemon"
        docker exec -u root "$CONTAINER" sh -c 'pgrep -x cron >/dev/null || cron' \
            || err "${label}: could not start the cron daemon"
    fi

    case "$(pget config)" in
        ok)
            CONFIG_INVALID_CHECKS=0
            if [ "$(pget config_interval)" != "$HEARTBEAT_INTERVAL" ]; then
                log "${label}: setting interval_seconds=${HEARTBEAT_INTERVAL} in ${HB_CONFIG}"
                sync_config "" "" "" || err "${label}: could not update ${HB_CONFIG}"
            fi
            ;;
        missing)
            log "${label}: creating ${HB_CONFIG}"
            sync_config "" "" "" || err "${label}: could not create ${HB_CONFIG}"
            ;;
        *)
            # The agent may be in the middle of writing it: wait for a second look.
            CONFIG_INVALID_CHECKS=$(( CONFIG_INVALID_CHECKS + 1 ))
            if (( CONFIG_INVALID_CHECKS >= 2 )); then
                warn "${label}: ${HB_CONFIG} is not valid JSON. Replacing it with defaults (old file kept as heartbeat.json.invalid)."
                sync_config "" "" "" || err "${label}: could not rewrite ${HB_CONFIG}"
                CONFIG_INVALID_CHECKS=0
            fi
            ;;
    esac

    value=$(pget missing)
    if { [ -n "$value" ] || [ "$(pget hb_exec)" != "1" ]; } && (( now_host >= RESTORE_RETRY_AT )); then
        warn "${label}: /agent is damaged (missing: ${value:-nothing}; heartbeat.sh executable: $(pget hb_exec)). Restoring..."
        if output=$(in_container_script "$RESTORE_SCRIPT" "$DNA_BRANCH" "$DNA_REPO_URL" 2>&1); then
            ok "${label}: /agent restored"
        else
            err "${label}: /agent could not be fully restored. Trying again in ${RETRY_DELAY}s."
            RESTORE_RETRY_AT=$(( now_host + RETRY_DELAY ))
        fi
        [ -n "$output" ] && printf '%s\n' "$output" | sed 's/^/    /'
    fi
}

print_status() {
    local now started value
    now=$(pget now)
    echo -e "  Cron daemon:        installed=$(pget cron_installed) running=$(pget cron_running)"
    value=$(docker exec "$CONTAINER" sh -c "grep -v -e '^#' -e '^[A-Z]*=' '$CRON_FILE' 2>/dev/null | tail -n 1" 2>/dev/null)
    echo -e "  Cron entry:         ${value:-(none)}"
    echo -e "  Runner:             $( [ "$(pget runner_sum)" = "$RUNNER_SUM" ] && echo "up to date" || echo "missing or different" ) (${RUNNER_PATH})"
    echo -e "  Agent settings:     $(pget config_settings) (${HB_CONFIG}: $(pget config))"
    if [ "$(pget paused)" = "1" ]; then
        echo -e "  Heartbeat:          ${YELLOW}PAUSED${NC} (\"pause\": true in ${HB_CONFIG}; resume with --setup --no-pause)"
    fi
    if [ "$(pget running)" = "1" ]; then
        started=$(pget st_started)
        echo -e "  Heartbeat:          running for $(( now - started ))s"
    elif [ "$(pget st_state)" = "done" ]; then
        echo -e "  Last heartbeat:     exit $(pget st_exit), took $(pget st_duration)s, ended $(( now - $(pget st_ended) ))s ago"
    else
        echo -e "  Last heartbeat:     none yet"
    fi
    echo -e "  Portal:             caddy=$(pget caddy) portal=$(pget portal) bootstrapped=$(pget bootstrapped)"
    value=$(pget missing)
    [ -n "$value" ] && echo -e "  ${RED}Missing in /agent:  ${value}${NC}"
    return 0
}

# ── Agent rescue ──────────────────────────────────────────────
# Runs the AI agent with a fresh agent.sh and the given prompt.
# Returns 0 = fixed, 1 = failed, 2 = not run (a heartbeat holds the lock).
RESCUE_FAILURES=0

ai_rescue() {
    local prompt="$1" rc
    log "Rescue: invoking agent directly to diagnose and fix..."

    # Download a fresh agent.sh from remote into the container (avoids using a possibly broken local copy)
    if ! docker exec "$CONTAINER" bash -c \
        'curl -fsSL "$1" -o /tmp/rescue-agent.sh && chmod +x /tmp/rescue-agent.sh' mewclaw "$RESCUE_AGENT_URL"; then
        err "Rescue: failed to download agent.sh into container."
        RESCUE_FAILURES=$((RESCUE_FAILURES + 1))
        return 1
    fi

    # Write rescue prompt to temp file inside container (avoids ARG_MAX)
    if ! printf '%s' "$prompt" | docker exec -i "$CONTAINER" bash -c 'cat > /tmp/.rescue-prompt.txt'; then
        err "Rescue: failed to write prompt into container."
        RESCUE_FAILURES=$((RESCUE_FAILURES + 1))
        return 1
    fi

    # Hold the heartbeat lock so cron does not start a cycle next to the rescue.
    # -o: what the agent starts in the background must not keep the lock.
    docker exec -w /agent "$CONTAINER" flock -n -o -E 75 "${STATE_DIR}/run.lock" \
        timeout -k 30 "$RESCUE_TIMEOUT" /tmp/rescue-agent.sh --yolo \
        --task-prompt-file /tmp/.rescue-prompt.txt --output-format text
    rc=$?
    docker exec "$CONTAINER" rm -f /tmp/.rescue-prompt.txt /tmp/rescue-agent.sh 2>/dev/null || true

    if (( rc == 0 )); then
        ok "Rescue: agent completed successfully."
        RESCUE_FAILURES=0
        return 0
    elif (( rc == 75 )); then
        log "Rescue: a heartbeat is running. Trying again later."
        return 2
    fi
    RESCUE_FAILURES=$((RESCUE_FAILURES + 1))
    err "Rescue: agent also failed (${RESCUE_FAILURES}/${MAX_RESCUE_FAILURES}). Manual intervention may be needed."
    return 1
}

# ── Watch heartbeat runs ──────────────────────────────────────
SEEN_ENDED=""     # end time of the last run already handled
BASELINE=0        # container time from which a missing heartbeat counts as late
STALE_TRIGGERS=0
PAUSE_SEEN=0      # 1 while the heartbeat is paused in heartbeat.json

check_heartbeat() {
    local now ended exit_code log_file error_context last_start reference stale_after
    now=$(pget now)
    ended=$(pget st_ended)

    # A run finished since the last check.
    if [ "$(pget st_state)" = "done" ] && [ -n "$ended" ] && [ "$ended" != "$SEEN_ENDED" ]; then
        SEEN_ENDED="$ended"
        STALE_TRIGGERS=0
        exit_code=$(pget st_exit)
        if [ "$exit_code" = "0" ]; then
            ok "Heartbeat: cycle complete ($(pget st_duration)s)."
            RESCUE_FAILURES=0
        else
            warn "Heartbeat: cycle failed (exit code: ${exit_code}, $(pget st_failures) in a row)."
            if (( RESCUE_FAILURES >= MAX_RESCUE_FAILURES )); then
                err "Skipping rescue (${RESCUE_FAILURES} consecutive failures). Manual intervention needed."
            else
                log_file=$(pget st_log)
                error_context=$(docker exec "$CONTAINER" tail -n 50 "$log_file" 2>/dev/null)
                ai_rescue "The previous heartbeat cycle failed. Below is the tail of the error output.
Investigate the root cause and fix it so the next heartbeat succeeds.

--- Error output (last 50 lines) ---
${error_context:-(no output captured)}"
            fi
        fi
    fi

    # Paused in heartbeat.json: no run is expected, so none is late.
    if [ "$(pget paused)" = "1" ]; then
        if (( PAUSE_SEEN == 0 )); then warn "Heartbeat: paused (\"pause\": true in ${HB_CONFIG}). No cycle runs until it is false again."; fi
        PAUSE_SEEN=1
        BASELINE=$now
        return 0
    fi
    if (( PAUSE_SEEN == 1 )); then ok "Heartbeat: resumed."; fi
    PAUSE_SEEN=0

    # No run started for too long: cron is not firing the heartbeat.
    [ "$(pget running)" = "1" ] && return 0
    last_start=$(pget last_start)
    is_uint "$last_start" || last_start=0
    reference=$BASELINE
    (( last_start > reference )) && reference=$last_start
    stale_after=$(( HEARTBEAT_INTERVAL * 2 + 120 ))
    if (( now - reference > stale_after )); then
        STALE_TRIGGERS=$(( STALE_TRIGGERS + 1 ))
        if (( STALE_TRIGGERS > 3 )); then
            err "Heartbeat: none started for $(( now - reference ))s and starting one by hand did not help. Manual intervention needed."
        else
            warn "Heartbeat: none started for $(( now - reference ))s (expected every ${HEARTBEAT_INTERVAL}s). Starting one now."
            trigger_heartbeat || err "Heartbeat: could not start ${RUNNER_PATH}."
        fi
        BASELINE=$now
    fi
}

# ── Watch the portal (Caddy on 8080, FastHTML portal on 8081) ──
# bootstrap.sh restarts crashed services within seconds, so a portal that
# stays down needs more. One step per PORTAL_DOWN_THRESHOLD failed checks:
#   1. start a heartbeat now (heartbeat.sh then runs its self-heal prompt)
#   2. restart the container
#   3. rescue with the agent directly
PORTAL_DOWN=0
PORTAL_STEP=0

check_portal() {
    local caddy portal healthy=1
    caddy=$(pget caddy)
    portal=$(pget portal)
    case "$caddy" in 2??|3??|401) ;; *) healthy=0 ;; esac
    # The portal process only starts once the first-boot setup is done.
    if [ "$(pget bootstrapped)" = "1" ] && [ "$portal" != "ok" ]; then healthy=0; fi

    if (( healthy == 1 )); then
        if (( PORTAL_STEP > 0 )); then ok "Portal: healthy again."; fi
        PORTAL_DOWN=0
        PORTAL_STEP=0
        return 0
    fi

    PORTAL_DOWN=$(( PORTAL_DOWN + 1 ))
    (( PORTAL_DOWN < PORTAL_DOWN_THRESHOLD )) && return 0
    # A running heartbeat may be the one fixing the portal: let it finish.
    [ "$(pget running)" = "1" ] && return 0

    case "$PORTAL_STEP" in
        0)
            if [ "$(pget paused)" = "1" ]; then
                warn "Portal: down for ${PORTAL_DOWN} checks (caddy=${caddy}, portal=${portal:-no answer}). The heartbeat is paused, so no self-heal heartbeat is started."
            else
                warn "Portal: down for ${PORTAL_DOWN} checks (caddy=${caddy}, portal=${portal:-no answer}). Starting a heartbeat so the agent heals itself."
                trigger_heartbeat || err "Portal: could not start ${RUNNER_PATH}."
            fi
            ;;
        1)
            warn "Portal: still down. Restarting container '${CONTAINER}'."
            docker restart "$CONTAINER" >/dev/null || err "Portal: could not restart the container."
            ;;
        2)
            warn "Portal: still down after a restart."
            ai_rescue "The agent portal is down and a self-heal heartbeat and a container restart did not fix it.
Caddy on port 8080 answers HTTP ${caddy} (healthy: 200, a redirect or 401).
The portal health check http://localhost:8081/app/healthz answers '${portal:-nothing}' (healthy: 'ok').
bootstrap.sh (PID 1) starts and restarts both services. Run /agent/scripts/health_check.sh, find the root cause and fix it."
            [ $? -eq 2 ] && return 0   # not run: try this step again at the next check
            ;;
        *)
            (( PORTAL_DOWN % 30 == 0 )) && err "Portal: still down (caddy=${caddy}, portal=${portal:-no answer}). Manual intervention needed."
            return 0
            ;;
    esac
    PORTAL_STEP=$(( PORTAL_STEP + 1 ))
    PORTAL_DOWN=0
}

# ── Snapshots ─────────────────────────────────────────────────
snapshot() {
    local tag="${1:-${CONTAINER}-auto-$(date +%Y%m%d-%H%M%S)}"

    log "Snapshot: creating ${IMAGE_NAME}:${tag}..."
    if docker commit "$CONTAINER" "${IMAGE_NAME}:${tag}" >/dev/null; then
        ok "Snapshot saved: ${IMAGE_NAME}:${tag}"
    else
        err "Snapshot failed: ${IMAGE_NAME}:${tag}"
    fi
}

cleanup_old_snapshots() {
    local max_age_secs=172800  # 48 hours
    local cleaned=0
    local now
    now=$(date +%s)

    while IFS= read -r tag; do
        [ -z "$tag" ] && continue
        local created
        created=$(docker inspect --format '{{.Created}}' "${IMAGE_NAME}:${tag}" 2>/dev/null || echo "")
        [ -z "$created" ] && continue
        local snap_ts
        snap_ts=$(python3 -c "
from datetime import datetime, timezone
ts = '$created'
try:
    ts = ts.split('.')[0]
    dt = datetime.strptime(ts, '%Y-%m-%dT%H:%M:%S').replace(tzinfo=timezone.utc)
    print(int(dt.timestamp()))
except Exception:
    print(0)
" 2>/dev/null || echo 0)
        if [ "$snap_ts" -gt 0 ] && (( now - snap_ts >= max_age_secs )); then
            echo -e "${DIM}[$(ts_now)] Cleanup: removing old snapshot ${IMAGE_NAME}:${tag}${NC}"
            docker rmi "${IMAGE_NAME}:${tag}" >/dev/null 2>&1 && cleaned=$((cleaned + 1)) || true
        fi
    done < <(docker images "${IMAGE_NAME}" --format "{{.Tag}}" 2>/dev/null | grep "^${CONTAINER}-auto-")

    if [ "$cleaned" -gt 0 ]; then
        ok "Cleanup: removed ${cleaned} old snapshot(s) (>48h)"
    fi
}

LAST_SNAPSHOT_START=$(date +%s)
SNAPSHOT_WAITING=false

check_snapshot() {
    local now
    now=$(date +%s)
    (( now - LAST_SNAPSHOT_START >= SNAPSHOT_INTERVAL )) || return 0

    # Prefer a moment between two heartbeats, but do not wait forever.
    if [ "$(pget running)" = "1" ] && (( now - LAST_SNAPSHOT_START < SNAPSHOT_INTERVAL + SNAPSHOT_MAX_DEFER )); then
        $SNAPSHOT_WAITING || log "Snapshot: due, waiting for the running heartbeat to finish."
        SNAPSHOT_WAITING=true
        return 0
    fi
    SNAPSHOT_WAITING=false
    snapshot
    cleanup_old_snapshots
    LAST_SNAPSHOT_START=$(date +%s)
}

# ══════════════════════════════════════════════════════════════
#  Run
# ══════════════════════════════════════════════════════════════

DNA_BRANCH_FIXED="$DNA_BRANCH"   # set when --dna-branch was given: never replaced by detection

# ── Manual snapshot (--snapshot flag) ───────────────────────
if [ "$MODE" = "snapshot" ]; then
    TAG="${CONTAINER}-manual-$(date +%Y%m%d-%H%M%S)"
    echo -e "${CYAN}Creating snapshot: ${IMAGE_NAME}:${TAG}${NC}"
    docker commit "$CONTAINER" "${IMAGE_NAME}:${TAG}" || exit 1
    echo -e "${GREEN}✔ Snapshot saved: ${IMAGE_NAME}:${TAG}${NC}"
    exit 0
fi

# ── Pre-flight check ─────────────────────────────────────────
echo -e "${BOLD}${CYAN}MewClaw — Orchestrator${NC}"
echo -e "${DIM}$(printf '%.0s─' {1..50})${NC}"
echo -e "  Container:          ${BOLD}${CONTAINER}${NC}"

if ! container_running; then
    echo -e "${RED}✘ Container '${CONTAINER}' is not running.${NC}"
    echo ""
    echo "  Start it with:"
    echo "    docker start ${CONTAINER}"
    exit 1
fi
if ! probe; then
    echo -e "${RED}✘ Could not run commands in container '${CONTAINER}'.${NC}"
    exit 1
fi

PID_FILE="${TMPDIR:-/tmp}/orchestrator-${CONTAINER}.pid"

# ── --status ─────────────────────────────────────────────────
if [ "$MODE" = "status" ]; then
    print_status
    exit 0
fi

# ── --stop-heartbeat ─────────────────────────────────────────
if [ "$MODE" = "stop-heartbeat" ]; then
    docker exec -u root "$CONTAINER" rm -f "$CRON_FILE" || exit 1
    echo -e "${GREEN}✔ Heartbeat cron job removed from '${CONTAINER}'.${NC}"
    if [ -f "$PID_FILE" ] && kill -0 "$(cat "$PID_FILE" 2>/dev/null)" 2>/dev/null; then
        echo -e "${YELLOW}An orchestrator is still running for this container (PID $(cat "$PID_FILE")) and will add the cron job back. Stop it first.${NC}"
    fi
    exit 0
fi

echo -e "  Image name:         ${BOLD}${IMAGE_NAME}${NC}"
echo -e "  Heartbeat interval: ${BOLD}${HEARTBEAT_INTERVAL}s${NC} (cron: ${CRON_SCHEDULE})"
if [ "$MODE" = "run" ]; then
    echo -e "  Snapshot interval:  ${BOLD}${SNAPSHOT_INTERVAL}s${NC} ($(( SNAPSHOT_INTERVAL / 3600 ))hr)"
    echo -e "  Check interval:     ${BOLD}${CHECK_INTERVAL}s${NC}"
fi
echo ""

# ── One orchestrator per container ───────────────────────────
if [ "$MODE" = "run" ]; then
    if [ -f "$PID_FILE" ] && kill -0 "$(cat "$PID_FILE" 2>/dev/null)" 2>/dev/null; then
        echo -e "${RED}✘ An orchestrator is already running for '${CONTAINER}' (PID $(cat "$PID_FILE")).${NC}"
        exit 1
    fi
    echo $$ > "$PID_FILE"
    trap '[ "$(cat "$PID_FILE" 2>/dev/null)" = "$$" ] && rm -f "$PID_FILE"' EXIT
fi

# ── Install the heartbeat in the container ───────────────────
ensure_setup "Setup"
# Options given on the command line replace what the agent has in heartbeat.json.
if [ -n "${AGENT_SLEEP}${MAX_EVOLVE}${MAX_DREAM}${PAUSE}" ]; then
    sync_config "$AGENT_SLEEP" "$MAX_EVOLVE" "$MAX_DREAM" "$PAUSE" || err "Setup: could not update ${HB_CONFIG}"
fi
probe
print_status
echo ""

if [ "$MODE" = "setup" ]; then
    echo -e "${GREEN}✔ Heartbeat installed. The agent now runs on its own.${NC}"
    echo -e "${DIM}Run without --setup to also get the failsafe checks and snapshots.${NC}"
    exit 0
fi

# ── Main loop ────────────────────────────────────────────────
RUNNING=true
trap 'echo -e "\n${YELLOW}Orchestrator stopping... (the heartbeat cron job keeps running in the container)${NC}"; RUNNING=false' INT TERM

# Runs that ended before this start are not looked at again.
SEEN_ENDED=$(pget st_ended)
BASELINE=$(pget now)

# Start the first heartbeat now unless one ran within the last interval.
_last=$(pget last_start)
is_uint "$_last" || _last=0
if [ "$(pget paused)" = "1" ]; then
    PAUSE_SEEN=1
    warn "Heartbeat: paused (\"pause\": true in ${HB_CONFIG}). Resume with --no-pause."
elif [ "$(pget running)" != "1" ] && (( BASELINE - _last >= HEARTBEAT_INTERVAL )); then
    log "Heartbeat: starting the first one now."
    trigger_heartbeat || err "Heartbeat: could not start ${RUNNER_PATH}."
fi
unset _last

CONTAINER_DOWN_CHECKS=0

check_all() {
    if ! container_running; then
        (( CONTAINER_DOWN_CHECKS % 10 == 0 )) && warn "Container '${CONTAINER}' is not running. Waiting for it."
        CONTAINER_DOWN_CHECKS=$(( CONTAINER_DOWN_CHECKS + 1 ))
        return 0
    fi
    if (( CONTAINER_DOWN_CHECKS > 0 )); then ok "Container '${CONTAINER}' is running again."; fi
    CONTAINER_DOWN_CHECKS=0

    if ! probe; then
        warn "Could not run commands in container '${CONTAINER}'."
        return 0
    fi
    ensure_setup "Repair"
    check_heartbeat
    check_portal
    check_snapshot
}

echo -e "${DIM}Watching the agent. Press Ctrl+C to stop.${NC}"
echo ""

while $RUNNING; do
    SLEPT=0
    while $RUNNING && (( SLEPT < CHECK_INTERVAL )); do
        sleep 1
        SLEPT=$((SLEPT + 1))
    done
    $RUNNING && check_all
done

echo -e "${GREEN}Orchestrator stopped.${NC}"
