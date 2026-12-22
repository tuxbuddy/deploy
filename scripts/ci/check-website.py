"""Check generated VuePress pages under the GitHub Pages base path, offline."""

from html.parser import HTMLParser
from pathlib import Path
from urllib.parse import unquote, urljoin, urlsplit


DIST = Path(__file__).resolve().parents[2] / "website/docs/.vuepress/dist"
SITE = "https://tuxbuddy.github.io/deploy/"


class Page(HTMLParser):
    def __init__(self, file):
        super().__init__()
        self.ids = set()
        self.links = []
        self.feed(file.read_text(encoding="utf-8"))
        self.close()

    def handle_starttag(self, tag, attrs):
        fields = dict(attrs)
        if fields.get("id"):
            self.ids.add(fields["id"])
        if tag in ("a", "img", "link", "script", "video", "source"):
            target = fields.get("href") or fields.get("src")
            if target:
                self.links.append(target)


def check():
    pages = {file: Page(file) for file in DIST.rglob("*.html")}
    if DIST / "index.html" not in pages:
        raise SystemExit("Missing site index. Build the website first.")
    issues = set()
    count = 0
    base = urlsplit(SITE)
    for file, page in pages.items():
        source = file.relative_to(DIST).as_posix()
        if source != "404.html" and file.stat().st_size < 2500:
            issues.add(f"{source} is unexpectedly small")
        for link in page.links:
            url = urlsplit(urljoin(SITE + source, link))
            if url.netloc != base.netloc:
                continue
            count += 1
            path = unquote(url.path)
            if not path.startswith(base.path):
                issues.add(f"{source} links outside {base.path} via {link}")
                continue
            target = (DIST / path.removeprefix(base.path)).resolve()
            if target.is_dir():
                target /= "index.html"
            if not target.is_relative_to(DIST) or not target.is_file():
                issues.add(f"{source} links to missing file {link}")
            elif target in pages and url.fragment and unquote(url.fragment) not in pages[target].ids:
                issues.add(f"{source} links to missing anchor {link}")
    if issues:
        raise SystemExit("\n".join(sorted(issues)))
    print(f"Verified {len(pages)} pages and {count} internal references")


if __name__ == "__main__":
    check()
