"""Keep the site captures tied to their dated captions and reviewed pixels."""
import hashlib
import re


SHARE = "images/windows-share-20261206.webp"
STRIP = "images/share-strip-20261206.webp"
NOTE = "images/share-note-20261206.webp"
SETUP = "images/mac-setup-20261126.webp"
ORIGINAL = "docs/media/windows-share-20261206.webp"


def check_image(pages, site, root):
    expected = {"index.html": [SHARE, STRIP, SETUP], "install-v0.1.2.html": [], "setup-v0.1.2.html": [SETUP]}
    for name, srcs in expected.items():
        assert [image.get("src", "") for image in pages[name][0].images] == srcs, f"{name}: unexpected images"

    def capture(name, src, width, height):
        page, html = pages[name]
        image = next(image for image in page.images if image["src"] == src)
        assert (image.get("width"), image.get("height")) == (str(width), str(height)), src
        figures = re.findall(r"<figure\b[^>]*>(.*?)</figure>", html, re.S)
        figure, = [figure for figure in figures if f'src="{src}"' in figure]
        caption = re.search(r"<figcaption\b[^>]*>(.*?)</figcaption>", figure, re.S)
        assert caption or src == STRIP, f"{name}: missing caption for {src}"
        return image.get("alt", ""), caption.group(1) if caption else "", figure

    alt, caption, _ = capture("index.html", SHARE, 1280, 800)
    assert all(term in alt for term in ("Windows 11 Arm", "File Explorer", "C:\\bridgevm-share", "Notepad"))
    assert all(term in caption for term in (
        "December 6, 2026", "v0.1.1", "M4 Max", "3D off", "lab Windows 11 Home disk",
        f'href="https://github.com/Ketchio-dev/bridgevm/blob/main/{ORIGINAL}"',
    )), "shared-folder capture provenance is incomplete"
    # The strip and the phone note are 1:1 crops of that captioned capture, so their text stays readable.
    alt, _, figure = capture("index.html", STRIP, 1000, 290)
    assert all(term in alt for term in ("Explorer", "bridgevm-share", "Notepad"))
    assert f'srcset="{NOTE}" width="360" height="196"' in figure, "phone crop of the note is missing"
    for name in ("index.html", "setup-v0.1.2.html"):
        alt, caption, _ = capture(name, SETUP, 810, 385)
        assert all(term in alt for term in ("ISO", "disk")), name
        assert all(term in caption for term in ("macOS", "development build", "November 26, 2026")), name

    # ORIGINAL is the vmctl screenshot PNG of the guest display, encoded with cwebp -lossless -z 9 -exact;
    # the site serves the same bytes so Explorer's and Notepad's text stay sharp.
    assert hashlib.sha256((root / ORIGINAL).read_bytes()).hexdigest() == "d368c4eb45742e78a5f60e8ecdd87eed90d3cdad91726d72e6af3b5f95fb4ac9"
    assert (site / SHARE).read_bytes() == (root / ORIGINAL).read_bytes()
    # Crops of the same PNG, cwebp -lossless -z 9 -exact: STRIP is (0, 0, 1000, 290), NOTE is (642, 0, 1002, 196).
    assert hashlib.sha256((site / STRIP).read_bytes()).hexdigest() == "9413f89170c764061e4ecba63166b5f8a45947145e205896179606c794260500"
    assert hashlib.sha256((site / NOTE).read_bytes()).hexdigest() == "60da89cb148050848e6891035d65c088f05b59226d5f8427c51dc63302c27ee8"
    # The English Welcome window from 36c07e38 was converted to sRGB, then cropped to its two source cards.
    assert hashlib.sha256((site / SETUP).read_bytes()).hexdigest() == "37714230466f0ba4a6264655132047382d8329c27ae84ccf8013e54b7d57a7de"
