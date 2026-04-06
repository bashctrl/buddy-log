#!/usr/bin/env python3
"""Extract companion speech bubble messages from Claude Code terminal capture.

Claude Code's /buddy companion speaks via ink Box components with
borderStyle:"round" (Unicode box-drawing: ╭ ─ ╮ │ ╰ ╯), text wrapped
at 30 chars, max box width 34.

Logs are stored per-project under ~/.claude/projects/<project>/logs/.
"""

import argparse
import json
import re
import sys
import time
from pathlib import Path
from datetime import datetime

ANSI_RE = re.compile(r'''
    \x1b
    (?:
        \[[\d;]*[a-zA-Z]  |
        \][^\x07]*\x07     |
        [()][AB012]        |
        \[[\?]?\d+[hl]    |
        [>=<]              |
        \[\d*[ABCDJK]     |
        \[\d+;\d+[Hf]     |
        \[\??\d+[a-z]
    )
    | \x0f | \x0e | \r
''', re.VERBOSE)


def project_log_dir(cwd: str | None = None) -> Path:
    """Derive the project log directory using Claude Code's path convention."""
    cwd = cwd or str(Path.cwd())
    project_key = cwd.replace('/', '-')
    if not project_key.startswith('-'):
        project_key = '-' + project_key
    return Path.home() / '.claude' / 'projects' / project_key / 'logs'


def get_companion_info(cwd: str | None = None) -> tuple[str, str]:
    """Detect the companion name and species from session JSONL files.

    Scans the project's session files for companion_intro attachments.
    Returns (name, species) or ("your companion", "") if not found.
    """
    cwd = cwd or str(Path.cwd())
    project_key = cwd.replace('/', '-')
    if not project_key.startswith('-'):
        project_key = '-' + project_key
    project_dir = Path.home() / '.claude' / 'projects' / project_key

    # Search session files, newest first
    jsonl_files = sorted(project_dir.glob('*.jsonl'), key=lambda p: p.stat().st_mtime, reverse=True)
    for jsonl in jsonl_files[:10]:
        try:
            for line in jsonl.open():
                obj = json.loads(line)
                att = obj.get('attachment', {})
                if isinstance(att, dict) and att.get('type') == 'companion_intro':
                    return att.get('name', 'your companion'), att.get('species', '')
        except (json.JSONDecodeError, OSError):
            continue

    # Fall back: search all projects
    projects_dir = Path.home() / '.claude' / 'projects'
    if projects_dir.exists():
        all_jsonl = sorted(projects_dir.glob('*/*.jsonl'), key=lambda p: p.stat().st_mtime, reverse=True)
        for jsonl in all_jsonl[:20]:
            try:
                for line in jsonl.open():
                    obj = json.loads(line)
                    att = obj.get('attachment', {})
                    if isinstance(att, dict) and att.get('type') == 'companion_intro':
                        return att.get('name', 'your companion'), att.get('species', '')
            except (json.JSONDecodeError, OSError):
                continue

    return 'your companion', ''


def strip_ansi(text: str) -> str:
    return ANSI_RE.sub('', text)


def extract_bubble_messages(text: str) -> list[str]:
    """Extract text content from ink round-border boxes."""
    clean = strip_ansi(text)
    messages = []
    lines = clean.split('\n')
    in_bubble = False
    current_msg_lines = []

    for line in lines:
        stripped = line.strip()
        if '╭' in stripped and '╮' in stripped and '─' in stripped:
            in_bubble = True
            current_msg_lines = []
            continue
        if in_bubble and '╰' in stripped and '╯' in stripped:
            in_bubble = False
            if current_msg_lines:
                msg = ' '.join(current_msg_lines).strip()
                if msg:
                    messages.append(msg)
            current_msg_lines = []
            continue
        if in_bubble and '│' in stripped:
            parts = stripped.split('│')
            if len(parts) >= 3:
                content = '│'.join(parts[1:-1]).strip()
                if content:
                    current_msg_lines.append(content)
            elif len(parts) == 2:
                content = parts[1].strip()
                if content:
                    current_msg_lines.append(content)

    return messages


