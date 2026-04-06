#!/usr/bin/env bash
# buddy-log — View and contribute captured companion messages
#
# Logs are session-specific, stored per-project under ~/.claude/projects/.
#
# Usage:
#   buddy-log                 # This session's messages
#   buddy-log --today         # All of today's messages
#   buddy-log --all           # All messages for this project
#   buddy-log --contribute    # Inject last message into Claude (use with !)
#   buddy-log --contribute -n 3  # Inject last 3 messages
#   buddy-log --tail          # Follow new messages in real-time

set -euo pipefail

SCRIPTS="${HOME}/.claude/scripts"
CWD="$(pwd)"

case "${1:-}" in
    --contribute)
        shift
        python3 "$SCRIPTS/buddy-extract.py" --cwd "$CWD" contribute "$@"
        ;;
    --all)
        python3 "$SCRIPTS/buddy-extract.py" --cwd "$CWD" show
        ;;
    --today)
        python3 "$SCRIPTS/buddy-extract.py" --cwd "$CWD" today
        ;;
    --tail)
        PROJECT_KEY="${CWD//\//-}"
        [[ "$PROJECT_KEY" == -* ]] || PROJECT_KEY="-${PROJECT_KEY}"
        LOGDIR="${HOME}/.claude/projects/${PROJECT_KEY}/logs"
        LATEST=$(ls -t "${LOGDIR}"/buddy-*.log "${LOGDIR}"/wobbled-*.log 2>/dev/null | head -1)
        if [[ -n "$LATEST" ]]; then
            tail -f "$LATEST"
        else
            echo "No buddy log yet. Start a session with: claude-log"
        fi
        ;;
    "")
        python3 "$SCRIPTS/buddy-extract.py" --cwd "$CWD" session
        ;;
    *)
        echo "Usage: buddy-log [--all|--today|--tail|--contribute [-n N]]"
        echo ""
        echo "Commands:"
        echo "  (default)       Show current session's messages"
        echo "  --today         Show all of today's messages"
        echo "  --all           Show all messages for this project"
        echo "  --contribute    Output last message for injection into Claude"
        echo "                  Use: ! buddy-log --contribute"
        echo "  --contribute -n 3  Inject last 3 messages"
        echo "  --tail          Follow new messages in real-time"
        ;;
esac
