import html
from pathlib import Path

INK = "#3A2E26"
MUTED = "#7A6A5C"
ORANGE = "#C8611B"
BLUE = "#1F6FB2"
GREEN = "#6E8B3D"
PLUM = "#9B4F7A"
CARD = "#FFF9F0"
ZONE = "#F1E2CA"
ZONE_EDGE = "#B98A5A"
FONT = "Lato, 'Noto Sans', sans-serif"


class Svg:
    def __init__(self, width, height):
        self.width = width
        self.height = height
        self.items = []

    def text(self, x, y, value, size=11, color=INK, weight="normal", anchor="start", italic=False):
        style = "font-style:italic;" if italic else ""
        self.items.append(
            '<text x="%.1f" y="%.1f" font-family="%s" font-size="%s" fill="%s" font-weight="%s" '
            'text-anchor="%s" style="%s">%s</text>'
            % (x, y, FONT, size, color, weight, anchor, style, html.escape(value)))

    def zone(self, x, y, w, h, label, dashed=True):
        dash = ' stroke-dasharray="6 4"' if dashed else ""
        self.items.append(
            '<rect x="%s" y="%s" width="%s" height="%s" rx="12" fill="%s" stroke="%s" stroke-width="1.4"%s/>'
            % (x, y, w, h, ZONE, ZONE_EDGE, dash))
        self.text(x + 14, y + 20, label, size=11.5, color="#7A4A22", weight="bold")

    def box(self, x, y, w, h, title, lines=(), accent=ORANGE, dashed=False):
        dash = ' stroke-dasharray="5 4"' if dashed else ""
        self.items.append(
            '<rect x="%s" y="%s" width="%s" height="%s" rx="9" fill="%s" stroke="%s" stroke-width="1.8"%s/>'
            % (x, y, w, h, CARD, accent, dash))
        self.items.append('<rect x="%s" y="%s" width="6" height="%s" rx="3" fill="%s"/>' % (x, y + 8, h - 16, accent))
        self.text(x + 16, y + 22, title, size=12.5, weight="bold")
        for index, line in enumerate(lines):
            self.text(x + 16, y + 40 + index * 15.5, line, size=10.2, color=INK if index == 0 else MUTED)

    def arrow(self, points, label=None, at=None, color=INK, dashed=False, both=False, anchor="middle"):
        dash = ' stroke-dasharray="6 4"' if dashed else ""
        path = " ".join(("M" if i == 0 else "L") + "%.1f %.1f" % p for i, p in enumerate(points))
        start = ' marker-start="url(#tip-%s)"' % color.strip("#") if both else ""
        self.items.append(
            '<path d="%s" fill="none" stroke="%s" stroke-width="1.6"%s marker-end="url(#tip-%s)"%s/>'
            % (path, color, dash, color.strip("#"), start))
        if label:
            x, y = at
            for index, part in enumerate(label.split("\n")):
                self.text(x, y + index * 13.5, part, size=10, color=MUTED, anchor=anchor, italic=True)

    def render(self):
        colors = {INK, MUTED, ORANGE, BLUE, GREEN, PLUM}
        markers = "".join(
            '<marker id="tip-%s" viewBox="0 0 10 10" refX="9" refY="5" markerWidth="7" markerHeight="7" '
            'orient="auto-start-reverse"><path d="M0 0 L10 5 L0 10 z" fill="%s"/></marker>' % (c.strip("#"), c)
            for c in colors)
        return ('<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 %d %d" width="%d" height="%d">'
                '<defs>%s</defs>%s</svg>' % (self.width, self.height, self.width, self.height, markers,
                                             "".join(self.items)))


