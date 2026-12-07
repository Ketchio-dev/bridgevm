#!/usr/bin/env python3
"""Keep the static preview honest about release and capability boundaries."""
import json
import re
from html.parser import HTMLParser
from pathlib import Path
from urllib.parse import urlparse, unquote

from landing_image_contract import check_image

ROOT = Path(__file__).resolve().parent.parent
SITE = ROOT / "site"


class Page(HTMLParser):
    def __init__(self):
        super().__init__()
        self.ids = set()
        self.links = []
        self.images = []
        self.paths = []
        self.summary = []
        self.in_summary = False

    def handle_starttag(self, tag, attrs):
        attrs = dict(attrs)
        if "id" in attrs:
            assert attrs["id"] not in self.ids, f"duplicate ID {attrs['id']}"
            self.ids.add(attrs["id"])
        if tag == "a":
            self.links.append(attrs.get("href", ""))
        if tag == "link":
            self.links.append(attrs.get("href", ""))
        if tag == "img":
            self.images.append(attrs)
        if tag == "path":
            self.paths.append(attrs.get("d", ""))
        if attrs.get("id") == "engine-summary":
            self.in_summary = True

    def handle_endtag(self, tag):
        if tag == "p" and self.in_summary:
            self.in_summary = False

    def handle_data(self, data):
        if self.in_summary:
            self.summary.append(data)


def native_mark():
    """The BridgeVMMark shape from the app, written as an SVG path."""
    swift = (ROOT / "apps/macos/Sources/BridgeVMControl/BridgeVMMark.swift").read_text()
    pt = r"point\((\d+), (\d+)\)"
    d = []
    for call in re.finditer(r"path\.(\w+)\(([^\n]*)\)$", swift, re.M):
        nums = [n for pair in re.findall(pt, call.group(2)) for n in pair]
        if call.group(1) == "move":
            d.append("M{} {}".format(*nums))
        elif call.group(1) == "addLine":
            d.append("L{} {}".format(*nums))
        elif call.group(1) == "addQuadCurve":
            d.append("Q{2} {3} {0} {1}".format(*nums))
        elif call.group(1) == "addCurve":
            d.append("C{2} {3} {4} {5} {0} {1}".format(*nums))
        elif call.group(1) == "closeSubpath":
            d.append("Z")
    assert len(d) > 20 and d[0].startswith("M") and d[-1] == "Z"
    return "".join(d)


def check_links(name, page):
    for href in page.links:
        assert href and not href.startswith("javascript:"), href
        if href.startswith("mailto:"):
            # The phone action mails the release page; nothing else may hide behind a mailto.
            assert href.startswith("mailto:?subject=") and href.endswith(
                "body=Download%20BridgeVM%20v0.1.1%20on%20your%20Mac%20%28Apple%20silicon%2C%20macOS%2015%20or%20later%29%3A%20"
                "https%3A%2F%2Fgithub.com%2FKetchio-dev%2Fbridgevm%2Freleases%2Ftag%2Fv0.1.1"), href
        elif href.startswith("https://support.apple.com/"):
            assert href == "https://support.apple.com/en-us/102445", href
        elif href.startswith("https://"):
            u = urlparse(href)
            assert u.netloc == "github.com" and u.path.startswith("/Ketchio-dev/bridgevm"), href
            if u.path not in {
                "/Ketchio-dev/bridgevm",
                "/Ketchio-dev/bridgevm/releases/tag/v0.1.1",
                "/Ketchio-dev/bridgevm/releases/download/v0.1.1/BridgeVM-v0.1.1.dmg",
                "/Ketchio-dev/bridgevm/releases/download/v0.1.1/SHA256SUMS",
            }:
                prefix = "/Ketchio-dev/bridgevm/blob/main/"
                assert u.path.startswith(prefix), href
                target = ROOT / unquote(u.path[len(prefix):])
                assert target.is_file() and target.resolve().is_relative_to(ROOT), href
                if u.fragment:
                    assert target.suffix == ".md", href
                    headings = re.findall(r"^#{1,6}\s+(.+)$", target.read_text(), re.M)
                    slugs = [re.sub(r"[^\w -]", "", h.lower()).replace(" ", "-") for h in headings]
                    assert unquote(u.fragment) in slugs, href
        else:
            path, _, fragment = href.split("?")[0].partition("#")
            assert (SITE / (path or name)).is_file(), f"{name}: {href}"
            if fragment:
                assert path in ("", name), f"{name}: {href}"
                assert fragment in page.ids, f"{name}: {href}"


def main():
    registry = json.loads((ROOT / "capabilities/windows-hvf.json").read_text())
    css = (SITE / "styles.css").read_text()
    pages = {}
    for name in ("index.html", "install-v0.1.1.html", "setup-v0.1.1.html"):
        page = Page()
        page.feed((SITE / name).read_text())
        pages[name] = (page, (SITE / name).read_text())
    page, html = pages["index.html"]
    assert html.startswith("<!doctype html>")
    assert '<html lang="en">' in html
    assert registry["wording"]["product_state_label"] in html
    assert registry["product_state"] == "ENGINEERING_PREVIEW"
    assert "".join(page.summary) == registry["wording"]["engine_summary"]
    for required in ("not notarized", "3D acceleration is excluded", "does not redistribute these drivers"):
        assert required in html, f"landing boundary absent: {required}"
    check_image(pages, SITE, ROOT)
    assert "@import" not in css and "url(http" not in css
    # Every mark on the site is the app's BridgeVMMark shape, not a hand-drawn icon.
    mark = native_mark()
    assert f'd="{mark}"' in (SITE / "mark.svg").read_text()
    assert not (SITE / "icon.svg").exists() and "brand-mark" not in css
    assert "prefers-reduced-motion" in css and "focus-visible" in css
    for name, (page, _) in pages.items():
        assert page.paths and set(page.paths) == {mark}, f"{name}: mark differs from BridgeVMMark"
        check_links(name, page)
    links = sum(len(page.links) for page, _ in pages.values())
    print(f"site: PASS ({len(pages)} pages, {links} links, preview claims, captures and mark)")


if __name__ == "__main__":
    main()
