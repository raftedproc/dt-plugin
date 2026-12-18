#!/usr/bin/env python3
import csv
import html
import json
import re
import subprocess
import sys
from pathlib import Path

import markdown
import matplotlib

matplotlib.use("svg")
import matplotlib.pyplot as plt
from matplotlib.ticker import FuncFormatter, LogLocator, NullFormatter

matplotlib.rcParams["font.family"] = ["Lato", "DejaVu Sans"]

HERE = Path(__file__).resolve().parent
OUT = HERE / "out"
SURFACE = "#FBF5EA"
INK = "#3A2E26"
MUTED = "#7A6A5C"
GRID = "#E6D9C4"
SERIES = ["#C8611B", "#1F6FB2", "#6E8B3D", "#9B4F7A", "#A9821C"]

PAGE = "#F2E3CA"

CSS = """
@page { size: A4; margin: 14mm 14mm 16mm 14mm; }
html, body { background: %(page)s; -webkit-print-color-adjust: exact; print-color-adjust: exact; }
body { font-family: 'Lato', 'Noto Sans', sans-serif; color: #33271F; font-size: 11pt; line-height: 1.58;
       max-width: 182mm; margin: 0 auto; }
h1 { font-size: 27pt; color: #FFF6EA; margin: 0; line-height: 1.15; font-weight: 900; }
h2 { font-size: 16pt; font-weight: 900; color: #FFF6EA; background: #8A3F0E; padding: 3mm 5mm; border-radius: 6px;
     margin: 0 0 5mm 0; page-break-before: always; }
.cover h2 { page-break-before: avoid; page-break-after: avoid; background: none; color: #8A3F0E; padding: 0; margin: 7mm 0 2mm 0;
            border-bottom: 2px solid #D9A877; border-radius: 0; font-size: 15pt; }
h3 { font-size: 13pt; font-weight: 900; color: #8A3F0E; margin: 7mm 0 2mm 0; padding-left: 3mm;
     border-left: 4px solid #C8611B; page-break-after: avoid; }
h4 { font-size: 11pt; font-weight: 900; color: #5C3A1E; margin: 4mm 0 1mm 0; page-break-after: avoid; }
p { margin: 1.6mm 0 2.4mm 0; }
p, li { orphans: 3; widows: 3; }
li { margin: 0.8mm 0; }
strong { color: #6B2F08; font-weight: 900; }
a { color: #A04E14; text-decoration: none; }
code { font-family: 'DejaVu Sans Mono', monospace; font-size: 8.6pt; background: #E9D3B2; color: #4A2A12;
       padding: 0.2mm 1.2mm; border-radius: 3px; }
pre { background: #E9D3B2; padding: 3mm; border-radius: 4px; font-size: 8.5pt; white-space: pre-wrap; }
table { border-collapse: separate; border-spacing: 0; width: 100%%; margin: 3mm 0 4mm 0; font-size: 9.4pt;
        background: #FBF5EA; border-radius: 6px; overflow: hidden; box-shadow: 0 0 0 1px #DEC29C; }
tr { page-break-inside: avoid; }
th { background: #C8611B; color: #FFF8EE; text-align: left; padding: 1.8mm 2.4mm; font-weight: 900; }
td { padding: 1.5mm 2.4mm; border-top: 1px solid #EBD9BF; vertical-align: top; }
tr:nth-child(even) td { background: #F6EAD7; }
blockquote { margin: 3mm 0 4mm 0; padding: 2.6mm 4.5mm; background: #FFF7EA; border-left: 5px solid #C8611B;
             border-radius: 0 6px 6px 0; box-shadow: 0 0 0 1px #EBCFA8; page-break-inside: avoid; }
blockquote p { margin: 1mm 0; }
.warn { margin: 3mm 0 4mm 0; padding: 2.6mm 4.5mm; background: #FBE1D6; border: 2px solid #B3361B; border-left: 7px solid #B3361B;
        border-radius: 0 6px 6px 0; color: #4A1608; page-break-inside: avoid; }
.warn p { margin: 1mm 0; }
.warn strong:first-child { color: #B3361B; }
.cover-band { background: #8A3F0E; border-radius: 8px; padding: 9mm 8mm 7mm 8mm; margin-bottom: 5mm; }
.cover-band .sub { color: #F6D9B8; font-size: 12pt; margin-top: 3mm; font-weight: 700; }
.figure { margin: 4mm 0 5mm 0; text-align: center; page-break-inside: avoid; background: #FBF5EA;
          border-radius: 8px; padding: 3mm 3mm 2mm 3mm; box-shadow: 0 0 0 1px #E2C9A6; }
.figure img { width: 100%%; }
.figure .cap { color: #6E5E50; font-size: 9pt; margin-top: 1.5mm; text-align: left; }
.toc { columns: 2; column-gap: 8mm; padding-left: 5mm; }
.toc li { margin: 0.8mm 0; }
.placeholder { background: #FFF7EA; border: 1.5px dashed #C8611B; border-radius: 4px; padding: 0.3mm 1.5mm;
               color: #6E5E50; font-style: italic; }
""" % {"page": PAGE}


