#!/usr/bin/env python3
"""Builds the docs site from README.md and docs/technical.md into zig-out/site.

Preview: python3 site/build.py && python3 -m http.server -d zig-out/site
"""

import html
import json
import posixpath
import re
import shutil
from pathlib import Path

import markdown

ROOT = Path(__file__).resolve().parent.parent
SITE = ROOT / "site"
OUT = ROOT / "zig-out" / "site"
GITHUB = "https://github.com/husseinAbdElaziz/djehuty"
README, REFERENCE = "README.md", "docs/technical.md"

HOME = "What is Djehuty"

# (group, pages). A page is (title, sections), and its folder is the slug of the title.
# INTRO is the text above the first section of the README.
INTRO = "Intro"
GROUPS = [
    ("", [
        (HOME, [(README, INTRO), (README, "Features")]),
        ("Quick start", [(README, "Installation"), (README, "Supported shells and systems")]),
        ("Keys and commands", [(README, "Usage")]),
    ]),
    ("Suggestions", [
        ("What it suggests", [(REFERENCE, "What it suggests")]),
        ("Ranking", [(REFERENCE, "Ranking")]),
        ("Commit messages", [(REFERENCE, "Commit messages")]),
        ("Branch names", [(REFERENCE, "Branch names")]),
        ("Project notes", [(REFERENCE, "Project notes")]),
    ]),
    ("AI and privacy", [
        ("AI providers", [(REFERENCE, "AI providers")]),
        ("Privacy and security", [(REFERENCE, "Privacy and security")]),
    ]),
    ("Setup", [
        ("Installation", [(REFERENCE, "Installation")]),
        ("Linux", [(REFERENCE, "Linux")]),
        ("Windows", [(REFERENCE, "Windows")]),
        ("bash", [(REFERENCE, "bash")]),
        ("Update and uninstall", [(README, "Updating and uninstalling"), (REFERENCE, "Uninstall")]),
    ]),
    ("Reference", [
        ("Command reference", [(REFERENCE, "Command reference")]),
        ("Configuration", [(REFERENCE, "Configuration")]),
        ("Troubleshooting", [(REFERENCE, "Troubleshooting")]),
    ]),
    ("Under the hood", [
        ("How it works", [(REFERENCE, "How it works")]),
        ("Performance", [(REFERENCE, "Performance")]),
        ("Limitations", [(REFERENCE, "Limitations")]),
        ("Development", [(REFERENCE, "Development")]),
    ]),
]
PAGES = [page for _, pages in GROUPS for page in pages]


def load(name):
    text = (ROOT / name).read_text(encoding="utf-8")
    sections = {title or INTRO: lines for title, lines in markdown.split_sections(text)}
    # The page has its own title and icon, and the badges are only for GitHub
    after_title = next(n for n, line in enumerate(sections[INTRO]) if line.startswith("# ")) + 1
    sections[INTRO] = [line for line in sections[INTRO][after_title:] if not line.startswith("[![")]
    return sections


SOURCES = {name: load(name) for name in (README, REFERENCE)}


def address(title, root=""):
    if title == HOME:
        return root or "./"
    return f"{root}{markdown.slug(title)}/"


def find_anchors():
    """Maps (file, anchor) to (page title, anchor on that page)."""
    found = {}
    for title, sections in PAGES:
        for n, (name, section) in enumerate(sections):
            if section not in SOURCES[name]:
                raise SystemExit(f'{name} has no section "{section}". Fix GROUPS in site/build.py')
            top = markdown.slug(section)
            found[name, top] = (title, top if n else "")
            for heading, _ in markdown.split_sections("\n".join(SOURCES[name][section]), "### "):
                if heading:
                    found[name, markdown.slug(heading)] = (title, markdown.slug(heading))
    for section in SOURCES[REFERENCE]:
        if section not in (INTRO, "Contents") and (REFERENCE, markdown.slug(section)) not in found:
            raise SystemExit(f'"{section}" is on no page. Add it to GROUPS in site/build.py')
    return found


ANCHORS = find_anchors()


def linker(name, root):
    """Links between our two files become links between pages. A broken one stops the build."""
    def link(target):
        if re.match(r"https?:", target):
            return target
        path, _, anchor = target.partition("#")
        path = posixpath.normpath(posixpath.join(posixpath.dirname(name), path)) if path else name
        if (path, anchor) in ANCHORS:
            title, anchor = ANCHORS[path, anchor]
            return address(title, root) + (f"#{anchor}" if anchor else "")
        if path in SOURCES or not (ROOT / path).exists():
            raise SystemExit(f"{name}: the site has no page for the link {target}")
        return f"{GITHUB}/blob/main/{path}"
    return link


