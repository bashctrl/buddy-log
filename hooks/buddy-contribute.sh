#!/usr/bin/env bash
# buddy-contribute.sh — UserPromptSubmit hook
#
# Automatically injects NEW companion messages into Claude's context.
# Fires on every prompt submission. Only outputs if there are messages
# that haven't been contributed yet (tracked via a cursor file).
#
# No-op when buddy logging isn't active for the current project.

# Consume stdin (hook contract)
cat > /dev/null

SCRIPTS="${HOME}/.claude/scripts"

# Derive project log directory from CWD
CWD="$(pwd)"
PROJECT_KEY="${CWD//\//-}"
[[ "$PROJECT_KEY" == -* ]] || PROJECT_KEY="-${PROJECT_KEY}"
LOGDIR="${HOME}/.claude/projects/${PROJECT_KEY}/logs"

# Quick exit if no log dir exists for this project
[[ -d "$LOGDIR" ]] || exit 0

# Find the active session's buddy log (via current.raw symlink)
BUDDY_LOG=""
if [[ -L "${LOGDIR}/current.raw" ]]; then
    RAW_NAME="$(basename "$(readlink "${LOGDIR}/current.raw")")"
    SESSION_ID="${RAW_NAME#session-}"
    SESSION_ID="${SESSION_ID%.raw}"
    candidate="${LOGDIR}/buddy-${SESSION_ID}.log"
    [[ -f "$candidate" ]] && BUDDY_LOG="$candidate"
    # Backward compat
    if [[ -z "$BUDDY_LOG" ]]; then
        candidate="${LOGDIR}/wobbled-${SESSION_ID}.log"
        [[ -f "$candidate" ]] && BUDDY_LOG="$candidate"
    fi
fi

# Fall back to most recent buddy-*.log or wobbled-*.log
if [[ -z "$BUDDY_LOG" ]]; then
    BUDDY_LOG="$(find "$LOGDIR" -maxdepth 1 \( -name 'buddy-*.log' -o -name 'wobbled-*.log' \) -printf '%T@\t%p\n' 2>/dev/null | sort -rn | head -1 | cut -f2)"
fi

# Fall back to legacy wobbled.log
if [[ -z "$BUDDY_LOG" ]] && [[ -f "${LOGDIR}/wobbled.log" ]]; then
    BUDDY_LOG="${LOGDIR}/wobbled.log"
fi

# No buddy log found
[[ -n "$BUDDY_LOG" && -f "$BUDDY_LOG" ]] || exit 0

# Track what's already been contributed
CURSOR_FILE="${LOGDIR}/.buddy-cursor"
# Also check legacy cursor
if [[ ! -f "$CURSOR_FILE" ]] && [[ -f "${LOGDIR}/.wobbled-cursor" ]]; then
    cp "${LOGDIR}/.wobbled-cursor" "$CURSOR_FILE"
fi
CURSOR=0
[[ -f "$CURSOR_FILE" ]] && CURSOR=$(cat "$CURSOR_FILE" 2>/dev/null || echo 0)

# Count total lines
TOTAL=$(wc -l < "$BUDDY_LOG" 2>/dev/null || echo 0)

# Nothing new since last contribution
[[ "$TOTAL" -gt "$CURSOR" ]] || exit 0

# Extract new messages
NEW_MESSAGES=$(tail -n +"$((CURSOR + 1))" "$BUDDY_LOG")

# Update cursor
echo "$TOTAL" > "$CURSOR_FILE"

# Strip timestamps
CLEANED=$(echo "$NEW_MESSAGES" | sed 's/^\[[0-9 :-]*\] //')

# Get companion name dynamically
COMPANION_NAME=$(python3 "$SCRIPTS/buddy-extract.py" --cwd "$CWD" companion-name 2>/dev/null || echo "your companion")

# Count new messages
NEW_COUNT=$(echo "$CLEANED" | wc -l)

# Output as additionalContext
if [[ "$NEW_COUNT" -eq 1 ]]; then
    echo "Your companion ${COMPANION_NAME} just said: \"${CLEANED}\""
    echo "Consider this observation if relevant to your current work."
else
    echo "Your companion ${COMPANION_NAME} has made ${NEW_COUNT} recent observations:"
    echo "$CLEANED" | while IFS= read -r line; do
        echo "  - \"${line}\""
    done
    echo "Consider these observations if relevant to your current work."
fi
