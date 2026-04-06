#!/usr/bin/env bash
# claude-log — Launch or tap into Claude Code with companion (/buddy) logging
#
# Captures the companion's ephemeral speech bubble messages from the terminal
# and logs them per-project for review and auto-contribution to conversations.
#
# Modes:
#   claude-log                     # New Claude session with logging
#   claude-log --tmux <session>    # Tap into existing tmux session + attach
#   claude-log --tap <session>     # Tap into tmux session (no attach)
#   claude-log --untap <session>   # Stop tapping a tmux session
#   claude-log --status            # Show active taps

set -euo pipefail

SCRIPTS="${HOME}/.claude/scripts"
SESSION_ID="$(date +%Y%m%d-%H%M%S)-$$"

derive_log_dir() {
    local cwd="$1"
    local project_key="${cwd//\//-}"
    [[ "$project_key" == -* ]] || project_key="-${project_key}"
    echo "${HOME}/.claude/projects/${project_key}/logs"
}

# ── Tmux tap mode ──────────────────────────────────────────────────────
do_tap() {
    local tmux_session="$1"
    local attach="${2:-false}"

    if ! tmux has-session -t "$tmux_session" 2>/dev/null; then
        echo "Error: tmux session '$tmux_session' not found."
        echo "Available sessions:"
        tmux list-sessions 2>/dev/null || echo "  (none)"
        exit 1
    fi

    local pane_cwd
    pane_cwd="$(tmux display-message -t "$tmux_session" -p '#{pane_current_path}')"
    local logdir
    logdir="$(derive_log_dir "$pane_cwd")"
    local raw_log="${logdir}/session-tmux-${tmux_session}-${SESSION_ID}.raw"
    local buddy_log="${logdir}/buddy-tmux-${tmux_session}-${SESSION_ID}.log"
    local pidfile="${logdir}/.tap-${tmux_session}.pid"

    mkdir -p "$logdir"

    if [[ -f "$pidfile" ]]; then
        local old_pid
        old_pid=$(cat "$pidfile")
        if kill -0 "$old_pid" 2>/dev/null; then
            echo "Session '$tmux_session' is already being tapped (PID $old_pid)."
            echo "Use: claude-log --untap $tmux_session"
            [[ "$attach" == "true" ]] && tmux attach -t "$tmux_session"
            return 0
        fi
        rm -f "$pidfile"
    fi

    touch "$raw_log"
    tmux pipe-pane -t "$tmux_session" "cat >> '${raw_log}'"

    ln -sf "$raw_log" "${logdir}/current.raw"

    # Start background extractor — stdout to /dev/null to avoid TUI overlay
    python3 "${SCRIPTS}/buddy-extract.py" --cwd "$pane_cwd" watch "$raw_log" > /dev/null &
    local watcher_pid=$!
    echo "$watcher_pid" > "$pidfile"

    cat > "${logdir}/.tap-${tmux_session}.meta" <<TAPEOF
TMUX_SESSION=${tmux_session}
PANE_CWD=${pane_cwd}
RAW_LOG=${raw_log}
BUDDY_LOG=${buddy_log}
WATCHER_PID=${watcher_pid}
STARTED=$(date '+%Y-%m-%d %H:%M:%S')
TAPEOF

    echo "Tapped into tmux session: ${tmux_session}"
    echo "Project: ${pane_cwd}"
    echo "Raw capture → ${raw_log}"
    echo "Buddy log → ${buddy_log}"
    echo ""
    echo "Companion messages will be captured in the background."
    echo "They auto-inject into Claude on your next prompt."
    echo "Use 'claude-log --untap ${tmux_session}' to stop."

    if [[ "$attach" == "true" ]]; then
        echo ""
        trap "echo ''; echo 'Detached. Tap still active (PID ${watcher_pid}). Use claude-log --untap ${tmux_session} to stop.'" EXIT
        tmux attach -t "$tmux_session"
    fi
}

do_untap() {
    local tmux_session="$1"

    local meta_file
    meta_file=$(find "${HOME}/.claude/projects" -name ".tap-${tmux_session}.meta" 2>/dev/null | head -1)

    if [[ -z "$meta_file" ]]; then
        echo "No active tap found for session '$tmux_session'."
        return 1
    fi

    local logdir pane_cwd raw_log buddy_log watcher_pid
    logdir="$(dirname "$meta_file")"
    pane_cwd=$(grep '^PANE_CWD=' "$meta_file" | cut -d= -f2)
    raw_log=$(grep '^RAW_LOG=' "$meta_file" | cut -d= -f2)
    buddy_log=$(grep '^BUDDY_LOG=' "$meta_file" | cut -d= -f2)
    watcher_pid=$(grep '^WATCHER_PID=' "$meta_file" | cut -d= -f2)

    tmux pipe-pane -t "$tmux_session" "" 2>/dev/null || true

    if [[ -n "${watcher_pid:-}" ]] && kill -0 "$watcher_pid" 2>/dev/null; then
        kill "$watcher_pid" 2>/dev/null || true
        wait "$watcher_pid" 2>/dev/null || true
    fi

    python3 "${SCRIPTS}/buddy-extract.py" --cwd "${pane_cwd}" extract "${raw_log}"

    rm -f "${logdir}/.tap-${tmux_session}.pid"
    rm -f "${logdir}/.tap-${tmux_session}.meta"

    if [[ "$(readlink "${logdir}/current.raw" 2>/dev/null)" == "${raw_log}" ]]; then
        rm -f "${logdir}/current.raw"
    fi

    local count
    count=$(wc -l < "${buddy_log}" 2>/dev/null || echo 0)
    echo "Untapped session: ${tmux_session}"
    echo "Captured ${count} companion message(s) → ${buddy_log}"
}

