"""Generate anonymous test rasters from existing legacy form assets."""
import json
from pathlib import Path
import sys

import pymupdf


def main():
    assets, templates, output = (Path(arg) for arg in sys.argv[1:4])
    output.mkdir(parents=True, exist_ok=True)
    for name in ("nis-kz", "nis-ru", "nis-day1"):
        layout = json.loads((templates / f"{name}.json").read_text(encoding="utf-8"))
        day_one = name == "nis-day1"
        if day_one:
            doc = pymupdf.open()
            page = doc.new_page(width=595, height=842)
            page.insert_image(page.rect, filename=str(assets / "day1.png"))
        else:
            doc = pymupdf.open(assets / ("KK.pdf" if name == "nis-kz" else "RU.pdf"))
            page = doc[0]
        with doc:
            for i, row in enumerate(layout["rows"]):
                if i % 9 == 0:
                    continue
                for j in ([i % 4, (i + 1) % 4] if i % 9 == 1 else [i % 4]):
                    page.draw_oval(pymupdf.Rect(*row[j]), color=None, fill=(.08, .08, .08))
            page.get_pixmap(matrix=pymupdf.Matrix(3, 3), colorspace=pymupdf.csGRAY,
                             alpha=False).save(output / f"{name}.png")
        values = [*layout["size"], int(day_one), len(layout["rows"])]
        values.extend(value for anchor in layout["anchors"] for value in anchor)
        values.extend(value for row in layout["rows"] for box in row for value in box)
        (output / f"{name}.txt").write_text(" ".join(map(str, values)), encoding="ascii")


if __name__ == "__main__":
    main()