def read_csv(path):
    with open(path, newline="", encoding="utf-8") as handle:
        return list(csv.DictReader(handle))


def num(value):
    try:
        return float(value)
    except (TypeError, ValueError):
        return None


def tick(value, _pos=None):
    if value >= 1000:
        return "{:,.0f}".format(value).replace(",", " ")
    return "{:g}".format(value).replace(".", ",")


def plain_axes(ax):
    for axis in (ax.xaxis, ax.yaxis):
        if axis.get_scale() == "log":
            axis.set_major_locator(LogLocator(base=10, subs=(1.0, 2.0, 3.0, 5.0)))
            axis.set_major_formatter(FuncFormatter(tick))
            axis.set_minor_formatter(NullFormatter())
        elif type(axis.get_major_formatter()).__name__ == "ScalarFormatter":
            axis.set_major_formatter(FuncFormatter(tick))


def style_axes(ax, title, xlabel, ylabel, logy=False):
    ax.set_facecolor(SURFACE)
    for side in ("top", "right"):
        ax.spines[side].set_visible(False)
    for side in ("left", "bottom"):
        ax.spines[side].set_color(MUTED)
    ax.tick_params(colors=INK, labelsize=8)
    ax.grid(axis="y", color=GRID, linewidth=0.8)
    ax.set_axisbelow(True)
    ax.set_title(title, color=INK, fontsize=10.5, loc="left", pad=8)
    ax.set_xlabel(xlabel, color=MUTED, fontsize=8.5)
    ax.set_ylabel(ylabel, color=MUTED, fontsize=8.5)
    if logy:
        ax.set_yscale("log")
    plain_axes(ax)


