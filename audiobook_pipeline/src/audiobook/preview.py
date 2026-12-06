from __future__ import annotations

import html
import json
from pathlib import Path

from .i18n import get_language, t
from .preset_voices import PRESET_VOICE_LABELS


LEGACY_VOICE_SAMPLES = {
    "sample_01_cloned_kato.m4a": "preview.sample_author_voice",
    "sample_01_cloned_author.m4a": "preview.sample_author_voice",
    "sample_02_custom_scholar.m4a": "preview.sample_preset_voice",
    "sample_03_cosyvoice3_rl.m4a": "preview.sample_cosyvoice3_rl",
    "sample_03_polyphone_check.m4a": "preview.sample_polyphone_check",
}

PREVIEW_HTML_TEMPLATE = r"""<!doctype html>
<html lang="__HTML_LANG__">
<head>
  <meta charset="utf-8" />
  <meta name="viewport" content="width=device-width, initial-scale=1" />
  <title>__PAGE_TITLE__</title>
  <link rel="icon" href="data:," />
  <style>
    :root {
      --bg: #f8f5ef;
      --card: #ffffff;
      --ink: #22201d;
      --muted: #6e675f;
      --accent: #b85d28;
      --highlight: #fff0d6;
      --border: #e6dfd3;
    }
    * { box-sizing: border-box; }
    body {
      margin: 0;
      font-family: -apple-system, BlinkMacSystemFont, "PingFang SC", "Noto Serif SC", sans-serif;
      background: var(--bg);
      color: var(--ink);
      display: grid;
      grid-template-columns: 300px 1fr;
      height: 100vh;
    }
    aside {
      border-right: 1px solid var(--border);
      background: #f2ece2;
      padding: 20px;
      overflow-y: auto;
      display: flex;
      flex-direction: column;
      gap: 16px;
    }
    .book-head {
      display: flex;
      gap: 12px;
      align-items: center;
    }
    .book-head img {
      width: 56px;
      height: 80px;
      object-fit: cover;
      border-radius: 6px;
      box-shadow: 0 2px 8px rgba(0,0,0,0.12);
    }
    .book-title { font-size: 15px; font-weight: 700; line-height: 1.35; }
    .book-author { font-size: 13px; color: var(--muted); margin-top: 4px; }
    .chapter-list { display: flex; flex-direction: column; gap: 6px; }
    .chapter-btn {
      text-align: left;
      border: 1px solid transparent;
      background: transparent;
      padding: 9px 10px;
      border-radius: 8px;
      cursor: pointer;
      font-size: 13px;
      color: var(--ink);
      display: flex;
      justify-content: space-between;
      align-items: center;
    }
    .chapter-btn:hover { background: rgba(255,255,255,0.65); }
    .chapter-btn.active {
      background: var(--card);
      border-color: var(--border);
      font-weight: 600;
      color: var(--accent);
    }
    .chapter-btn.disabled { opacity: 0.45; cursor: not-allowed; }
    .dur { font-size: 11px; color: var(--muted); flex-shrink: 0; margin-left: 8px; }
    main {
      display: flex;
      flex-direction: column;
      height: 100vh;
      overflow: hidden;
    }
    header.player-bar {
      background: var(--card);
      border-bottom: 1px solid var(--border);
      padding: 12px 24px;
      display: flex;
      align-items: center;
      gap: 14px;
      flex-wrap: wrap;
    }
    audio { flex: 1; min-width: 260px; height: 38px; }
    .rate-group { display: flex; gap: 4px; }
    .rate-btn {
      border: 1px solid var(--border);
      background: #faf8f4;
      padding: 5px 9px;
      border-radius: 6px;
      cursor: pointer;
      font-size: 12px;
    }
    .rate-btn.active { background: var(--accent); color: #fff; border-color: var(--accent); }
    .samples-box {
      border-top: 1px solid var(--border);
      padding-top: 12px;
      font-size: 12px;
      color: var(--muted);
    }
    .samples-box audio { width: 100%; height: 32px; margin-top: 4px; min-width: 0; }
    .reader {
      flex: 1;
      overflow-y: auto;
      padding: 36px 24px 120px;
    }
    .reader-inner {
      max-width: 720px;
      margin: 0 auto;
      background: var(--card);
      padding: 40px 48px;
      border-radius: 14px;
      box-shadow: 0 2px 14px rgba(0,0,0,0.04);
      line-height: 1.95;
      font-size: 18px;
    }
    .para { margin: 0 0 18px; }
    .book-image { display: block; max-width: 100%; height: auto; margin: 12px auto; }
    .original-page summary { cursor: pointer; color: var(--muted); }
    .para.heading { font-size: 24px; font-weight: 700; margin-bottom: 24px; }
    .para.subheading { font-size: 19px; font-weight: 600; margin-top: 28px; color: #3a342e; }
    .para.quote {
      padding: 12px 16px;
      background: #faf7f2;
      border-left: 3px solid var(--accent);
      font-size: 16.5px;
      color: #464039;
    }
    .sent {
      cursor: pointer;
      border-radius: 4px;
      padding: 2px 1px;
      transition: background-color 0.15s ease;
    }
    .sent:hover { background: #f3ece0; }
    .sent.active {
      background: var(--highlight);
      box-shadow: 0 0 0 2px var(--highlight);
    }
    .status-tip { font-size: 12px; color: var(--muted); }
    @media (max-width: 820px) {
      body { grid-template-columns: 1fr; grid-template-rows: auto 1fr; }
      aside { max-height: 36vh; border-right: none; border-bottom: 1px solid var(--border); }
      .reader-inner { padding: 24px 20px; font-size: 17px; }
    }
  </style>
</head>
<body>
  <aside>
    <div class="book-head">
      <img id="cover" alt="__COVER_ALT__" />
      <div>
        <div class="book-title" id="bookTitle">__LOADING__</div>
        <div class="book-author" id="bookAuthor"></div>
      </div>
    </div>
    <div class="chapter-list" id="chapterList"></div>
    <div class="samples-box" id="samplesBox" style="display:none;">
      <div style="font-weight:600;color:#22201d;margin-bottom:6px;">__VOICE_SAMPLES_TITLE__</div>
      <div id="samplesList"></div>
    </div>
  </aside>
  <main>
    <header class="player-bar">
      <audio id="player" controls preload="metadata"></audio>
      <div class="rate-group">
        <button class="rate-btn" data-rate="1">1.0x</button>
        <button class="rate-btn" data-rate="1.25">1.25x</button>
        <button class="rate-btn" data-rate="1.5">1.5x</button>
        <button class="rate-btn" data-rate="2">2.0x</button>
      </div>
      <label class="status-tip"><input type="checkbox" id="autoScroll" checked /> __AUTO_SCROLL__</label>
    </header>
    <div class="reader" id="reader">
      <div class="reader-inner" id="readerInner">__SELECT_CHAPTER_PROMPT__</div>
    </div>
  </main>

  <script>
    const I18N = __PREVIEW_I18N__;
    const player = document.getElementById("player");
    const chapterList = document.getElementById("chapterList");
    const readerInner = document.getElementById("readerInner");
    const autoScrollEl = document.getElementById("autoScroll");
    let flatSentences = [];
    let activeId = null;

    function fmtDur(ms) {
      if (!ms) return I18N.unsynthesized;
      const s = Math.round(ms / 1000);
      const m = Math.floor(s / 60);
      const r = s % 60;
      return `${m}:${String(r).padStart(2, "0")}`;
    }

    document.querySelectorAll(".rate-btn").forEach(btn => {
      btn.addEventListener("click", () => {
        document.querySelectorAll(".rate-btn").forEach(b => b.classList.remove("active"));
        btn.classList.add("active");
        player.playbackRate = parseFloat(btn.dataset.rate);
      });
    });
    document.querySelector('.rate-btn[data-rate="1"]').classList.add("active");

    async function loadChapter(ch) {
      document.querySelectorAll(".chapter-btn").forEach(b => b.classList.toggle("active", b.dataset.id === ch.id));
      const res = await fetch(ch.alignment_file);
      const data = await res.json();
      if (ch.duration_ms) {
        player.src = ch.audio_file;
      } else {
        player.pause();
        player.removeAttribute("src");
        player.load();
      }
      flatSentences = [];
      activeId = null;
      readerInner.innerHTML = "";

      for (const p of data.paragraphs) {
        if (p.image_file && /^images\/[a-f0-9]{64}\.(png|jpe?g|gif|webp|bmp|tiff?|heic)$/.test(p.image_file)) {
          const image = document.createElement("img");
          image.className = "book-image";
          image.src = p.image_file;
          image.alt = p.image_alt || I18N.illustrationAlt;
          image.loading = "lazy";
          if (p.pdf_page) {
            const details = document.createElement("details");
            details.className = "para original-page";
            const label = document.createElement("summary");
            label.textContent = I18N.viewOriginalPage.replace("{page}", String(p.pdf_page));
            details.append(label, image);
            readerInner.appendChild(details);
          } else {
            readerInner.appendChild(image);
          }
          continue;
        }
        const div = document.createElement("div");
        div.className = `para ${p.kind}`;
        if (!p.sentences.length) div.textContent = p.display_text;
        for (const s of p.sentences) {
          const span = document.createElement("span");
          span.className = "sent";
          span.id = `s-${s.id}`;
          span.textContent = s.display_text + " ";
          if (ch.duration_ms) {
            span.title = `[${s.prosody.label}] ${I18N.clickToPlay}`;
            span.addEventListener("click", () => {
              player.currentTime = s.start_ms / 1000;
              player.play();
            });
          }
          div.appendChild(span);
          flatSentences.push({ ...s, el: span });
        }
        readerInner.appendChild(div);
      }
    }

    player.addEventListener("timeupdate", () => {
      const nowMs = player.currentTime * 1000;
      let hit = null;
      for (const s of flatSentences) {
        if (nowMs >= s.start_ms && nowMs <= s.end_ms + 350) {
          hit = s;
          break;
        }
      }
      if (hit && hit.id !== activeId) {
        if (activeId) {
          const prev = document.getElementById(`s-${activeId}`);
          if (prev) prev.classList.remove("active");
        }
        activeId = hit.id;
        hit.el.classList.add("active");
        if (autoScrollEl.checked) {
          hit.el.scrollIntoView({ behavior: "smooth", block: "center" });
        }
      }
    });

    async function init() {
      const book = await (await fetch("book.json")).json();
      document.getElementById("bookTitle").textContent = book.title;
      document.getElementById("bookAuthor").textContent = book.author;
      if (book.cover_image) {
        document.getElementById("cover").src = book.cover_image;
      }
      for (const ch of book.chapters) {
        const btn = document.createElement("button");
        btn.className = "chapter-btn";
        btn.dataset.id = ch.id;
        const title = document.createElement("span");
        title.textContent = ch.title;
        const duration = document.createElement("span");
        duration.className = "dur";
        duration.textContent = fmtDur(ch.duration_ms);
        btn.append(title, duration);
        btn.addEventListener("click", () => loadChapter(ch));
        chapterList.appendChild(btn);
      }
      if (book.chapters.length) await loadChapter(book.chapters[0]);

      const sampleFiles = __VOICE_SAMPLES__;
      const samplesList = document.getElementById("samplesList");
      for (const sf of sampleFiles) {
        const wrap = document.createElement("div");
        wrap.style.marginBottom = "8px";
        const label = document.createElement("div");
        label.textContent = sf.label;
        const player = document.createElement("audio");
        player.src = sf.file;
        player.controls = true;
        player.preload = "metadata";
        wrap.append(label, player);
        samplesList.appendChild(wrap);
      }
      if (sampleFiles.length) document.getElementById("samplesBox").style.display = "block";
    }
    init();
  </script>
</body>
</html>
"""