def deduplicate_sequential(messages: list[str]) -> list[str]:
    """Remove consecutive duplicate messages (ink re-render artifacts)."""
    if not messages:
        return []
    result = [messages[0]]
    for msg in messages[1:]:
        if msg != result[-1]:
            result.append(msg)
    return result


def is_companion_bubble(msg: str) -> bool:
    """Filter out non-companion bubbles (UI elements, prompts)."""
    if len(msg) < 3:
        return False
    if msg in ('Yes, I trust this folder', 'No, exit', 'Enter to confirm'):
        return False
    if re.match(r'^\d+\.\s', msg):
        return False
    if msg.startswith('❯') or msg.startswith('›'):
        return False
    if len(msg) > 200:
        return False
    return True


def get_session_log(log_dir: Path) -> Path:
    """Get the buddy log for the current session (identified by symlink)."""
    current_raw = log_dir / 'current.raw'
    if current_raw.is_symlink():
        raw_name = current_raw.resolve().name
        session_id = raw_name.replace('session-', '').replace('.raw', '')
        return log_dir / f'buddy-{session_id}.log'
    return log_dir / 'buddy.log'


def get_all_buddy_logs(log_dir: Path) -> list[Path]:
    """Get all buddy log files in the project, newest first."""
    logs = sorted(log_dir.glob('buddy-*.log'), reverse=True)
    # Backward compat: also pick up legacy wobbled-*.log files
    legacy_wobbled = sorted(log_dir.glob('wobbled-*.log'), reverse=True)
    logs.extend(legacy_wobbled)
    legacy = log_dir / 'wobbled.log'
    if legacy.exists() and legacy not in logs:
        logs.append(legacy)
    return logs


def watch_and_extract(raw_log: str, output_log: str, follow: bool = False):
    """Extract companion messages from raw log, optionally following."""
    seen: set[str] = set()

    output_path = Path(output_log)
    if output_path.exists():
        for line in output_path.read_text().splitlines():
            match = re.match(r'^\[[\d\s:-]+\]\s*(.*)', line)
            if match:
                seen.add(match.group(1))

    last_pos = 0
    raw_path = Path(raw_log)

    while True:
        if not raw_path.exists():
            if not follow:
                return
            time.sleep(2)
            continue

        size = raw_path.stat().st_size
        if size <= last_pos:
            if not follow:
                return
            time.sleep(2)
            continue

        with open(raw_path, 'r', errors='replace') as f:
            f.seek(last_pos)
            chunk = f.read()
            last_pos = f.tell()

        messages = extract_bubble_messages(chunk)
        messages = deduplicate_sequential(messages)

        for msg in messages:
            if msg not in seen and is_companion_bubble(msg):
                seen.add(msg)
                timestamp = datetime.now().strftime('%Y-%m-%d %H:%M:%S')
                entry = f'[{timestamp}] {msg}'
                output_path.parent.mkdir(parents=True, exist_ok=True)
                with open(output_log, 'a') as f:
                    f.write(entry + '\n')
                # Also print to stdout for non-background usage
                print(entry, flush=True)

        if not follow:
            return
        time.sleep(2)


def cmd_companion_name(cwd: str | None = None):
    """Output the companion's name."""
    name, species = get_companion_info(cwd)
    print(name)


