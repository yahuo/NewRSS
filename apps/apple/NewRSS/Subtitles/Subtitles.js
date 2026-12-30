// Translated subtitles for the YouTube player embedded in an article: the player's own captions
// become sentences, sentences are translated ahead of playback and shown over the video, with the
// original line if wanted. Runs in the player's frame, in a script world of its own;
// SubtitleHook.js, in the page's world, hands over the captions. The host app starts it with the
// function that translates.
(() => {
  const cjk = /[\p{Script=Han}\p{Script=Hiragana}\p{Script=Katakana}\p{Script=Hangul}]/u;
  const terminal = /[.!?。！？…]["'’”)\]]*$/u;
  const languageMeta = {
    "zh-Hans": { lang: "zh-CN", label: "中文", font: "'PingFang SC','Noto Sans CJK SC',sans-serif" },
    "zh-Hant": { lang: "zh-TW", label: "繁體中文", font: "'PingFang TC','Noto Sans CJK TC',sans-serif" },
    en: { lang: "en", label: "English", font: "system-ui,-apple-system,'Noto Sans',sans-serif" },
    ja: { lang: "ja", label: "日本語", font: "'Hiragino Sans','Noto Sans CJK JP',sans-serif" },
    ko: { lang: "ko", label: "한국어", font: "'Apple SD Gothic Neo','Noto Sans CJK KR',sans-serif" },
    fr: { lang: "fr", label: "Français", font: "system-ui,-apple-system,'Noto Sans',sans-serif" },
    de: { lang: "de", label: "Deutsch", font: "system-ui,-apple-system,'Noto Sans',sans-serif" },
    es: { lang: "es", label: "Español", font: "system-ui,-apple-system,'Noto Sans',sans-serif" },
    pt: { lang: "pt", label: "Português", font: "system-ui,-apple-system,'Noto Sans',sans-serif" },
    ru: { lang: "ru", label: "Русский", font: "system-ui,-apple-system,'Noto Sans',sans-serif" },
  };
  function targetOf(language) {
    return typeof language === "string" && Object.hasOwn(languageMeta, language) ? language : "zh-Hans";
  }
  function primaryLanguage(code) {
    return (code ?? "").toLowerCase().split(/[-_]/)[0];
  }

  function clean(text) {
    return text.replace(/[​﻿]/g, "").replace(/\s+/g, " ").trim();
  }
  // Sound tags ([Music], [Applause], ［笑］) are dropped; a line left without letters or digits
  // (♪, a lone dash) is dropped with them.
  function caption(text) {
    const line = clean(text.replace(/[[［][^[\]［］\n]{1,40}[\]］]/g, " "));
    return /[\p{L}\p{N}]/u.test(line) ? line : "";
  }

  function joinText(left, right) {
    if ((cjk.test(left.slice(-1)) && cjk.test(right[0])) || /^[,.!?;:%)\]}'’…]/u.test(right)) return left + right;
    return `${left} ${right}`;
  }
  const words = (text) => text.split(" ").length;
  const fragment = (cue) => cue.text.length <= 32 && words(cue.text) <= 2;

  // Normalize to sorted, non-overlapping cues: one cue on screen at a time.
  function buildCues(raw) {
    const ordered = raw.filter((cue) => cue.text).sort((a, b) => a.start - b.start);
    const collapsed = [];
    for (const cue of ordered) {
      const last = collapsed.at(-1);
      if (last && cue.start - last.start <= 120) {
        // Same moment: an incremental update keeps the longest text; a different line joins it.
        const end = Math.max(last.start + last.duration, cue.start + cue.duration);
        const prefix = last.text.startsWith(cue.text) || cue.text.startsWith(last.text);
        last.text = prefix ? (cue.text.length >= last.text.length ? cue.text : last.text) : joinText(last.text, cue.text);
        last.duration = end - last.start;
      } else collapsed.push({ ...cue });
    }
    collapsed.forEach((cue, index) => {
      if (cue.duration > 0) return;
      const next = collapsed[index + 1];
      cue.duration = next ? Math.max(500, Math.min(8000, next.start - cue.start)) : 2000;
    });
    // Word-by-word streams (three or more short fragments in quick succession)
    // become phrases of up to 14 words / 8 seconds, ending at sentence punctuation.
    const end = (cue) => cue.start + Math.max(cue.duration, 500);
    const joinable = (a, b) => b.start - end(a) <= 700 && b.start - a.start <= 1800;
    const merged = [];
    for (let i = 0; i < collapsed.length;) {
      const [a, b, c] = collapsed.slice(i, i + 3);
      if (!c || ![a, b, c].every(fragment) || terminal.test(a.text) || terminal.test(b.text) ||
          !joinable(a, b) || !joinable(b, c)) {
        merged.push(a); i++; continue;
      }
      let text = a.text, count = words(a.text), finish = end(a), j = i + 1;
      while (j < collapsed.length && !terminal.test(text)) {
        const next = collapsed[j];
        if (!fragment(next) || !joinable(collapsed[j - 1], next) || count + words(next.text) > 14 ||
            end(next) - a.start > 8000) break;
        text = joinText(text, next.text); count += words(next.text); finish = Math.max(finish, end(next)); j++;
      }
      merged.push({ start: a.start, duration: finish - a.start, text });
      i = j;
    }
    return merged.map((cue, index) => {
      const next = merged[index + 1];
      return { start: cue.start, end: next ? Math.min(cue.start + cue.duration, next.start) : cue.start + cue.duration, text: cue.text };
    });
  }

  // Translation units. Captions (ASR especially) break lines mid-sentence, and a model asked to
  // translate those fragments one by one reorders words across them and drifts. So sentences are
  // cut at their own punctuation, wherever it falls inside a cue, and timed by interpolating
  // character offsets over that cue. Long or unpunctuated runs end at a clause mark after 100
  // characters, before 200 characters, or at a pause of more than 1.5 s.
  const clause = /[,;:，；：、]["'’”)\]]*$/u;
  // Initials (U.S., e.g.) and common titles end in a period without ending the sentence. A lone
  // letter (plan B., leader C., isn't.) does.
  const titles = new Set(["mr", "mrs", "ms", "dr", "prof", "sr", "jr", "st", "vs", "etc"]);
  function abbreviation(text, dot) {
    let from = dot;
    while (from > 0 && /[A-Za-z.]/.test(text[from - 1])) from--;
    if (from > 0 && /[\p{L}\p{N}'’]/u.test(text[from - 1])) return false;
    const word = text.slice(from, dot).toLowerCase();
    return titles.has(word) || /^(?:[a-z]\.)+[a-z]$/.test(word);
  }
  // One linear pass: a run of end marks plus closing quotes ends a sentence; Latin marks also need
  // a following space (3.5, example.com) or the end of the line.
  function splitSentences(text) {
    const pieces = [];
    let from = 0;
    for (let i = 0; i < text.length; i++) {
      if (!".!?…。！？".includes(text[i])) continue;
      let run = i + 1;
      while (run < text.length && ".!?…。！？".includes(text[run])) run++;
      let stop = run;
      while (stop < text.length && `"'’”)]`.includes(text[stop])) stop++;
      const wide = "。！？".includes(text[run - 1]);
      const open = !wide && stop < text.length && !/\s/.test(text[stop]);
      if (!open && !(run === i + 1 && text[i] === "." && abbreviation(text, i))) {
        const piece = text.slice(from, stop).trim();
        if (piece) pieces.push({ text: piece, ended: true });
        from = stop;
      }
      i = stop - 1;
    }
    const rest = text.slice(from).trim();
    if (rest) pieces.push({ text: rest, ended: false });
    return pieces;
  }
  function buildSentences(cues) {
    const sentences = [];
    let current = null, previousEnd = -Infinity;
    const close = (end) => { if (current) { current.end = end; sentences.push(current); current = null; } };
    for (const cue of cues) {
      if (cue.start - previousEnd > 1500) close(previousEnd);
      const pieces = splitSentences(cue.text);
      const total = pieces.reduce((sum, piece) => sum + piece.text.length, 0);
      const at = (offset) => cue.start + (cue.end - cue.start) * offset / total;
      let offset = 0;
      for (const { text, ended } of pieces) {
        const start = at(offset);
        offset += text.length;
        if (current && (current.text.length + text.length > 200 || (current.text.length >= 100 && clause.test(current.text)))) close(start);
        if (current) current.text = joinText(current.text, text); else current = { start, text };
        if (ended) close(at(offset));
      }
      previousEnd = cue.end;
    }
    close(previousEnd);
    return sentences;
  }

  // A long sentence's translation is shown about one line at a time. Above 36 full-width characters
  // (Latin/Cyrillic count half), clauses cut after punctuation are grouped up to 28, with at most
  // one group per 1.5 s of the sentence so each stays long enough to read.
  const width = (text) => Array.from(text).reduce((sum, char) => sum + (char.codePointAt(0) >= 0x2e80 ? 1 : 0.5), 0);
  function splitWordRuns(text, gap) {
    const tokens = text.split(/\s+/).filter(Boolean);
    if (tokens.length <= 1) return [{ text, width: width(text), gap }];
    const runs = [];
    for (const token of tokens) {
      const last = runs.at(-1);
      if (last && last.width + 0.5 + width(token) <= 28) {
        last.text = `${last.text} ${token}`;
        last.width = width(last.text);
      } else {
        runs.push({ text: token, width: width(token), gap: " " });
      }
    }
    runs.at(-1).gap = gap;
    return runs;
  }
  function splitTranslationClauses(text, target) {
    const primary = primaryLanguage(target);
    if (primary === "zh") {
      return (text.match(/[^，。！？；：]+(?:[，。！？；：]+[”’」』）)]*|$)/gu) || [])
        .map((piece) => piece.trim())
        .filter(Boolean)
        .map((piece) => ({ text: piece, width: width(piece), gap: "" }));
    }
    if (primary === "ja") {
      return (text.match(/[^、，。！？；：]+(?:[、，。！？；：]+[”’」』）)]*|$)/gu) || [])
        .map((piece) => piece.trim())
        .filter(Boolean)
        .map((piece) => ({ text: piece, width: width(piece), gap: "" }));
    }
    const items = [];
    let from = 0;
    for (let i = 0; i < text.length; i++) {
      const ch = text[i];
      const fullWidth = "，。！？；：".includes(ch);
      const halfWidth = ",;:.!?…".includes(ch);
      if (!fullWidth && !halfWidth) continue;
      let run = i + 1;
      while (run < text.length && "，。！？；：,;:.!?…".includes(text[run])) run++;
      let stop = run;
      while (stop < text.length && `"'’”」』）)]»`.includes(text[stop])) stop++;
      const wide = "，。！？；：".includes(text[run - 1]);
      const open = !wide && stop < text.length && !/\s/.test(text[stop]);
      const abbrev = !wide && run === i + 1 && ch === "." && abbreviation(text, i);
      if (!open && !abbrev) {
        const piece = text.slice(from, stop).trim();
        const gap = stop < text.length && /\s/.test(text[stop]) ? " " : "";
        if (piece) {
          if (width(piece) > 36 && /\s/.test(piece)) items.push(...splitWordRuns(piece, gap));
          else items.push({ text: piece, width: width(piece), gap });
        }
        from = stop;
      }
      i = stop - 1;
    }
    const rest = text.slice(from).trim();
    if (rest) {
      if (width(rest) > 36 && /\s/.test(rest)) items.push(...splitWordRuns(rest, ""));
      else items.push({ text: rest, width: width(rest), gap: "" });
    }
    return items;
  }
  function joinGroup(left, right) {
    const text = left.text + left.gap + right.text;
    return { text, width: width(text), gap: right.gap };
  }
  function translationGroups(text, duration, targetLanguage = "zh-Hans") {
    if (width(text) <= 36) return [{ text, width: width(text) }];
    const target = targetOf(targetLanguage);
    const groups = [];
    for (const item of splitTranslationClauses(text, target)) {
      const last = groups.at(-1);
      if (last && last.width + (last.gap ? 0.5 : 0) + item.width <= 28) {
        groups[groups.length - 1] = joinGroup(last, item);
      } else {
        groups.push({ ...item });
      }
    }
    const most = Math.max(1, Math.floor(duration / 1500));
    while (groups.length > most) {
      let pair = 0;
      for (let i = 1; i < groups.length - 1; i++) {
        const current = groups[i].width + (groups[i].gap ? 0.5 : 0) + groups[i + 1].width;
        const best = groups[pair].width + (groups[pair].gap ? 0.5 : 0) + groups[pair + 1].width;
        if (current < best) pair = i;
      }
      groups.splice(pair, 2, joinGroup(groups[pair], groups[pair + 1]));
    }
    return groups.length ? groups : [{ text, width: width(text) }];
  }
  // Groups switch together with the original line: each group belongs to the caption line playing
  // at its midpoint (sentence time maps to width), and shows while that line does. A line holding
  // several groups shares its time among them by width; a line holding none keeps the group around it.
  // Chinese subtitle style: a displayed group drops its trailing ，。；：、 (also before closing
  // quotes); ？！…, quotes and punctuation inside the line stay.
  function subtitlePunctuation(text, targetLanguage = "zh-Hans") {
    if (primaryLanguage(targetOf(targetLanguage)) !== "zh") return text.trim();
    return text.replace(/[，。；：、]+(?=[”’」』）》]*$)/u, "").trim();
  }
  function translationAt(text, sentence, cue, time, targetLanguage = "zh-Hans") {
    const duration = sentence.end - sentence.start;
    const groups = translationGroups(text, duration, targetLanguage);
    if (groups.length === 1) return groups[0].text;
    const total = groups.reduce((sum, group) => sum + group.width, 0);
    const at = (moment) => duration > 0 ? Math.min(1, Math.max(0, (moment - sentence.start) / duration)) * total : 0;
    let edge = 0;
    const spans = groups.map((group) => ({ ...group, middle: (edge += group.width) - group.width / 2, end: edge }));
    const now = at(time);
    const from = cue ? at(Math.max(cue.start, sentence.start)) : now;
    const to = cue ? at(Math.min(cue.end, sentence.end)) : now;
    const owned = spans.filter((span) => span.middle >= from && span.middle < to);
    if (!owned.length) return (spans.find((span) => (from + to) / 2 < span.end) ?? spans.at(-1)).text;
    const share = (now - from) / (to - from) * owned.reduce((sum, span) => sum + span.width, 0);
    let covered = 0;
    for (const span of owned) {
      covered += span.width;
      if (share < covered) return span.text;
    }
    return owned.at(-1).text;
  }

  function findCue(cues, time) {
    let low = 0, high = cues.length;
    while (low < high) {
      const middle = (low + high) >>> 1;
      if (cues[middle].start <= time) low = middle + 1; else high = middle;
    }
    return low > 0 && time < cues[low - 1].end ? low - 1 : -1;
  }
  function firstFrom(cues, time) {
    let low = 0, high = cues.length;
    while (low < high) {
      const middle = (low + high) >>> 1;
      if (cues[middle].end <= time) low = middle + 1; else high = middle;
    }
    return low;
  }

  function needsTranslation(text, targetLanguage = "zh-Hans") {
    if (text.length > 1000 || !/\p{L}/u.test(text)) return false;
    if (primaryLanguage(targetOf(targetLanguage)) === "zh") {
      return !/^[\p{Script=Han}\p{P}\p{N}\p{Z}\p{S}\s]+$/u.test(text);
    }
    return true;
  }

  const source = "newrss-captions";
  const maxText = 4000000;
  const maxCues = 20000;

  function number(value) {
    return typeof value === "number" && Number.isFinite(value) && value >= 0 ? value : null;
  }
  // The player's caption format (json3).
  function parseTimedText(text) {
    const raw = [];
    let data;
    try { data = JSON.parse(text); } catch { return raw; }
    for (const event of Array.isArray(data?.events) ? data.events : []) {
      const start = number(event?.tStartMs);
      if (start === null || !Array.isArray(event.segs)) continue;
      const line = caption(event.segs.map((segment) => typeof segment?.utf8 === "string" ? segment.utf8 : "").join(""));
      if (line) raw.push({ start, duration: number(event.dDurationMs) ?? 0, text: line });
    }
    return raw;
  }

  // The page can post the same message, so treat it as untrusted caption data. YouTube's own
  // machine translation (tlang) is left to the player.
  function capture(data, href, targetLanguage = "zh-Hans") {
    if (data?.source !== source || typeof data.url !== "string" || typeof data.text !== "string" ||
        data.text.length > maxText) return null;
    let url;
    try { url = new URL(data.url, href); } catch { return null; }
    const video = url.searchParams.get("v");
    if (url.origin !== new URL(href).origin || url.pathname !== "/api/timedtext" || !video ||
        url.searchParams.has("tlang")) return null;
    const cues = buildCues(parseTimedText(data.text));
    if (!cues.length || cues.length > maxCues) return null;
    // Captions already in the target language are shown as they are.
    const captionPrimary = primaryLanguage(url.searchParams.get("lang"));
    const sameLanguage = Boolean(captionPrimary) && captionPrimary === primaryLanguage(targetOf(targetLanguage));
    return { video, cues, sentences: sameLanguage ? [] : buildSentences(cues) };
  }

  function embeddedVideo(location) {
    if (!["www.youtube-nocookie.com", "www.youtube.com"].includes(location.hostname)) return null;
    const id = location.pathname.match(/^\/embed\/([\w-]{11})$/)?.[1];
    // A playlist has the same form.
    return id && id !== "videoseries" ? id : null;
  }

  // The sentences to translate now, in batches: the current one and those of the next 90 s (scaled
  // by the playback rate). During playback they enter the window one by one, so they wait until 12
  // can share a batch or less than 45 s of lead is left. A batch holds 12 short sentences or 4.
  function nextBatches(sentences, translations, time, rate, targetLanguage = "zh-Hans") {
    const speed = Math.max(1, rate || 1);
    const pending = [], seen = new Set();
    let urgent = false;
    for (let i = firstFrom(sentences, time - 1000); i < sentences.length; i++) {
      const { text, start } = sentences[i];
      if (start > time + 90000 * speed) break;
      if (!needsTranslation(text, targetLanguage) || seen.has(text) || translations.has(text)) continue;
      seen.add(text);
      pending.push(text);
      urgent ||= start <= time + 45000 * speed;
    }
    if (!urgent && pending.length < 12) return [];
    const batches = [];
    let batch = [];
    for (const text of pending) {
      const next = [...batch, text];
      if (next.length > 12 || (next.length > 4 && next.some((item) => item.length > 100))) {
        batches.push(batch);
        batch = [text];
      } else batch = next;
    }
    if (batch.length) batches.push(batch);
    return batches;
  }

  // Follows the player's height like the player's own captions.
  function subtitleSize(height) {
    return Math.round(Math.min(38, Math.max(14, height * 0.042)));
  }

  // With the original hidden, it still stands in while there is no translation to show.
  function subtitleLines(track, translations, cue, time, bilingual, targetLanguage = "zh-Hans") {
    const sentence = track.sentences[findCue(track.sentences, time)];
    const result = sentence && translations.get(sentence.text);
    const translated = result ? subtitlePunctuation(translationAt(result, sentence, cue, time, targetLanguage), targetLanguage) : "";
    return { original: bilingual || !translated ? cue?.text ?? "" : "", translated };
  }

  const playerStyle = "#movie_player[data-newrss-subtitles] .ytp-caption-window-container{opacity:0!important}";
  // Fixed, because YouTube pads its body by the safe area of the iPhone, past the edge of the player.
  const viewStyle = ":host{all:initial!important;position:fixed!important;inset:0!important;z-index:41!important;display:block!important;pointer-events:none!important}" +
    ".box{position:absolute;left:4%;right:4%;display:flex;flex-direction:column;align-items:center;gap:.12em;" +
    "font:500 20px/1.35 'PingFang SC','Noto Sans CJK SC',sans-serif;text-align:center;transition:bottom .2s}" +
    ".box[hidden],.line:empty{display:none}.line{max-width:100%;overflow-wrap:anywhere}" +
    ".line>span{background:#080808b8;padding:.06em .4em;border-radius:.2em;-webkit-box-decoration-break:clone;box-decoration-break:clone}" +
    ".src{font-size:.82em;color:#e6e6e6}.dst{color:#fff}" +
    ".pill{all:unset;position:absolute;top:12px;left:12px;max-width:70%;padding:6px 10px;border-radius:8px;background:#8a5a00e6;color:#fff;" +
    "font:13px/1.5 system-ui,sans-serif;pointer-events:auto;cursor:pointer}.pill[hidden]{display:none}";

  const defaultFailureFormat = "字幕翻译失败：{error}，点击重试";
  function formatFailure(error, template) {
    const format = typeof template === "string" && template.includes("{error}") ? template : defaultFailureFormat;
    return format.replace("{error}", () => String(error));
  }

  // translate(items) takes [{ id, text }] and resolves to { id: translation }.
  function start(translate, bilingual = false, targetLanguage = "zh-Hans", failureFormat = defaultFailureFormat) {
    const id = embeddedVideo(location);
    if (!id) return;
    const target = targetOf(targetLanguage);
    const meta = languageMeta[target];
    // By sentence: null while it is being translated, "" when the model gave nothing for it.
    const translations = new Map();
    let track = null, running = 0, nextId = 0, failure = "";
    let clicked = false, scheduledAt = -Infinity, scheduledTime = NaN;
    let host, box, original, translated, pill;
    let nativeTrack = null, nativeSource = null, nativeCues = new Map(), nativeAt = -Infinity;

    addEventListener("message", (event) => {
      if (event.source !== window || event.origin !== location.origin) return;
      const captured = capture(event.data, location.href, target);
      if (captured?.video === id) { track = captured; scheduledTime = NaN; }
    });

    async function submit(batch) {
      const items = batch.map((text) => ({ id: `s${nextId++}`, text }));
      for (const text of batch) translations.set(text, null);
      running++;
      try {
        const result = await translate(items);
        for (const { id, text } of items) translations.set(text, result[id]?.trim() ?? "");
      } catch (error) {
        for (const text of batch) translations.delete(text);
        failure = error?.message || String(error);
      }
      running--;
      scheduledTime = NaN;
    }
    // After a failure nothing is sent until the user asks for another try.
    function schedule(time, rate) {
      const now = performance.now();
      if (failure || running >= 3 || (now - scheduledAt < 500 && Math.abs(time - scheduledTime) <= 3000)) return;
      scheduledAt = now;
      scheduledTime = time;
      for (const batch of nextBatches(track.sentences, translations, time, rate, target).slice(0, 3 - running)) void submit(batch);
    }

    function build() {
      host = document.createElement("newrss-subtitles");
      const root = host.attachShadow({ mode: "open" });
      const style = document.createElement("style");
      style.textContent = viewStyle;
      box = document.createElement("div");
      box.className = "box";
      box.style.fontFamily = meta.font;
      original = document.createElement("div");
      original.className = "line src";
      translated = document.createElement("div");
      translated.className = "line dst";
      translated.lang = meta.lang;
      box.append(original, translated);
      pill = document.createElement("button");
      pill.className = "pill";
      // Keep the click away from the player, which would toggle playback.
      pill.addEventListener("click", (event) => { event.stopPropagation(); failure = ""; scheduledTime = NaN; });
      root.append(style, box, pill);
      const sheet = document.createElement("style");
      sheet.textContent = playerStyle;
      document.head.append(sheet);
    }
    function setLine(line, text) {
      if (line.textContent === text) return;
      line.textContent = "";
      if (text) { const span = document.createElement("span"); span.textContent = text; line.append(span); }
    }

    // The iPhone's full screen player shows the video without the page, so there the subtitles go
    // into a text track of the video, ahead of playback.
    function updateNative(video, showing) {
      if (nativeSource?.video !== video || nativeSource.track !== track) {
        if (nativeTrack) nativeTrack.mode = "disabled";
        nativeTrack = nativeSource = null;
      }
      if (!showing) {
        if (nativeTrack) nativeTrack.mode = "disabled";
        return;
      }
      if (!nativeTrack) {
        nativeTrack = video.addTextTrack("subtitles", meta.label, meta.lang);
        nativeSource = { video, track };
        nativeCues = new Map();
        nativeAt = -Infinity;
      }
      for (const other of video.textTracks) {
        const mode = other === nativeTrack ? "showing" : "disabled";
        if (other.mode !== mode) other.mode = mode;
      }
      const now = performance.now();
      if (now - nativeAt < 500) return;
      nativeAt = now;
      const time = video.currentTime * 1000;
      for (let i = firstFrom(track.cues, time); i < track.cues.length && track.cues[i].start < time + 90000; i++) {
        const { start, end } = track.cues[i];
        const lines = subtitleLines(track, translations, track.cues[i], Math.max(start, Math.min(time, end - 1)), bilingual, target);
        const text = [lines.original, lines.translated].filter(Boolean).join("\n");
        const shown = nativeCues.get(i);
        if (shown?.text === text) continue;
        if (shown) nativeTrack.removeCue(shown);
        const cue = new VTTCue(start / 1000, end / 1000, text);
        nativeTrack.addCue(cue);
        nativeCues.set(i, cue);
      }
    }

    function update() {
      const player = document.querySelector("#movie_player");
      const video = player?.querySelector("video");
      if (!video) return;
      if (!host) build();
      // YouTube has two sets of controls: one inside the player and one that covers it.
      const button = document.querySelector(".ytmClosedCaptioningButtonButton, .ytp-subtitles-button");
      const covered = !player.contains(button);
      // Only what is inside the full screen element is visible.
      const full = document.fullscreenElement ?? document.webkitFullscreenElement;
      const parent = full && full !== video && !full.contains(covered ? document.body : player) ? full : covered ? document.body : player;
      if (host.parentElement !== parent) parent.append(host);
      const on = button?.getAttribute("aria-pressed") === "true";
      const ad = player.classList.contains("ad-showing");
      // Captions are turned on once; after that the player's CC button turns the subtitles on and off.
      if (button && !ad && !clicked && video.currentTime > 0) { clicked = true; if (!on) button.click(); }
      const showing = on && !!track && !ad;
      player.toggleAttribute("data-newrss-subtitles", showing);
      box.hidden = !showing;
      pill.hidden = !showing || !failure;
      const native = video.webkitDisplayingFullscreen === true;
      updateNative(video, showing && native);
      if (!showing) return;
      pill.textContent = formatFailure(failure, failureFormat);
      const controls = document.querySelector(covered ? ".player-controls-bottom" : ".ytp-chrome-bottom");
      const hidden = covered ? !controls || getComputedStyle(controls).visibility === "hidden" : player.classList.contains("ytp-autohide");
      const height = player.clientHeight;
      box.style.bottom = `${Math.round(hidden ? height * 0.05 : height - controls.getBoundingClientRect().top + 4)}px`;
      box.style.fontSize = `${subtitleSize(height)}px`;
      const time = video.currentTime * 1000;
      // The original follows the caption line; the translation follows its whole sentence.
      const cue = track.cues[findCue(track.cues, time)];
      const lines = subtitleLines(track, translations, cue, time, bilingual, target);
      setLine(original, lines.original);
      setLine(translated, lines.translated);
      schedule(time, video.playbackRate);
    }
    (function tick() {
      requestAnimationFrame(tick);
      update();
    })();
    // The page may not be drawn behind the full screen player.
    document.addEventListener("timeupdate", update, true);
  }

  globalThis.newrssSubtitles = {
    start, buildCues, buildSentences, translationAt, subtitlePunctuation, findCue, parseTimedText, capture, embeddedVideo,
    nextBatches, subtitleLines, formatFailure,
  };
})();