do_status() {
    local found=false
    for meta_file in "${HOME}"/.claude/projects/*/logs/.tap-*.meta; do
        [[ -f "$meta_file" ]] || continue
        local session pid cwd blog started alive msg_count
        session=$(grep '^TMUX_SESSION=' "$meta_file" | cut -d= -f2)
        pid=$(grep '^WATCHER_PID=' "$meta_file" | cut -d= -f2)
        cwd=$(grep '^PANE_CWD=' "$meta_file" | cut -d= -f2)
        blog=$(grep '^BUDDY_LOG=' "$meta_file" | cut -d= -f2)
        started=$(grep '^STARTED=' "$meta_file" | cut -d= -f2-)
        alive="dead"
        kill -0 "$pid" 2>/dev/null && alive="active"
        msg_count=$([[ -f "$blog" ]] && wc -l < "$blog" 2>/dev/null || echo 0)
        echo "  ${session} (${alive}) — ${cwd} — ${msg_count} messages — since ${started}"
        found=true
    done
    if [[ "$found" == "false" ]]; then
        echo "No active taps."
    fi
}

# ── Script mode (new session) ─────────────────────────────────────────
do_script() {
    local CWD
    CWD="$(pwd)"
    local logdir
    logdir="$(derive_log_dir "$CWD")"
    local raw_log="${logdir}/session-${SESSION_ID}.raw"
    local buddy_log="${logdir}/buddy-${SESSION_ID}.log"

    mkdir -p "$logdir"
    ln -sf "$raw_log" "${logdir}/current.raw"

    # Start background extractor — stdout to /dev/null to avoid TUI overlay
    python3 "${SCRIPTS}/buddy-extract.py" --cwd "$CWD" watch "$raw_log" > /dev/null &
    local watcher_pid=$!

    cleanup() {
        kill "$watcher_pid" 2>/dev/null || true
        wait "$watcher_pid" 2>/dev/null || true
        python3 "${SCRIPTS}/buddy-extract.py" --cwd "$CWD" extract "$raw_log"
        echo ""
        echo "Session ended. Buddy messages: ${buddy_log}"
        local count
        count=$(wc -l < "$buddy_log" 2>/dev/null || echo 0)
        echo "Captured ${count} message(s)."
        if [[ "$(readlink "${logdir}/current.raw" 2>/dev/null)" == "$raw_log" ]]; then
            rm -f "${logdir}/current.raw"
        fi
    }
    trap cleanup EXIT

    echo "Claude Code + buddy logging (session: ${SESSION_ID})"
    echo "Project: ${CWD}"
    echo "Raw capture → ${raw_log}"
    echo "Buddy log → ${buddy_log}"
    echo ""
    echo "Companion messages auto-inject into Claude on your next prompt."
    echo ""

    script -q -a "$raw_log" -c "claude $*"
}

# ── Entrypoint ─────────────────────────────────────────────────────────
case "${1:-}" in
    --tmux)
        [[ -n "${2:-}" ]] || { echo "Usage: claude-log --tmux <session-name>"; exit 1; }
        do_tap "$2" true
        ;;
    --tap)
        [[ -n "${2:-}" ]] || { echo "Usage: claude-log --tap <session-name>"; exit 1; }
        do_tap "$2" false
        ;;
    --untap)
        [[ -n "${2:-}" ]] || { echo "Usage: claude-log --untap <session-name>"; exit 1; }
        do_untap "$2"
        ;;
    --status)
        do_status
        ;;
    --help|-h)
        echo "claude-log — Launch or tap into Claude Code with companion logging"
        echo ""
        echo "Usage:"
        echo "  claude-log                     New Claude session with logging"
        echo "  claude-log --tmux <session>    Tap into tmux session + attach"
        echo "  claude-log --tap <session>     Tap into tmux session (background)"
        echo "  claude-log --untap <session>   Stop tapping a tmux session"
        echo "  claude-log --status            Show active taps"
        echo ""
        echo "Messages auto-inject into Claude via UserPromptSubmit hook."
        echo "Manual inject: ! buddy-log --contribute"
        ;;
    *)
        do_script "$@"
        ;;
esac