def aws_stand():
    s = Svg(720, 400)
    s.box(20, 26, 170, 78, "Управляющий Mac", ["Terraform, Ansible, bash", "SSH ко всем машинам стенда"], accent=MUTED)
    s.zone(220, 10, 485, 380, "AWS · регион us-east-1 · зона us-east-1c")
    s.box(240, 44, 210, 110, "Клиент", ["m7g.xlarge · 4 vCPU · 16 ГиБ", "sysbench: тестовая нагрузка", "ProxySQL (вариант «на клиенте»)",
                                        "отчётные запросы"], accent=GREEN)
    s.box(480, 44, 210, 110, "Прокси-узел", ["m7g.xlarge · 4 vCPU · 16 ГиБ", "ProxySQL для варианта", "«на отдельной машине»"],
          accent=PLUM, dashed=True)
    s.box(240, 250, 210, 124, "Источник", ["m7g.2xlarge · 8 vCPU · 32 ГиБ", "MariaDB, таблицы InnoDB", "8 таблиц × 10 млн строк",
                                           "диск gp3 3000 IOPS, 125 МиБ/с"], accent=ORANGE)
    s.box(480, 250, 210, 124, "Реплика", ["m7g.2xlarge · 8 vCPU · 32 ГиБ", "MariaDB + движок DuckDB", "+ CDC-плагин",
                                          "диск gp3 3000 IOPS, 500 МиБ/с"], accent=BLUE)
    s.arrow([(190, 65), (240, 65)], None, None, color=MUTED)
    s.arrow([(310, 154), (310, 250)], "транзакции\n(SQL, порт 3306)", (318, 192), anchor="start")
    s.arrow([(450, 312), (480, 312)], None, None, color=BLUE)
    s.text(465, 300, "binlog", size=10, color=MUTED, anchor="middle", italic=True)
    s.arrow([(420, 154), (560, 250)], "отчёты", (505, 205), color=GREEN, anchor="start")
    return s


def proxysql():
    s = Svg(720, 300)
    s.box(20, 110, 170, 78, "Приложение", ["sysbench + отчёты", "одна точка входа"], accent=GREEN)
    s.box(275, 100, 180, 98, "ProxySQL", ["правила по тексту запроса", "записи → источник", "отчёты → реплика"], accent=PLUM)
    s.box(540, 20, 165, 90, "Источник", ["MariaDB, InnoDB", "записи и чтения"], accent=ORANGE)
    s.box(540, 190, 165, 90, "Реплика", ["MariaDB + DuckDB", "отчётные запросы"], accent=BLUE)
    s.arrow([(190, 149), (275, 149)], "все запросы", (232, 141))
    s.arrow([(455, 125), (540, 70)], "транзакции", (490, 88), color=ORANGE)
    s.arrow([(455, 175), (540, 230)], "отчёты", (505, 196), color=BLUE)
    s.arrow([(622, 110), (622, 190)], "CDC", (632, 155), color=BLUE, anchor="start")
    s.text(20, 268, "Где стоял прокси: на клиенте · на источнике · на отдельной машине", size=10.5, color=MUTED)
    return s


def branching():
    s = Svg(720, 330)
    s.zone(10, 10, 700, 310, "Тестовая машина · один SATA SSD · файловые системы в loop-образах")
    s.box(30, 50, 200, 90, "Основной сервер", ["mariadbd, свой сокет", "каталог данных"], accent=ORANGE)
    s.box(30, 200, 200, 96, "branchctl", ["создаёт ветки (Btrfs)", "ведёт реестр веток"], accent=MUTED)
    s.box(300, 50, 180, 90, "Снимок", ["Btrfs, XFS reflink", "или LVM thin"], accent=PLUM)
    s.box(520, 50, 175, 90, "Ветка", ["отдельный mariadbd", "свой сокет, свой каталог"], accent=BLUE)
    s.box(520, 200, 175, 96, "AI-агент", ["подключается к ветке", "меняет данные", "выбрасывает ветку"], accent=GREEN)
    s.arrow([(230, 95), (300, 95)], "снимок", (265, 87))
    s.arrow([(480, 95), (520, 95)], None, None)
    s.text(500, 87, "старт", size=10, color=MUTED, anchor="middle", italic=True)
    s.arrow([(230, 248), (300, 248), (390, 140)], "команды", (300, 242), color=MUTED)
    s.arrow([(607, 200), (607, 140)], "SQL", (615, 175), color=GREEN, anchor="start")
    return s


