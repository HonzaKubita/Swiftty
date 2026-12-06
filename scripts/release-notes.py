#!/usr/bin/env python3
"""The notes of one version, from RELEASE_NOTES.md.

    release-notes.py 0.4.0          the version's section, as Markdown (for the GitHub release)
    release-notes.py 0.4.0 --html   the same as HTML (for the update window)

Exits with an error when the version has no section: a release needs its notes."""
import html
import pathlib
import re
import sys


def section(version: str) -> str:
    text = (pathlib.Path(__file__).resolve().parent.parent / "RELEASE_NOTES.md").read_text()
    lines, found = [], False
    for line in text.splitlines():
        heading = re.match(r"^## +v?(\S+)\s*$", line)
        if heading:
            if found:
                break
            found = heading.group(1) == version
            continue
        if found:
            lines.append(line)
    if not found or not "".join(lines).strip():
        sys.exit(f"RELEASE_NOTES.md has no notes for {version}: add a '## {version}' section first")
    return "\n".join(lines).strip() + "\n"


def inline(text: str) -> str:
    # Code spans are taken out first and put back last: what is inside one is not Markdown,
    # so a * or _ in it must neither start nor end emphasis. In their place stands a
    # number between two NUL characters, which no text has.
    spans = []

    def set_aside(match: re.Match) -> str:
        spans.append("<code>" + html.escape(match.group(1), quote=False) + "</code>")
        return f"\0{len(spans) - 1}\0"

    text = re.sub(r"`([^`]+)`", set_aside, text.replace("\0", ""))
    text = html.escape(text, quote=False)
    text = re.sub(r"\*\*([^*]+)\*\*", r"<strong>\1</strong>", text)
    text = re.sub(r"(?<![*\w])[*_]([^*_]+)[*_](?![*\w])", r"<em>\1</em>", text)
    text = re.sub(r"\[([^\]]+)\]\((https?://[^)\s]+)\)", r'<a href="\2">\1</a>', text)
    return re.sub(r"\0(\d+)\0", lambda match: spans[int(match.group(1))], text)


def as_html(markdown: str) -> str:
    out, in_list = [], False
    for line in markdown.splitlines():
        item = re.match(r"^\s*[-*] +(.*)", line)
        if item:
            if not in_list:
                out.append("<ul>")
                in_list = True
            out.append(f"<li>{inline(item.group(1))}</li>")
            continue
        if in_list:
            out.append("</ul>")
            in_list = False
        heading = re.match(r"^(#{3,6}) +(.*)", line)
        if heading:
            out.append(f"<h3>{inline(heading.group(2))}</h3>")
        elif line.strip():
            out.append(f"<p>{inline(line.strip())}</p>")
    if in_list:
        out.append("</ul>")
    style = "<style>body{font:13px -apple-system;margin:12px}h3{font-size:13px;margin:14px 0 4px}ul{padding-left:20px;margin:4px 0}li{margin:3px 0}code{font:12px ui-monospace,Menlo}</style>"
    return style + "\n" + "\n".join(out) + "\n"


if __name__ == "__main__":
    if len(sys.argv) < 2:
        sys.exit(__doc__)
    notes = section(sys.argv[1])
    sys.stdout.write(as_html(notes) if "--html" in sys.argv[2:] else notes)
