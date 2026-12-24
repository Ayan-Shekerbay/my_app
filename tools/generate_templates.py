"""Generate original mobile sheets and import production geometry without modifying NISOMR."""
import json
from pathlib import Path
import sys

ROOT = Path(__file__).resolve().parents[1]
ASSETS = ROOT / "assets" / "templates"
FORMS = ROOT / "forms"
SUBJECTS = ["Математика", "Қазақ тілі", "Жаратылыстану", "Ағылшын тілі"]
WIDTH, HEIGHT = 595, 842
ANCHORS = [[34, 34], [561, 34], [34, 808], [561, 808]]


def output(template):
    target = ASSETS / f"{template['id']}.json"
    target.write_text(json.dumps(template, ensure_ascii=False, separators=(",", ":")) + "\n", encoding="utf-8")


def template(name, title, anchors, rows, subjects, qr=None, day_one=False):
    return dict(id=name, title=title, version=1, size=[WIDTH, HEIGHT], anchors=anchors,
                rows=rows, subjects=subjects, qr=qr, dayOne=day_one, mustReadQr=qr is not None)


def text(label, x, y, size):
    return f"BT /F1 {size} Tf {x:.2f} {HEIGHT-y:.2f} Td ({label}) Tj ET"


def ellipse(box):
    left, top, right, bottom = box
    x, y = (left+right)/2, HEIGHT-(top+bottom)/2
    a, b = (right-left)/2, (bottom-top)/2
    k = .55228475
    segments = [
        (x+a, y+k*b, x+k*a, y+b, x, y+b),
        (x-k*a, y+b, x-a, y+k*b, x-a, y),
        (x-a, y-k*b, x-k*a, y-b, x, y-b),
        (x+k*a, y-b, x+a, y-k*b, x+a, y),
    ]
    return f"{x+a:.2f} {y:.2f} m " + " ".join(
        " ".join(f"{value:.2f}" for value in part) + " c" for part in segments) + " h S"


def pdf(path, commands):
    stream = "\n".join(commands).encode("ascii")
    objects = [
        b"<< /Type /Catalog /Pages 2 0 R >>",
        b"<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        b"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 595 842] /Contents 4 0 R "
        b"/Resources << /Font << /F1 5 0 R >> >> >>",
        f"<< /Length {len(stream)} >>\nstream\n".encode() + stream + b"\nendstream",
        b"<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>",
    ]
    data = bytearray(b"%PDF-1.4\n")
    offsets = [0]
    for i, obj in enumerate(objects, 1):
        offsets.append(len(data))
        data.extend(f"{i} 0 obj\n".encode() + obj + b"\nendobj\n")
    xref = len(data)
    data.extend(b"xref\n0 6\n0000000000 65535 f \n")
    for offset in offsets[1:]:
        data.extend(f"{offset:010d} 00000 n \n".encode())
    data.extend(f"trailer\n<< /Size 6 /Root 1 0 R >>\nstartxref\n{xref}\n%%EOF\n".encode())
    path.write_bytes(data)


def original(count, options):
    suffix = "" if options == 4 else "-abcde"
    name = f"mobile-{count}{suffix}"
    subjects = [SUBJECTS[i//20] if count == 80 else "Жалпы" for i in range(count)]
    commands = ["0 g", "0 G", ".7 w", text(f"BilimOMR Mobile | {count} questions | {'ABCDE'[:options]}", 63, 47, 16),
                text("Name ________________________   Class ______   Variant ______", 63, 88, 11),
                text("Use a dark pen. Fill one oval per question.", 63, 116, 11)]
    for x, y in ANCHORS:
        commands.append(f"{x-9} {HEIGHT-y-9} 18 18 re f")
    rows = []
    english = ["MATHEMATICS", "KAZAKH", "NATURAL SCIENCE", "ENGLISH"]
    for i in range(count):
        col, row = divmod(i, 20)
        left, y = 44 + col*105, 203 + row*27
        if row == 0:
            if count == 80:
                commands.append(text(english[col], left, 154, 8))
            for j in range(options):
                commands.append(text("ABCDE"[j], left+23+j*15, 180, 8))
        commands.append(text(str(i+1), left, y+3, 8))
        boxes = [[left+20+j*15, y-4, left+31+j*15, y+4] for j in range(options)]
        commands.extend(map(ellipse, boxes))
        rows.append(boxes)
    layout = template(name, f"BilimOMR · {count} · {'ABCDE'[:options]}", ANCHORS, rows, subjects)
    output(layout)
    pdf(FORMS / f"{name}.pdf", commands)


def main():
    source = Path(sys.argv[1]) / "assets"
    ASSETS.mkdir(parents=True, exist_ok=True)
    FORMS.mkdir(exist_ok=True)
    combined = json.loads((source / "geometry.json").read_text(encoding="utf-8"))
    day1 = json.loads((source / "day1-geometry.json").read_text(encoding="utf-8"))
    for lang, subjects in [("KZ", ["Қазақ тілі", "Орыс тілі", "Ағылшын тілі"]),
                           ("RU", ["Орыс тілі", "Қазақ тілі", "Ағылшын тілі"])]:
        output(template(f"nis-{lang.lower()}", f"НИШ · {lang} · 60", combined["anchors"],
                        combined["rows"][lang], [subject for subject in subjects for _ in range(20)],
                        [475, 81.5, 545, 151.5]))
    output(template("nis-day1", "НИШ · 1-күн · 120", day1["anchors"], day1["rows"],
                    ["Математика"]*40 + ["Сандық сипаттамалар"]*60 + ["Жаратылыстану"]*20,
                    [478, 88, 545, 150], day_one=True))
    for count in (20, 40, 50, 60, 80, 100):
        for options in (4, 5):
            original(count, options)


if __name__ == "__main__":
    main()
