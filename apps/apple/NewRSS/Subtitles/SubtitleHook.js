// Runs in the world of the embedded YouTube page. It copies the player's own caption responses to
// Subtitles.js, after switching the player to the captions that suit the target language best.
(() => {
  if (!["www.youtube-nocookie.com", "www.youtube.com"].includes(location.hostname)) return;
  const maxText = 4000000;
  const allowed = new Set(["zh-Hans", "zh-Hant", "en", "ja", "ko", "fr", "de", "es", "pt", "ru"]);
  const configured = globalThis.__newrssSubtitleLang;
  try { delete globalThis.__newrssSubtitleLang; } catch {}
  const target = typeof configured === "string" && allowed.has(configured) ? configured : "zh-Hans";
  let chosen = false;

  function primary(code) {
    return (code ?? "").toLowerCase().split(/[-_]/)[0];
  }
  function captionUrl(value) {
    try {
      const url = new URL(String(value), location.href);
      return url.origin === location.origin && url.pathname === "/api/timedtext" ? url.href : "";
    } catch { return ""; }
  }
  function requestUrl(input) {
    if (typeof input === "string") return input;
    if (input instanceof URL) return input.href;
    return typeof input?.url === "string" ? input.url : "";
  }
  // Without captions in the target language the player takes the first in its list, whatever that
  // is. Target-language human captions come first (matching simplified/traditional for Chinese),
  // then those in the language spoken, which the automatic captions tell. Done once, so that a
  // choice the user makes in the player stays.
  function choose(url) {
    chosen = true;
    const player = document.querySelector("#movie_player");
    const tracks = player?.getPlayerResponse?.()?.captions?.playerCaptionsTracklistRenderer?.captionTracks ?? [];
    const written = (language) => tracks.find((track) => track.kind !== "asr" && primary(track.languageCode) === language);
    const automatic = tracks.find((track) => track.kind === "asr");
    let preferred;
    if (target === "zh-Hans") {
      preferred = tracks.find((track) => track.kind !== "asr" && /^zh(-cn|-sg|-hans\b.*)?$/i.test(track.languageCode)) ?? written("zh");
    } else if (target === "zh-Hant") {
      preferred = tracks.find((track) => track.kind !== "asr" && /^zh(-tw|-hk|-mo|-hant\b.*)$/i.test(track.languageCode)) ?? written("zh");
    } else {
      preferred = written(primary(target));
    }
    const best = preferred ?? (automatic && (written(primary(automatic.languageCode)) ?? automatic)) ?? written("en");
    const current = new URL(url).searchParams;
    if (!best || (best.languageCode === current.get("lang") && (best.kind ?? "") === (current.get("kind") ?? ""))) return false;
    player.setOption("captions", "track", { languageCode: best.languageCode, kind: best.kind ?? "" });
    return true;
  }
  function publish(url, text) {
    if (typeof text !== "string" || !text || text.length > maxText) return;
    try { if (!chosen && choose(url)) return; } catch {}
    try { window.postMessage({ source: "newrss-captions", url, text }, location.origin); }
    catch {}
  }

  const originalFetch = window.fetch;
  if (typeof originalFetch === "function") {
    window.fetch = function fetch(input, init) {
      const result = originalFetch.apply(this, arguments);
      const url = captionUrl(requestUrl(input));
      if (!url) return result;
      // Clone before the page receives the response, so its own read cannot win the race.
      return result.then((response) => {
        try { if (response.ok) response.clone().text().then((text) => publish(url, text), () => {}); }
        catch {}
        return response;
      });
    };
  }

  const open = XMLHttpRequest.prototype.open;
  const send = XMLHttpRequest.prototype.send;
  const urls = new WeakMap();
  XMLHttpRequest.prototype.open = function (method, url) {
    // A reused XHR must not publish the URL of its previous request.
    const caption = captionUrl(url);
    if (caption) urls.set(this, caption); else urls.delete(this);
    return open.apply(this, arguments);
  };
  XMLHttpRequest.prototype.send = function () {
    const url = urls.get(this);
    if (url) {
      this.addEventListener("load", () => {
        if (urls.get(this) !== url) return;
        try {
          if (this.status >= 200 && this.status < 300 && (this.responseType === "" || this.responseType === "text")) {
            publish(url, this.responseText);
          }
        } catch {}
      }, { once: true });
    }
    return send.apply(this, arguments);
  };
})();
