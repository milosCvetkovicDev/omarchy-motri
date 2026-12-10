#!/usr/bin/python3
"""List QML Text-like elements that do not set textFormat: Text.PlainText.

An element without textFormat defaults to AutoText (rich text when the string looks like markup);
RichText, StyledText and MarkdownText render markup too. Only an uncommented
`textFormat: Text.PlainText` counts.

Usage: qml-textformat-audit.py <dir> [<dir> ...]
Prints "MISSING <file>:<line>" per element and one summary line per directory; exit status 1
when anything is missing. Read-only. Based on the audit in section 4 of
https://github.com/wbso-ai/omarchy-plugin-security-skill/blob/main/SKILL.md
Known limit: braces inside strings or comments can confuse the element boundary.
"""
import os
import re
import sys

PATTERN = re.compile(r'\b(Text|Label|TextEdit|StyledText|TextInput)\s*\{')
PLAIN = re.compile(r'^\s*textFormat\s*:\s*Text\.PlainText\s*(//.*)?$')
BLOCK_COMMENT = re.compile(r'/\*.*?\*/', re.S)


def blank_block_comments(src):
    # Keep line numbers: replace each block comment with as many newlines as it spans
    return BLOCK_COMMENT.sub(lambda m: '\n' * m.group(0).count('\n'), src)


def audit_file(path):
    with open(path, encoding="utf-8", errors="replace") as fh:
        src = blank_block_comments(fh.read())
    total = 0
    missing = []
    for m in PATTERN.finditer(src):
        total += 1
        i, depth = m.end(), 1
        # Only the element's own lines count (depth 1): a child that sets textFormat does not
        # make its parent Text safe. Newlines are kept at every depth so lines stay separate.
        own = []
        while i < len(src) and depth:
            c = src[i]
            if c == '{':
                depth += 1
            elif c == '}':
                depth -= 1
            elif depth == 1 or c == '\n':
                own.append(c)
            i += 1
        body = ''.join(own)
        if not any(PLAIN.match(line) for line in body.splitlines()):
            missing.append(src[:m.start()].count('\n') + 1)
    return total, missing


def main(dirs):
    any_missing = False
    for root in dirs:
        total = 0
        miss = 0
        for base, subdirs, files in os.walk(root):
            subdirs[:] = [d for d in subdirs if d != '.git']
            for name in sorted(files):
                if not name.endswith('.qml'):
                    continue
                path = os.path.join(base, name)
                t, m = audit_file(path)
                total += t
                miss += len(m)
                for line in m:
                    print(f"MISSING {path}:{line}")
        print(f"SUMMARY {root}: {total} text elements, {miss} without textFormat: Text.PlainText")
        any_missing = any_missing or miss > 0
    return 1 if any_missing else 0


if __name__ == '__main__':
    if len(sys.argv) < 2:
        sys.exit("usage: qml-textformat-audit.py <dir> [<dir> ...]")
    sys.exit(main(sys.argv[1:]))