def cmd_contribute(log_dir: Path, count: int = 1, cwd: str | None = None):
    """Output the last N buddy messages formatted for injection into Claude."""
    name, _ = get_companion_info(cwd)
    session_log = get_session_log(log_dir)
    lines: list[str] = []

    if session_log.exists():
        lines = session_log.read_text().strip().splitlines()

    if not lines:
        for log in get_all_buddy_logs(log_dir):
            lines = log.read_text().strip().splitlines()
            if lines:
                break

    if not lines:
        print(f'No {name} messages captured in this session.', file=sys.stderr)
        sys.exit(1)

    selected = lines[-count:]
    cleaned = []
    for line in selected:
        match = re.match(r'^\[[\d\s:-]+\]\s*(.*)', line)
        cleaned.append(match.group(1) if match else line)

    if len(cleaned) == 1:
        print(f'{name} said: "{cleaned[0]}"')
        print()
        print(f'Please consider this insight from my companion {name} and incorporate it into your response or approach.')
    else:
        print(f'{name} said the following:')
        for msg in cleaned:
            print(f'  - "{msg}"')
        print()
        print(f'Please consider these insights from my companion {name} and incorporate them into your response or approach.')


def cmd_show(log_dir: Path, session_only: bool = True, cwd: str | None = None):
    """Show captured messages."""
    name, _ = get_companion_info(cwd)
    if session_only:
        log = get_session_log(log_dir)
        if log.exists():
            print(log.read_text(), end='')
        else:
            print(f'No {name} messages in this session.')
    else:
        for log in get_all_buddy_logs(log_dir):
            print(log.read_text(), end='')


def cmd_today(log_dir: Path, cwd: str | None = None):
    """Show today's messages across all sessions."""
    name, _ = get_companion_info(cwd)
    today = datetime.now().strftime('%Y-%m-%d')
    found = False
    for log in get_all_buddy_logs(log_dir):
        for line in log.read_text().splitlines():
            if line.startswith(f'[{today}'):
                print(line)
                found = True
    if not found:
        print(f'No {name} messages today.')


def main():
    parser = argparse.ArgumentParser(description='Claude Code companion message extractor')
    parser.add_argument('--cwd', help='Working directory (for project path derivation)')
    sub = parser.add_subparsers(dest='command')

    sub.add_parser('watch', help='Watch raw log for new messages (used by claude-log)')
    sub.add_parser('extract', help='One-shot extraction from raw log')
    sub.add_parser('show', help='Show all captured messages for this project')
    sub.add_parser('session', help='Show messages from current session only')
    sub.add_parser('today', help="Show today's messages")
    sub.add_parser('companion-name', help='Print the companion name')

    contribute_p = sub.add_parser('contribute', help='Output last message(s) for injection into Claude')
    contribute_p.add_argument('-n', type=int, default=1, help='Number of recent messages (default: 1)')

    for name in ('watch', 'extract'):
        sub.choices[name].add_argument('raw_log', nargs='?', help='Path to raw terminal log')

    args = parser.parse_args()
    log_dir = project_log_dir(args.cwd)
    session_log = get_session_log(log_dir)

    if args.command == 'watch':
        raw = args.raw_log or str(log_dir / 'current.raw')
        raw_path = Path(raw)
        if raw_path.is_symlink():
            raw = str(raw_path.resolve())
        print(f'Watching {raw} for companion messages...', file=sys.stderr, flush=True)
        watch_and_extract(raw, str(session_log), follow=True)
    elif args.command == 'extract':
        raw = args.raw_log or str(log_dir / 'current.raw')
        raw_path = Path(raw)
        if raw_path.is_symlink():
            raw = str(raw_path.resolve())
        watch_and_extract(raw, str(session_log), follow=False)
    elif args.command == 'show':
        cmd_show(log_dir, session_only=False, cwd=args.cwd)
    elif args.command == 'session':
        cmd_show(log_dir, session_only=True, cwd=args.cwd)
    elif args.command == 'today':
        cmd_today(log_dir, cwd=args.cwd)
    elif args.command == 'contribute':
        cmd_contribute(log_dir, count=args.n, cwd=args.cwd)
    elif args.command == 'companion-name':
        cmd_companion_name(args.cwd)
    else:
        cmd_show(log_dir, session_only=True, cwd=args.cwd)


if __name__ == '__main__':
    main()
