"""Run regression against the local phone/PDF rasters kept outside Git."""
import argparse
import math
from pathlib import Path
import subprocess
from tempfile import TemporaryDirectory

import cv2
import numpy as np
import zxingcpp


ROOT = Path(__file__).resolve().parents[1]
LEGACY = ROOT / ".toolchain" / "fixtures"
EXPECTED = {
    1: "ABCCCDBACCABDDBACDBB" "DDC?ACBDCBDBCAADBACB" "ABDDCBABDCBAABDCBAAB",
    8: (
        "BCDBACBBBCCDABCDABDB" "CBBCDBCDBCDCBDACDABC"
        "BCACBCBABACBABCBDCBD" "BDBADCBBCADBCBCDBCBC"
        "ABBDBACBDCACBDCBBCBA" "CCBACAB--CBCBBACDCAB"
    ),
}


def codes(path):
    gray = cv2.imread(str(path), cv2.IMREAD_GRAYSCALE)
    assert gray is not None, path
    return {qr.text for qr in zxingcpp.read_barcodes(gray, formats=zxingcpp.BarcodeFormat.QRCode)}


def scan(engine, frame, layout, output):
    reference = ROOT / "assets" / "templates" / f"{layout}-reference.png"
    result = subprocess.run(
        [str(engine), str(frame), str(LEGACY / f"{layout}.txt"), str(reference), str(output)],
        check=True, capture_output=True, text=True,
    )
    rows, markers = {}, []
    for line in result.stdout.splitlines():
        if line.startswith("marker "):
            markers.append(tuple(map(float, line.split()[1:])))
        else:
            mode, quality, count, review, _, _, answer = line.split(",")
            rows[int(mode)] = int(quality), int(count), int(review), answer
    return rows, markers


def manual(rows, expected):
    assert rows[0][3] == expected
    hybrid = rows[2][3]
    assert len(hybrid) == len(expected)
    assert all(got in (truth, "?") for got, truth in zip(hybrid, expected))
    return hybrid.count("?")


def preview_quality_cases(engine, directory):
    guide = LEGACY / "nis-day1.txt"
    # The mobile live guide is shared by the 60- and 120-question answer sheets.
    for layout in ("nis-kz", "nis-ru", "nis-day1"):
        source = cv2.imread(str(LEGACY / f"{layout}.png"), cv2.IMREAD_GRAYSCALE)
        assert source is not None, layout
        page = cv2.resize(source, (500, 708), interpolation=cv2.INTER_AREA)
        clear = cv2.copyMakeBorder(page, 30, 30, 32, 32, cv2.BORDER_CONSTANT, value=150)
        shadowed = clear.copy()
        shadowed[30:738, 32:200] = (shadowed[30:738, 32:200] * .58).astype(np.uint8)
        cases = {
            "clear": (clear, 0),
            "cropped": (clear[:, 44:], 5),
            "shadow": (shadowed, 6),
            "blur": (cv2.GaussianBlur(clear, (0, 0), 2.6), 2),
            "dark": ((clear * .42).astype(np.uint8), 1),
        }
        for name, (frame, expected) in cases.items():
            path = directory / f"{layout}-{name}.png"
            assert cv2.imwrite(str(path), frame)
            result = subprocess.run(
                [str(engine), str(path), str(guide), "--preview"],
                check=True, capture_output=True, text=True,
            )
            assert int(result.stdout) == expected, (layout, name, result.stdout)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--fixtures", type=Path, default=LEGACY / "v11")
    parser.add_argument("--engine", type=Path, default=LEGACY / "v11" / "scan-current.exe")
    args = parser.parse_args()
    native_review = hybrid_review = 0
    with TemporaryDirectory() as tmp:
        output = Path(tmp) / "check"
        roi = Path(f"{output}-qr.png")
        preview_quality_cases(args.engine, Path(tmp))
        for number in range(1, 12):
            source = args.fixtures / f"phone-pdf-{number}.png"
            layout = "nis-day1" if number == 8 else "nis-kz"
            rows, _ = scan(args.engine, source, layout, output)
            count = 120 if number == 8 else 60
            assert all(row[:2] == (0, count) for row in rows.values()), number
            original_codes = codes(source)
            assert original_codes and codes(roi) == original_codes, number
            native_review += rows[0][2]
            hybrid_review += rows[2][2]
            if number in EXPECTED:
                manual(rows, EXPECTED[number])
                embedded, = args.fixtures.glob(f"embedded-{number}.*")
                raw_rows, _ = scan(args.engine, embedded, layout, output)
                manual(raw_rows, EXPECTED[number])
        mismatch, _ = scan(args.engine, args.fixtures / "phone-pdf-8.png", "nis-kz", output)
        assert all(row[0] == 8 for row in mismatch.values())
        _, markers = scan(args.engine, args.fixtures / "phone-screenshot-camera.png", "nis-day1", output)
        observed = [(130/764, 339/1357), (692/764, 339/1357),
                    (77/764, 1198/1357), (706/764, 1225/1357)]
        assert len(markers) == 4
        assert all(math.dist(actual, expected) < .0045 for actual, expected in zip(markers, observed))
    print(f"11 scanned pages and 11 QR values matched; review Native={native_review}, Hybrid={hybrid_review}.")
    print("Manual 60/120 references, raw embedded rasters, wrong-layout rejection and screenshot markers passed.")
    print("Live preview passed clear, cropped, shadowed, blurred and dark cases on all three NISOMR layouts.")


if __name__ == "__main__":
    main()
