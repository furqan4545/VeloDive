#!/usr/bin/env python3
"""Prints VeloDive's three model prompts (understanding, planning, memory summary) from the source,
so docs/what-qwen-is-told.md can be checked against the code."""
import re, os
root = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..")
def swift_string(path, name):
    src = open(os.path.join(root, path)).read()
    m = re.search(r'static let ' + name + r' = """\n(.*?)\n    """', src, re.S)
    t = re.sub(r'\\\n\s*', '', m.group(1))
    return '\n'.join(l[4:] if l.startswith('    ') else l for l in t.split('\n'))
for title, path, name in [("Understanding", "Sources/VeloDiveBrain/Understand.swift", "system"),
                          ("Planning", "Sources/VeloDiveBrain/TaskPlan.swift", "system"),
                          ("Memory summary", "Sources/VeloDiveBrain/Memory.swift", "summarySystem")]:
    print(f"===== {title} ({path}) =====\n{swift_string(path, name)}\n")