def chart(spec):
    rows = read_csv(HERE / "data" / spec["file"])
    rows = [r for r in rows if all(r.get(k) not in (None, "") for k in spec.get("require", []))]
    if spec.get("only"):
        keep = spec["only"]
        rows = sorted((r for r in rows if r[spec["x"]] in keep), key=lambda r: keep.index(r[spec["x"]]))
    if spec.get("label"):
        for r in rows:
            r[spec["x"]] = spec["label"].format(**r)
    if spec.get("strip"):
        for r in rows:
            r[spec["x"]] = r[spec["x"]].replace(spec["strip"], "")
    fig, ax = plt.subplots(figsize=spec.get("size", (7.2, 3.4)))
    fig.patch.set_facecolor(SURFACE)
    kind = spec["kind"]
    x, y = spec["x"], spec["y"]
    series_key = spec.get("series")
    groups = {}
    for row in rows:
        groups.setdefault(row[series_key] if series_key else spec.get("label", y), []).append(row)
    order = spec.get("order") or list(groups)
    if kind == "hbar":
        labels = [r[x] for r in rows]
        values = [num(r[y]) for r in rows]
        colors = [SERIES[spec.get("color_of", {}).get(r.get(spec.get("color_by", "")), 0)] for r in rows]
        positions = range(len(labels))
        ax.barh(list(positions), values, color=colors, height=0.62)
        if spec.get("err_lo") and spec.get("err_hi"):
            lo = [v - num(r[spec["err_lo"]]) for v, r in zip(values, rows)]
            hi = [num(r[spec["err_hi"]]) - v for v, r in zip(values, rows)]
            ax.errorbar(values, list(positions), xerr=[lo, hi], fmt="none", ecolor=INK, elinewidth=0.9, capsize=2)
        if not spec.get("logx"):
            ax.set_xlim(0, max(v for v in values if v is not None) * 1.16)
        ax.set_yticks(list(positions))
        ax.set_yticklabels(labels)
        ax.invert_yaxis()
        tops = [num(r[spec["err_hi"]]) if spec.get("err_hi") else v for v, r in zip(values, rows)]
        for pos, value, top in zip(positions, values, tops):
            ax.text(top, pos, "  " + spec.get("fmt", "{:,.0f}").format(value).replace(",", "\u202f").replace(".", ","),
                    va="center", fontsize=7.5, color=INK)
        style_axes(ax, spec["title"], spec.get("xlabel", ""), spec.get("ylabel", ""))
        ax.grid(axis="y", visible=False)
        ax.grid(axis="x", color=GRID, linewidth=0.8)
        if spec.get("logx"):
            ax.set_xscale("log")
        plain_axes(ax)
    elif kind == "groupbar":
        cats = []
        for row in rows:
            if row[x] not in cats:
                cats.append(row[x])
        width = 0.8 / max(len(order), 1)
        for index, name in enumerate(order):
            data = {r[x]: num(r[y]) for r in groups.get(name, [])}
            xs = [i + (index - (len(order) - 1) / 2) * width for i in range(len(cats))]
            ax.bar(xs, [data.get(c) or 0 for c in cats], width=width * 0.92, color=SERIES[index % len(SERIES)],
                   label=spec.get("names", {}).get(name, name))
        ax.set_xticks(range(len(cats)))
        ax.set_xticklabels(cats, rotation=spec.get("rotate", 0), ha="right" if spec.get("rotate") else "center")
        style_axes(ax, spec["title"], spec.get("xlabel", ""), spec.get("ylabel", ""), spec.get("logy", False))
        ax.legend(frameon=False, fontsize=8, labelcolor=INK, ncol=2, loc="lower left", bbox_to_anchor=(0, 1.0))
        ax.set_title(spec["title"], color=INK, fontsize=10.5, loc="left", pad=34)
    else:
        for index, name in enumerate(order):
            points = sorted(((num(r[x]), num(r[y])) for r in groups.get(name, [])), key=lambda p: p[0])
            points = [p for p in points if p[0] is not None and p[1] is not None]
            if not points:
                continue
            ax.plot([p[0] for p in points], [p[1] for p in points], color=SERIES[index % len(SERIES)],
                    linewidth=2, marker="o", markersize=5, label=spec.get("names", {}).get(name, name))
        style_axes(ax, spec["title"], spec.get("xlabel", ""), spec.get("ylabel", ""), spec.get("logy", False))
        if spec.get("logx"):
            ax.set_xscale("log")
        plain_axes(ax)
        if len(order) > 1:
            ax.legend(frameon=False, fontsize=8, labelcolor=INK)
    fig.tight_layout()
    target = OUT / "charts" / (spec["id"] + ".svg")
    target.parent.mkdir(parents=True, exist_ok=True)
    fig.savefig(target, facecolor=SURFACE)
    plt.close(fig)
    return target


def figure_html(path, caption):
    return ('\n<div class="figure"><img src="%s"><div class="cap">%s</div></div>\n'
            % (path, html.escape(caption)))


LIST_ITEM = re.compile(r"^((?:> ?)*)\s*(?:[-*+]|\d+\.)\s")