def gpu_host():
    s = Svg(720, 300)
    s.zone(10, 10, 700, 280, "Одна машина в лаборатории")
    s.box(30, 50, 200, 106, "Процессор и память", ["AMD Ryzen 7 5800X3D", "8 ядер / 16 потоков", "62,7 ГиБ ОЗУ", "DuckDB (CPU-замеры)"],
          accent=ORANGE)
    s.box(270, 50, 200, 106, "Видеокарты", ["2 × RTX 3090, 24 ГиБ каждая", "карта 0: PCIe 3.0 x4", "карта 1: PCIe 4.0 x16", "DuckDB + Sirius, pin_table"],
          accent=BLUE)
    s.box(510, 50, 180, 106, "SATA SSD", ["Samsung 840 EVO", "наборы 42–135 ГБ", "до ~0,56 ГБ/с чтения"], accent=MUTED)
    s.box(150, 200, 420, 70, "Оперативная память", ["малые наборы (tmpfs) и кэш ОС"],
          accent=GREEN)
    s.arrow([(600, 156), (600, 235), (570, 235)], "чтение с диска", (608, 200), color=MUTED, anchor="start")
    s.arrow([(360, 200), (360, 156)], "по PCIe", (368, 182), color=BLUE, anchor="start")
    s.arrow([(150, 235), (130, 235), (130, 156)], None, None, color=ORANGE)
    return s


def demo_stand():
    s = Svg(720, 470)
    s.box(10, 20, 190, 126, "Управляющая машина", ["demo.sh, Terraform, Ansible", "SSH ко всем машинам", "сторож: удаляет стенд", "через 4 ч (1–12 ч); машины", "выключаются сами через 2 ч после срока"],
          accent=MUTED)
    s.box(10, 160, 190, 78, "Браузер зрителя", ["Grafana через SSH-туннель", "или с разрешённых адресов"], accent=MUTED)
    s.zone(220, 10, 490, 330, "AWS · регион us-east-1 · зона us-east-1c")
    s.box(240, 44, 450, 104, "Клиент · m7g.xlarge · 4 vCPU · 16 ГиБ", ["sysbench: живая нагрузка 200 транзакций/с (4 потока) и отчётные запросы (2 потока)",
                                                                       "ProxySQL, порт 6033: записи и запрос по индексу → источник, отчёты → реплика",
                                                                       "Grafana (Docker, порт 3000): два дашборда", "сборщик метрик источника и прокси"],
          accent=GREEN)
    s.box(240, 210, 210, 112, "Источник · m7g.2xlarge", ["8 vCPU · 32 ГиБ · gp3 200 ГиБ", "MariaDB, InnoDB", "8 таблиц × 10 млн строк"],
          accent=ORANGE)
    s.box(480, 210, 210, 112, "Реплика · m7g.2xlarge", ["8 vCPU · 32 ГиБ · gp3 200 ГиБ", "MariaDB + DuckDB + CDC-плагин", "таблица метрик для Grafana"],
          accent=BLUE)
    s.box(330, 380, 290, 78, "S3 · архив данных", ["каталоги данных источника и реплики", "восстановление при up, сохранение по команде"],
          accent=PLUM)
    s.arrow([(200, 74), (240, 74)], None, None, color=MUTED)
    s.arrow([(200, 199), (225, 199), (225, 130), (240, 130)], None, None, color=MUTED)
    s.arrow([(320, 148), (320, 210)], "записи\n3306", (328, 172), color=ORANGE, anchor="start")
    s.arrow([(600, 148), (600, 210)], "отчёты и\nметрики 3306", (608, 172), color=BLUE, anchor="start")
    s.arrow([(450, 266), (480, 266)], None, None, color=BLUE)
    s.text(465, 256, "binlog", size=10, color=MUTED, anchor="middle", italic=True)
    s.arrow([(345, 322), (420, 380)], None, None, color=PLUM, both=True)
    s.arrow([(585, 322), (530, 380)], None, None, color=PLUM, both=True)
    return s


DIAGRAMS = {"aws-stand": aws_stand, "proxysql": proxysql, "branching": branching, "gpu-host": gpu_host, "demo-stand": demo_stand}


def write_all(target):
    target.mkdir(parents=True, exist_ok=True)
    for name, build in DIAGRAMS.items():
        (target / (name + ".svg")).write_text(build().render(), encoding="utf-8")


if __name__ == "__main__":
    write_all(Path(__file__).resolve().parent / "out" / "diagrams")
