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

HERE = Path(__file__).resolve().parent
OUT = HERE / "out"
SURFACE = "#FBF5EA"
INK = "#3A2E26"
MUTED = "#7A6A5C"
GRID = "#E6D9C4"
SERIES = ["#C8611B", "#1F6FB2", "#6E8B3D", "#9B4F7A", "#A9821C"]

CSS = """
@page { size: A4; margin: 16mm 15mm 18mm 15mm; background: %(surface)s; }
html { background: %(surface)s; }
body { font-family: 'Noto Sans', 'DejaVu Sans', sans-serif; color: %(ink)s; background: %(surface)s;
       font-size: 10.5pt; line-height: 1.5; max-width: 180mm; margin: 0 auto; }
h1 { font-size: 22pt; color: #8A3F0E; margin: 0 0 4mm 0; line-height: 1.2; }
h2 { font-size: 15pt; color: #8A3F0E; border-bottom: 2px solid #E2B98F; padding-bottom: 1.5mm;
     margin-top: 9mm; page-break-before: always; }
h2.first, .cover h2 { page-break-before: avoid; }
.cover h2 { margin-top: 5mm; }
h3 { font-size: 12pt; color: #5C3A1E; margin-top: 6mm; }
h4 { font-size: 10.5pt; color: #5C3A1E; }
p, li { orphans: 3; widows: 3; }
a { color: #A04E14; text-decoration: none; }
code { font-family: 'DejaVu Sans Mono', monospace; font-size: 8.8pt; background: #F1E4CF;
       padding: 0 1mm; border-radius: 2px; }
pre { background: #F1E4CF; padding: 3mm; border-radius: 3px; font-size: 8.5pt; white-space: pre-wrap; }
table { border-collapse: collapse; width: 100%%; margin: 3mm 0 4mm 0; font-size: 9pt; page-break-inside: auto; }
tr { page-break-inside: avoid; }
th { background: #EBD8BD; color: #4A3322; text-align: left; padding: 1.4mm 2mm; border-bottom: 1px solid #D4B994; }
td { padding: 1.2mm 2mm; border-bottom: 1px solid #EADBC5; vertical-align: top; }
tr:nth-child(even) td { background: #F7EEDF; }
blockquote { margin: 3mm 0; padding: 2mm 4mm; background: #F4E6D0; border-left: 3px solid #C8611B; }
.cover { padding: 18mm 0 6mm 0; }
.cover .sub { color: %(muted)s; font-size: 11pt; }
.figure { margin: 4mm 0 5mm 0; text-align: center; page-break-inside: avoid; }
.figure img { width: 100%%; }
.figure .cap { color: %(muted)s; font-size: 8.8pt; margin-top: 1mm; }
sup.src { color: %(muted)s; font-size: 6.8pt; }
.refs { font-size: 8pt; color: %(muted)s; word-break: break-all; }
.toc li { margin: 0.6mm 0; }
.placeholder { background: #F4E6D0; border: 1px dashed #C8611B; padding: 3mm; }
""" % {"surface": SURFACE, "ink": INK, "muted": MUTED}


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
            ax.text(top, pos, "  " + spec.get("fmt", "{:,.0f}").format(value).replace(",", " "),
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


def main():
    config = json.loads((HERE / "report.json").read_text(encoding="utf-8"))
    OUT.mkdir(exist_ok=True)
    charts = {spec["id"]: (chart(spec), spec) for spec in config.get("charts", [])}
    refs = []

    def figure(match):
        target, spec = charts[match.group(1)]
        return ('\n<div class="figure"><img src="charts/%s"><div class="cap">%s</div></div>\n'
                % (target.name, html.escape(spec.get("caption", ""))))

    def source(match):
        path = match.group(1).strip()
        path = path.replace("/home/aleksei/Projects/our_venture/cdc-bench-infra/", "")
        path = path.replace("/home/aleksei/Projects/our_venture/", "")
        path = re.sub(r"(^|[;,(]\s*)A/", r"\1local/artifacts/aws/htap-cdc4/", path)
        path = re.sub(r"(^|[;,(]\s*)D/", r"\1docs/", path)
        if path not in refs:
            refs.append(path)
        return '<sup class="src">[%d]</sup>' % (refs.index(path) + 1)

    body = []
    headings = []
    for index, name in enumerate(config["sections"]):
        text = (HERE / "sections" / (name + ".md")).read_text(encoding="utf-8")
        text = re.sub(r"\{\{chart:([\w-]+)\}\}", figure, text)
        text = re.sub(r"<!--\s*src:\s*(.*?)\s*-->", source, text, flags=re.S)
        rendered = markdown.markdown(text, extensions=["tables", "fenced_code", "sane_lists", "toc"])
        for level, anchor, title in re.findall(r'<h([23]) id="([^"]+)">(.*?)</h\1>', rendered):
            headings.append((level, anchor, title))
        if index == 0:
            rendered = rendered.replace("<h2", '<h2 class="first"', 1)
        body.append(rendered)
    toc = ["<ul class=\"toc\">"]
    for level, anchor, title in headings:
        if level == "2":
            toc.append('<li><a href="#%s">%s</a></li>' % (anchor, title))
    toc.append("</ul>")
    ref_html = ['<h2 id="sources">Источники данных</h2><ol class="refs">']
    ref_html += ["<li>%s</li>" % html.escape(path) for path in refs]
    ref_html.append("</ol>")
    cover = (HERE / "cover.md").read_text(encoding="utf-8")
    page = ("<!DOCTYPE html><html lang=\"ru\"><head><meta charset=\"utf-8\"><title>%s</title><style>%s</style>"
            "</head><body><div class=\"cover\">%s</div><h3>Содержание</h3>%s%s%s</body></html>"
            % (html.escape(config["title"]), CSS, markdown.markdown(cover, extensions=["tables"]),
               "\n".join(toc), "\n".join(body), "\n".join(ref_html)))
    (OUT / "report.html").write_text(page, encoding="utf-8")
    pdf = OUT / config.get("pdf", "report.pdf")
    subprocess.run(["google-chrome", "--headless", "--disable-gpu", "--no-pdf-header-footer",
                    "--print-to-pdf=%s" % pdf, (OUT / "report.html").as_uri()],
                   check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    print(pdf)
    return 0


if __name__ == "__main__":
    sys.exit(main())