def table(head, rows, link, ids):
    """Returns the table and its rows for the search. A row that starts with code can be linked to."""
    out, found = [], []
    for row in rows:
        shown = [markdown.inline(cell, link) for cell in row]
        anchor = markdown.slug(re.sub(r"[ ._/]+", "-", markdown.plain(shown[0]))).strip("-")
        named = shown[0].startswith("<code>") and anchor and anchor not in ids
        if named:
            ids.add(anchor)
        found.append((anchor if named else "", markdown.plain(shown[0]), " · ".join(filter(None, map(markdown.plain, shown[1:])))))
        columns = "".join(
            f'<td data-label="{html.escape(title)}">{cell}</td>' for title, cell in zip(head, shown)
        )
        # A name alone in its cell, like a setting, is easier to read without the grey box
        if re.fullmatch(r"<code>[^<]*</code>", shown[0]):
            columns = columns.replace("<td", '<td class="name"', 1)
        out.append(f'<tr id="{anchor}">{columns}</tr>' if named else f"<tr>{columns}</tr>")
    titles = "".join(f'<th scope="col">{markdown.inline(title, link)}</th>' for title in head)
    return f"<table><thead><tr>{titles}</tr></thead><tbody>{''.join(out)}</tbody></table>", found


def build_page(title, sections, root):
    """Returns the HTML, the headings for the sidebar, and the entries for the search."""
    page = address(title)
    out, toc, ids = [], [], set()
    entries = [{"title": title, "page": "", "url": page, "text": "", "kind": "page"}]
    for n, (name, section) in enumerate(sections):
        link = linker(name, root)
        lines = SOURCES[name][section]
        if n:
            lines = [f"## {section}", *lines]
        for kind, *value in markdown.blocks(lines, link):
            if kind == "heading":
                # The page title is the h1. In its own section a ### is one step below that.
                level = value[0] if n else value[0] - 1
                anchor, text = markdown.slug(value[1]), markdown.inline(value[1], link)
                ids.add(anchor)
                if level == 2:
                    toc.append((anchor, text))
                out.append(f'<h{level} id="{anchor}">{text}<a class="anchor" href="#{anchor}" aria-label="Link to this section">#</a></h{level}>')
                entries.append({"title": markdown.plain(text), "page": title, "url": f"{page}#{anchor}", "text": "", "kind": "section"})
            elif kind == "table":
                section_entry = entries[-1]
                markup, rows = table(*value, link, ids)
                out.append(markup)
                found = []
                for anchor, first, rest in rows:
                    if anchor:
                        found.append({"title": first, "page": title, "url": f"{page}#{anchor}", "text": rest, "kind": "row"})
                    else:
                        section_entry["text"] += f" {first}: {rest}"
                # Text after the table still belongs to the section, so keep that one last
                entries[-1:] = [*found, section_entry]
            else:
                out.append(value[0])
                entries[-1]["text"] += " " + markdown.plain(value[0])
    return "".join(out), toc, entries


def fill(template, **values):
    return re.sub(r"\{\{(\w+)\}\}", lambda m: values[m[1]], template)


def sidebar(current, toc, root):
    out = []
    for group, pages in GROUPS:
        links = ""
        for title, _ in pages:
            here = title == current
            links += f'<li><a href="{address(title, root)}"{" aria-current=page" if here else ""}>{title}</a>'
            # The open page also lists its sections
            if here and len(toc) > 1:
                links += "<ul>" + "".join(f'<li><a href="#{anchor}">{text}</a></li>' for anchor, text in toc) + "</ul>"
            links += "</li>"
        out.append((f"<h2>{group}</h2>" if group else "") + f"<ul>{links}</ul>")
    return "".join(out)


def neighbour(n, name, label, root):
    if not 0 <= n < len(PAGES):
        return ""
    title = PAGES[n][0]
    return f'<a class="{name}" rel="{name}" href="{address(title, root)}"><small>{label}</small>{title}</a>'


def main():
    shutil.rmtree(OUT, ignore_errors=True)
    OUT.mkdir(parents=True)
    template = (SITE / "page.html").read_text(encoding="utf-8")

    entries = []
    for n, (title, sections) in enumerate(PAGES):
        root = "" if title == HOME else "../"
        content, toc, found = build_page(title, sections, root)
        entries += found
        first = re.search(r"<p>(.+?)</p>", content)
        folder = OUT / address(title)
        folder.mkdir(exist_ok=True)
        (folder / "index.html").write_text(fill(
            template,
            root=root,
            home=address(HOME, root),
            github=GITHUB,
            title=title,
            description=html.escape(markdown.plain(first[1])[:160] if first else title),
            sidebar=sidebar(title, toc, root),
            icon='<img class="icon" src="icon.png" alt="" width="88" height="88">' if title == HOME else "",
            content=content,
            previous=neighbour(n - 1, "prev", "Previous", root),
            next=neighbour(n + 1, "next", "Next", root),
            source=f"{GITHUB}/edit/main/{sections[0][0]}",
        ), encoding="utf-8")

    for entry in entries:
        entry["text"] = entry["text"].strip()
    (OUT / "search.json").write_text(json.dumps(entries, ensure_ascii=False), encoding="utf-8")
    for name in ("style.css", "app.js", "icon-small.png"):
        shutil.copy(SITE / name, OUT)
    shutil.copy(ROOT / "docs" / "icon.png", OUT)
    print(f"{len(PAGES)} pages, {len(entries)} search entries in {OUT.relative_to(ROOT)}")


if __name__ == "__main__":
    main()