def separate_lists(text):
    out = []
    fenced = False
    previous = ""
    for line in text.split("\n"):
        if line.lstrip("> ").startswith("```"):
            fenced = not fenced
        item = None if fenced else LIST_ITEM.match(line)
        if item and previous.strip("> \t") and not LIST_ITEM.match(previous) and not previous.lstrip("> ").startswith("|"):
            out.append(item.group(1).rstrip() if item.group(1) else "")
        out.append(line)
        previous = line
    return "\n".join(out)


def main():
    import diagrams

    config_path = Path(sys.argv[1]).resolve() if len(sys.argv) > 1 else HERE / "report.json"
    base = config_path.parent
    config = json.loads(config_path.read_text(encoding="utf-8"))
    OUT.mkdir(exist_ok=True)
    diagrams.write_all(OUT / "diagrams")
    specs = list(config.get("charts", []))
    for extra in sorted((HERE / "charts").glob("*.json")):
        specs += json.loads(extra.read_text(encoding="utf-8"))
    charts = {}
    for spec in specs:
        charts[spec["id"]] = (chart(spec), spec)
    captions = config.get("diagram_captions", {})

    def figure(match):
        target, spec = charts[match.group(1)]
        return figure_html("charts/" + target.name, spec.get("caption", ""))

    def diagram(match):
        name = match.group(1)
        if not (OUT / "diagrams" / (name + ".svg")).exists():
            return '\n<div class="placeholder">Схема «%s» добавляется.</div>\n' % html.escape(name)
        return figure_html("diagrams/%s.svg" % name, captions.get(name, ""))

    def insert(match):
        source = base / "inserts" / (match.group(1) + ".md")
        if source.exists():
            return source.read_text(encoding="utf-8").strip()
        return '<span class="placeholder">уточняется: проверка ещё идёт</span>'

    def expand(text):
        text = separate_lists(text)
        text = re.sub(r"^!> (.+)$", lambda m: '\n<div class="warn">%s</div>\n' % markdown.markdown(m.group(1)), text, flags=re.M)
        text = re.sub(r"\{\{([\w-]+)\}\}", insert, text)
        text = re.sub(r"<!--.*?-->", "", text, flags=re.S)
        text = re.sub(r"\{\{chart:([\w-]+)\}\}", figure, text)
        return re.sub(r"\{\{diagram:([\w-]+)\}\}", diagram, text)

    body = []
    headings = []
    for name in config["sections"]:
        text = expand((base / "sections" / (name + ".md")).read_text(encoding="utf-8"))
        rendered = markdown.markdown(text, extensions=["tables", "fenced_code", "sane_lists", "toc"])
        for anchor, title in re.findall(r'<h2 id="([^"]+)">(.*?)</h2>', rendered):
            headings.append((anchor, title))
        body.append(rendered)
    toc = ['<ol class="toc">'] + ['<li><a href="#%s">%s</a></li>' % h for h in headings] + ["</ol>"]
    cover = expand((base / "cover.md").read_text(encoding="utf-8"))
    title, _, rest = cover.partition("\n")
    subtitle, _, rest = rest.strip().partition("\n")
    band = ('<div class="cover-band"><h1>%s</h1><div class="sub">%s</div></div>'
            % (html.escape(title.lstrip("# ").strip()), html.escape(subtitle.strip("* ").strip())))
    page = ("<!DOCTYPE html><html lang=\"ru\"><head><meta charset=\"utf-8\"><title>%s</title><style>%s</style>"
            "</head><body><div class=\"cover\">%s%s%s</div>%s</body></html>"
            % (html.escape(config["title"]), CSS, band, markdown.markdown(rest, extensions=["tables", "sane_lists"]),
               "<h2>Содержание</h2>" + "\n".join(toc) if config.get("toc", True) else "", "\n".join(body)))
    (OUT / "report.html").write_text(page, encoding="utf-8")
    pdf = OUT / config.get("pdf", "report.pdf")
    subprocess.run(["google-chrome", "--headless", "--disable-gpu", "--no-pdf-header-footer",
                    "--print-to-pdf=%s" % pdf, (OUT / "report.html").as_uri()],
                   check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    print(pdf)
    return 0


if __name__ == "__main__":
    sys.exit(main())