def write_preview_html(book_dir: Path) -> Path:
    out = book_dir / "preview.html"
    labels = {f"preset_{speaker}.m4a": t(f"preset_voice.{speaker}") for speaker in PRESET_VOICE_LABELS}
    labels.update({filename: t(key) for filename, key in LEGACY_VOICE_SAMPLES.items()})
    samples = [
        {"label": label, "file": f"voice_samples/{filename}"}
        for filename, label in labels.items()
        if (book_dir / "voice_samples" / filename).is_file()
    ]
    js_i18n = {
        "unsynthesized": t("preview.unsynthesized"),
        "illustrationAlt": t("preview.illustration_alt"),
        "viewOriginalPage": t("preview.view_original_page"),
        "clickToPlay": t("preview.click_to_play"),
    }
    replacements = {
        "__HTML_LANG__": html.escape(get_language(), quote=True),
        "__PAGE_TITLE__": html.escape(t("preview.page_title")),
        "__COVER_ALT__": html.escape(t("preview.cover_alt"), quote=True),
        "__LOADING__": html.escape(t("preview.loading")),
        "__VOICE_SAMPLES_TITLE__": html.escape(t("preview.voice_samples_title")),
        "__AUTO_SCROLL__": html.escape(t("preview.auto_scroll")),
        "__SELECT_CHAPTER_PROMPT__": html.escape(t("preview.select_chapter_prompt")),
        "__PREVIEW_I18N__": json.dumps(js_i18n, ensure_ascii=False).replace("</", "<\\/"),
        "__VOICE_SAMPLES__": json.dumps(samples, ensure_ascii=False).replace("</", "<\\/"),
    }
    rendered = PREVIEW_HTML_TEMPLATE
    for placeholder, value in replacements.items():
        rendered = rendered.replace(placeholder, value)
    out.write_text(rendered, encoding="utf-8")
    return out
