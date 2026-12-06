import hashlib
import re
import shutil
import subprocess
import tempfile
import xml.etree.ElementTree as ET
from pathlib import Path

from .audio_packager import _staged_output
from .i18n import t


def save_book_image(book_dir: Path, content: bytes, extension: str) -> str:
    relative_path = f"images/{hashlib.sha256(content).hexdigest()}.{extension}"
    destination = book_dir / relative_path
    if not destination.is_file():
        destination.parent.mkdir(parents=True, exist_ok=True)
        with _staged_output(destination) as staged:
            staged.write_bytes(content)
    return relative_path


def native_import_command(helper: Path | None, option: str, method: str, work: Path) -> list[str]:
    if helper is not None:
        return [str(helper), option]
    swift = shutil.which("swift")
    if swift is None:
        raise RuntimeError(t("images.swift_required"))
    script = work / "import_book.swift"
    implementation = Path(__file__).with_name("PDFBookReader.swift").read_text(encoding="utf-8")
    script.write_text(implementation + f"\nexit(PDFBookReader.{method}(Array(CommandLine.arguments.dropFirst())))\n", encoding="utf-8")
    return [swift, str(script)]


def rasterize_svg(data: bytes, helper: Path | None) -> bytes | None:
    try:
        text = data.decode("utf-8-sig")
        if re.search(r"<!\s*(?:doctype|entity)", text, re.IGNORECASE):
            return None
        svg = ET.fromstring(text)
    except (UnicodeError, ET.ParseError):
        return None
    if svg.tag.rsplit("}", 1)[-1] != "svg":
        return None

    for element in svg.iter():
        name = element.tag.rsplit("}", 1)[-1].lower()
        if name in {"script", "foreignobject", "iframe", "animate", "animatemotion", "animatetransform", "set"}:
            return None
        for key, value in element.attrib.items():
            key = key.rsplit("}", 1)[-1].lower()
            if key.startswith("on") or (key in {"href", "src"} and not value.startswith("#")):
                return None
        styles = list(element.attrib.values()) + ([element.text or ""] if name == "style" else [])
        for value in styles:
            if "@import" in value.lower() or "\\" in value or any(
                not url.strip(" \t\n\"'").startswith("#")
                for url in re.findall(r"url\s*\(([^)]*)\)", value, re.IGNORECASE)
            ):
                return None

    with tempfile.TemporaryDirectory(prefix="yuting-svg-") as folder:
        work = Path(folder)
        source, output = work / "image.svg", work / "image.png"
        source.write_bytes(data)
        try:
            command = native_import_command(helper, "--yuting-rasterize-svg", "rasterizeSVG", work)
            subprocess.run([*command, str(source), str(output)], check=True)
            return output.read_bytes()
        except (OSError, RuntimeError, subprocess.CalledProcessError):
            return None
