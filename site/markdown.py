"""Turns the Markdown of our docs into HTML. It knows only what the docs use and stops at the rest."""

import html
import re

INLINE = re.compile(
    r"(?P<ticks>`+)(?P<code>.+?)(?<!`)(?P=ticks)(?!`)"
    r"|\*\*(?P<bold>.+?)\*\*"
    r"|\[(?P<label>(?:`[^`]*`|[^\]])+)\]\((?P<target>[^)]+)\)"
)
# Runs on escaped text, so && is &amp;&amp;
TOKEN = re.compile(
    r"(?P<comment>(?:^|(?<=\s\s))#.*)"
    r"|(?P<string>\"[^\"\n]*\"|'[^'\n]*')"
    r"|(?P<command>(?:^|(?<=\| )|(?<=&amp;&amp; ))[\w./-]+(?=\s|$))"
    r"|(?P<flag>(?<=\s)--?[A-Za-z][\w-]*)",
    re.M,
)
ITEM = re.compile(r"(- |\d+\. )")
UNKNOWN = re.compile(r"<|>|!\[|# |\* |\+ |---")


def slug(text):
    # Same rules as GitHub, so a link works in both places
    return re.sub(r"[^\w\- ]", "", text.strip().lower()).replace(" ", "-")


def plain(markup):
    return " ".join(html.unescape(re.sub(r"<[^>]+>", "", markup)).split())


def split_sections(text, mark="## "):
    """Yields (title, lines) for each heading. The part above the first one has the title None."""
    title, lines, fenced = None, [], False
    for line in text.splitlines():
        if line.lstrip().startswith("```"):
            fenced = not fenced
        if not fenced and line.startswith(mark):
            yield title, lines
            title, lines = line[len(mark):], []
        else:
            lines.append(line)
    yield title, lines


def inline(text, link):
    out, at = [], 0
    for m in INLINE.finditer(text):
        out.append(html.escape(text[at:m.start()], quote=False))
        at = m.end()
        if m["code"]:
            code = m["code"]
            # `` ` `` is a backtick between two spaces
            if "`" in code:
                code = code.strip()
            out.append(f"<code>{html.escape(code, quote=False)}</code>")
        elif m["bold"]:
            out.append(f"<strong>{inline(m['bold'], link)}</strong>")
        else:
            out.append(f'<a href="{html.escape(link(m["target"]))}">{inline(m["label"], link)}</a>')
    out.append(html.escape(text[at:], quote=False))
    return "".join(out)


def terminal(text):
    """Colors an example of the prompt: the text after the cursor, and the menu under it."""
    out = []
    for line in text.split("\n"):
        line = html.escape(line, quote=False)
        if "❯" in line:
            path, rest = line.split("❯", 1)
            typed, cursor, ghost = rest.partition("│")
            line = f'<span class="path">{path}</span><span class="sign">❯</span>{typed}'
            if cursor:
                line += f'<span class="cursor">│</span><span class="ghost">{ghost}</span>'
        elif m := re.fullmatch(r"(\s+)(\S)( .+?)(\s{2,}.+)?", line):
            line = f'{m[1]}<span class="icon-sign">{m[2]}</span>{m[3]}<span class="ghost">{m[4] or ""}</span>'
        out.append(line)
    return '<pre class="terminal"><code>' + "\n".join(out) + "</code></pre>"


def code(language, text):
    if "❯" in text:
        return terminal(text)
    if not language:
        return f'<pre><code>{html.escape(text, quote=False)}</code></pre>'
    markup = TOKEN.sub(lambda m: f'<span class="{m.lastgroup}">{m[0]}</span>', html.escape(text, quote=False))
    # Lines with a comment are examples to choose from (update, uninstall), so nobody should copy them all
    kind = "" if 'class="comment"' in markup else ' class="copy"'
    return f"<pre{kind}><code>{markup}</code></pre>"


def cells(row):
    return [c.strip().replace("\\|", "|") for c in re.split(r"(?<!\\)\|", row.strip())[1:-1]]


def indent(line):
    return len(line) - len(line.lstrip())


def blocks(lines, link, tight=False):
    """Yields ("heading", level, text), ("table", head, rows) or ("html", markup)."""
    i = 0
    while i < len(lines):
        line = lines[i]
        i += 1
        if not line.strip():
            continue
        if line.startswith("```"):
            end = lines.index("```", i)
            yield "html", code(line[3:].strip(), "\n".join(lines[i:end]))
            i = end + 1
        elif m := re.match(r"(#{2,4}) (.+)", line):
            yield "heading", len(m[1]), m[2]
        elif line.startswith("|"):
            rows = [cells(line)]
            while i < len(lines) and lines[i].startswith("|"):
                rows.append(cells(lines[i]))
                i += 1
            yield "table", rows[0], rows[2:]
        elif m := ITEM.match(line):
            tag, items = ("ul" if m[1] == "- " else "ol"), []
            i -= 1
            while i < len(lines) and (m := ITEM.match(lines[i])):
                width, item = len(m[1]), [lines[i][len(m[1]):]]
                i += 1
                while i < len(lines) and (indent(lines[i]) >= width or not lines[i].strip()):
                    item.append(lines[i][width:])
                    i += 1
                loose = any(not part.strip() for part in "\n".join(item).rstrip().split("\n"))
                items.append(f"<li>{render(item, link, tight=not loose)}</li>")
            yield "html", f"<{tag}>{''.join(items)}</{tag}>"
        elif line == "<details>":
            end = lines.index("</details>", i)
            summary = re.fullmatch(r"<summary>(.+)</summary>", lines[i])[1]
            body = render(lines[i + 1:end], link)
            yield "html", f"<details><summary>{inline(summary, link)}</summary>{body}</details>"
            i = end + 1
        elif UNKNOWN.match(line):
            raise SystemExit(f"site/markdown.py can't show this line yet: {line}")
        else:
            text = [line]
            while i < len(lines) and lines[i].strip() and not re.match(r"- |\d+\. |```|\||#", lines[i]):
                text.append(lines[i])
                i += 1
            markup = inline(" ".join(text), link)
            yield "html", markup if tight else f"<p>{markup}</p>"


def render(lines, link, tight=False):
    out = []
    for kind, *value in blocks(lines, link, tight):
        if kind != "html":
            raise SystemExit(f"site/markdown.py can't show a {kind} inside a list")
        out.append(value[0])
    return "".join(out)
