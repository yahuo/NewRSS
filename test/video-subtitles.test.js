const { test } = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');

const href = 'https://www.youtube-nocookie.com/embed/aaaaaaaaaaa?playsinline=1';
function load() {
  const context = { URL };
  const file = path.join(__dirname, '../apps/apple/NewRSS/Subtitles/Subtitles.js');
  vm.runInNewContext(fs.readFileSync(file, 'utf8'), context);
  return context.newrssSubtitles;
}
// The hook in a page whose player offers the given captions: what it switches to and hands over.
async function hook(captionTracks, ...urls) {
  return hookWithLanguage(undefined, captionTracks, ...urls);
}
async function hookWithLanguage(targetLanguage, captionTracks, ...urls) {
  const switched = [], handed = [];
  const player = {
    getPlayerResponse: () => ({ captions: { playerCaptionsTracklistRenderer: { captionTracks } } }),
    setOption: (module, option, track) => switched.push(track),
  };
  const context = {
    URL, location: new URL(href), XMLHttpRequest: class { open() {} send() {} }, document: { querySelector: () => player },
    fetch: async () => new Response('{}'), postMessage: (message) => handed.push(new URL(message.url).searchParams.get('lang')),
  };
  if (targetLanguage !== undefined) context.__newrssSubtitleLang = targetLanguage;
  context.window = context;
  vm.runInNewContext(fs.readFileSync(path.join(__dirname, '../apps/apple/NewRSS/Subtitles/SubtitleHook.js'), 'utf8'), context);
  assert.equal(Object.hasOwn(context, '__newrssSubtitleLang'), false);
  for (const url of urls) {
    await context.fetch(url);
    await new Promise((resolve) => setImmediate(resolve));
  }
  return plain({ switched, handed });
}
const plain = (value) => JSON.parse(JSON.stringify(value));

test('parses caption events and drops sound tags and lines left without words', () => {
  const yt = load();
  const line = (tStartMs, utf8) => ({ tStartMs, dDurationMs: 1000, segs: [{ utf8 }] });
  const json3 = JSON.stringify({ events: [{ tStartMs: 0, dDurationMs: 1500, segs: [{ utf8: 'Hello ' }, { utf8: 'world' }] },
    line(1500, '\n'), line('x', 'bad'), line(2000, '[Music]'), line(3000, '[Applause] Thank you [laughs] all.'),
    line(4000, '♪ ♪'), line(5000, '♪ la la ♪')] });
  assert.deepEqual(plain(yt.parseTimedText(json3)), [
    { start: 0, duration: 1500, text: 'Hello world' },
    { start: 3000, duration: 1000, text: 'Thank you all.' },
    { start: 5000, duration: 1000, text: '♪ la la ♪' },
  ]);
  assert.deepEqual(plain(yt.parseTimedText('{oops')), []);
});

test('accepts only same-origin original captions bound to a video', () => {
  const yt = load();
  const text = JSON.stringify({ events: [{ tStartMs: 0, dDurationMs: 1000, segs: [{ utf8: 'Hi' }] }] });
  const capture = (url, extra = {}) => yt.capture({ source: 'newrss-captions', url, text, ...extra }, href);
  const track = capture('/api/timedtext?v=abc&lang=en&fmt=json3');
  assert.equal(track.video, 'abc');
  assert.equal(track.sentences.length, 1);
  const chinese = capture('/api/timedtext?v=abc&lang=zh-CN');
  assert.deepEqual([chinese.cues.length, chinese.sentences.length], [1, 0]);
  assert.equal(capture('/api/timedtext?v=abc&tlang=zh-Hans'), null);
  assert.equal(capture('https://evil.example/api/timedtext?v=abc'), null);
  assert.equal(capture('/api/other?v=abc'), null);
  assert.equal(capture('/api/timedtext?lang=en'), null);
  assert.equal(capture('/api/timedtext?v=abc', { source: 'page' }), null);
  assert.equal(capture('/api/timedtext?v=abc', { text: '{"events":[]}' }), null);
});

test('switches once to Chinese captions or those in the spoken language', async () => {
  const ar = { languageCode: 'ar' }, en = { languageCode: 'en-GB' }, zh = { languageCode: 'zh-Hans' };
  const asr = { languageCode: 'en', kind: 'asr' };
  const url = (lang, more = '') => `/api/timedtext?v=abc&lang=${lang}${more}`;
  assert.deepEqual(await hook([ar, en, asr], url('ar'), url('en-GB'), url('ar')),
    { switched: [{ languageCode: 'en-GB', kind: '' }], handed: ['en-GB', 'ar'] });
  assert.deepEqual(await hook([ar, asr], url('ar')), { switched: [asr], handed: [] });
  assert.deepEqual(await hook([ar, en, asr, zh], url('en-GB')), { switched: [{ languageCode: 'zh-Hans', kind: '' }], handed: [] });
  assert.deepEqual((await hook([{ languageCode: 'zh-TW' }, zh], url('zh-TW'))).switched, [{ languageCode: 'zh-Hans', kind: '' }]);
  assert.deepEqual(await hook([asr], url('en', '&kind=asr')), { switched: [], handed: ['en'] });
  assert.deepEqual(await hook([ar], url('ar')), { switched: [], handed: ['ar'] });
});

test('shows Chinese only unless both are wanted, and the original while there is no translation', () => {
  const yt = load();
  const cue = { start: 0, end: 2000, text: 'Hello world.' };
  const track = { cues: [cue], sentences: [{ ...cue }] };
  const lines = (translations, bilingual) => plain(yt.subtitleLines(track, new Map(translations), cue, 500, bilingual));
  const known = [['Hello world.', '你好，世界']];
  assert.deepEqual(lines(known, false), { original: '', translated: '你好，世界' });
  assert.deepEqual(lines(known, true), { original: 'Hello world.', translated: '你好，世界' });
  assert.deepEqual(lines([], false), { original: 'Hello world.', translated: '' });
  assert.deepEqual(lines([['Hello world.', null]], false), { original: 'Hello world.', translated: '' });
  // Chinese captions have no sentences to translate.
  assert.deepEqual(plain(yt.subtitleLines({ cues: [cue], sentences: [] }, new Map(), cue, 500, false)), { original: 'Hello world.', translated: '' });
});

test('applies only to a YouTube player embedded by video id', () => {
  const yt = load();
  const id = (address) => yt.embeddedVideo(new URL(address));
  assert.equal(id(href), 'aaaaaaaaaaa');
  assert.equal(id('https://www.youtube.com/embed/aaaaaaaaaaa'), 'aaaaaaaaaaa');
  assert.equal(id('https://www.youtube.com/watch?v=aaaaaaaaaaa'), null);
  assert.equal(id('https://www.youtube.com/embed/videoseries?list=x'), null);
  assert.equal(id('https://player.vimeo.com/embed/aaaaaaaaaaa'), null);
});

test('batches the sentences ahead of playback', () => {
  const yt = load();
  const sentences = (count, gap, text = (n) => `Line ${n}.`) =>
    Array.from({ length: count }, (_, n) => ({ start: n * gap, end: (n + 1) * gap, text: text(n) }));
  const sizes = (batches) => plain(batches.map((batch) => batch.length));
  // 0 to 90 s at one sentence per 5 s is 19 sentences.
  const lines = sentences(100, 5000);
  assert.deepEqual(sizes(yt.nextBatches(lines, new Map(), 0, 1)), [12, 7]);
  assert.deepEqual(sizes(yt.nextBatches(lines, new Map(), 0, 2)), [12, 12, 12, 1]);
  // Known and running sentences are left out; a few far ahead wait for more.
  const known = new Map(lines.slice(0, 16).map(({ text }, n) => [text, n % 2 ? '译文' : null]));
  assert.deepEqual(sizes(yt.nextBatches(lines, known, 0, 1)), []);
  assert.deepEqual(sizes(yt.nextBatches(lines, known, 40000, 1)), [11]);
  // Long sentences go four at a time; Chinese needs no translation.
  assert.deepEqual(sizes(yt.nextBatches(sentences(10, 5000, (n) => `${n} ${'word '.repeat(30)}`), new Map(), 0, 1)), [4, 4, 2]);
  assert.deepEqual(sizes(yt.nextBatches(sentences(10, 5000, () => '已经是中文。'), new Map(), 0, 1)), []);
});

test('collapses incremental lines, merges word streams and clips overlaps', () => {
  const yt = load();
  const cues = yt.buildCues([
    { start: 0, duration: 1000, text: 'So' }, { start: 50, duration: 1200, text: 'So today' },
    { start: 400, duration: 400, text: 'we' }, { start: 800, duration: 400, text: 'talk about' },
    { start: 1200, duration: 400, text: 'parsers.' }, { start: 1600, duration: 400, text: 'next' },
    { start: 5000, duration: 0, text: 'A full sentence that stands on its own here.' },
    { start: 6000, duration: 3000, text: '第二行' },
  ]);
  assert.deepEqual(plain(cues), [
    { start: 0, end: 1600, text: 'So today we talk about parsers.' },
    { start: 1600, end: 2000, text: 'next' },
    { start: 5000, end: 6000, text: 'A full sentence that stands on its own here.' },
    { start: 6000, end: 9000, text: '第二行' },
  ]);
  assert.equal(yt.findCue(cues, 0), 0);
  assert.equal(yt.findCue(cues, 1599), 0);
  assert.equal(yt.findCue(cues, 3000), -1);
  assert.equal(yt.findCue(cues, 8999), 3);
  assert.equal(yt.findCue(cues, 9000), -1);
  assert.equal(yt.findCue([], 10), -1);
});

test('does not merge separate lines that happen to be short', () => {
  const yt = load();
  const cues = yt.buildCues([{ start: 0, duration: 2000, text: 'Yes.' }, { start: 2000, duration: 2000, text: 'No way' },
    { start: 6000, duration: 2000, text: 'Maybe' }]);
  assert.deepEqual(plain(cues.map((cue) => cue.text)), ['Yes.', 'No way', 'Maybe']);
  const same = yt.buildCues([{ start: 0, duration: 1000, text: '中文' }, { start: 100, duration: 1000, text: '字幕' }]);
  assert.deepEqual(plain(same), [{ start: 0, end: 1100, text: '中文字幕' }]);
});

test('sentences cross caption lines, split inside a line and get interpolated times', () => {
  const yt = load();
  const sentences = yt.buildSentences([
    { start: 0, end: 2000, text: 'One of my favorite tools that' },
    { start: 2000, end: 4000, text: 'I use is Herder. It is great' },
    { start: 4000, end: 5000, text: 'and fast.' },
    { start: 8000, end: 9000, text: 'After a pause' },
    { start: 11000, end: 12000, text: '这是中文。第二句' },
  ]);
  assert.deepEqual(plain(sentences.map((s) => s.text)), [
    'One of my favorite tools that I use is Herder.', 'It is great and fast.', 'After a pause', '这是中文。', '第二句']);
  assert.equal(sentences[0].start, 0);
  // "I use is Herder." is 16 of the 27 non-space characters of its line.
  assert.equal(Math.round(sentences[0].end), Math.round(2000 + 2000 * 16 / 27));
  assert.equal(sentences[1].start, sentences[0].end);
  assert.equal(sentences[1].end, 5000);
  assert.equal(sentences[2].end, 9000);
  assert.equal(yt.findCue(sentences, 3500), 1);
  assert.equal(yt.findCue(sentences, 6000), -1);
});

test('a long translation is shown a line-sized clause group at a time, switching with the original line', () => {
  const yt = load();
  const text = '我们可以看到，就在这里，我有一个漂亮的窗格，里面列出了我所有的空间，下方则是我的所有代理，而且我还能获得一直以来从 tmux 之类的工具中享受的所有便利功能。';
  const first = '我们可以看到，就在这里，我有一个漂亮的窗格，';
  const second = '里面列出了我所有的空间，下方则是我的所有代理，';
  const third = '而且我还能获得一直以来从 tmux 之类的工具中享受的所有便利功能。';
  assert.equal(first + second + third, text);
  const sentence = { start: 0, end: 9000 };
  const at = (time, ...cues) => yt.translationAt(text, sentence, cues.find((cue) => cue.start <= time && time < cue.end), time);
  // One group per line: each switches exactly when its line appears.
  const lines = [{ start: 0, end: 3000 }, { start: 3000, end: 6000 }, { start: 6000, end: 9000 }];
  assert.deepEqual([0, 2900, 3000, 5900, 6000, 8900].map((time) => at(time, ...lines)), [first, first, second, second, third, third]);
  // A line holding two groups shares its time by width; a line holding none keeps the group around it.
  const uneven = [{ start: 0, end: 900 }, { start: 900, end: 2000 }, { start: 2000, end: 9000 }];
  assert.deepEqual([0, 1000, 2000, 4000, 6000, 8900].map((time) => at(time, ...uneven)), [first, first, second, second, third, third]);
  // Without a caption line (a gap), the sentence time decides.
  assert.equal(at(4500), second);
  // A 3 s sentence holds at most two groups: the narrowest adjacent pair merges.
  const short = { start: 0, end: 3000 }, whole = { start: 0, end: 3000 };
  assert.equal(yt.translationAt(text, short, whole, 0), first + second);
  assert.equal(yt.translationAt(text, short, whole, 2900), third);
  assert.equal(yt.translationAt('短句，不用切。', sentence, lines[0], 100), '短句，不用切。');
  assert.equal(yt.translationAt('译文：vid1 line 0 explains the topic.', sentence, lines[0], 100), '译文：vid1 line 0 explains the topic.');
  const plainLong = '没有标点的一整段很长很长的译文'.repeat(3);
  assert.equal(yt.translationAt(plainLong, sentence, lines[1], 4000), plainLong);
});

test('titles, initials and decimals do not end a sentence; quotes and ?! runs stay with it', () => {
  const yt = load();
  const texts = (text) => plain(yt.buildSentences([{ start: 0, end: 1000, text }]).map((s) => s.text));
  assert.deepEqual(texts('Mr. Smith moved to the U.S. in 2020. Growth was 3.5 percent. "Really?!" she asked'),
    ['Mr. Smith moved to the U.S. in 2020.', 'Growth was 3.5 percent.', '"Really?!"', 'she asked']);
  assert.deepEqual(plain(yt.buildSentences([{ start: 0, end: 1000, text: 'Talk to Dr.' }, { start: 1000, end: 2000, text: 'Lee today.' }])
    .map((s) => s.text)), ['Talk to Dr. Lee today.']);
  assert.deepEqual(texts("It isn't. Use plan B. Then go"), ["It isn't.", 'Use plan B.', 'Then go']);
  const started = Date.now();
  yt.buildSentences([{ start: 0, end: 1000, text: `a${'.'.repeat(50000)}${'"'.repeat(50000)}b` }]);
  assert.ok(Date.now() - started < 200);
});

test('unpunctuated speech is cut at a clause mark after 100 characters or before 200', () => {
  const yt = load();
  const line = (n, text) => ({ start: n * 1000, end: n * 1000 + 1000, text });
  const clauses = yt.buildSentences(Array.from({ length: 6 }, (_, n) => line(n, `part ${n} of a long run of words without a stop,`)));
  assert.ok(clauses.length > 1 && clauses.every((s) => s.text.length <= 200));
  assert.ok(clauses.slice(0, -1).every((s) => s.text.length >= 100 && s.text.endsWith(',')));
  const words = yt.buildSentences(Array.from({ length: 12 }, (_, n) => line(n, `word ${n} keeps going and going on`)));
  assert.ok(words.length > 1 && words.every((s) => s.text.length <= 200));
});

test('drops only trailing pause marks from translation lines', () => {
  const yt = load();
  const tidy = yt.subtitlePunctuation;
  assert.equal(tidy('好的，我们开始吧。'), '好的，我们开始吧');
  assert.equal(tidy('第一，第二；第三、第四：'), '第一，第二；第三、第四');
  assert.equal(tidy('真的吗？太好了！'), '真的吗？太好了！');
  assert.equal(tidy('然后……'), '然后……');
  assert.equal(tidy('他说：“走吧。”'), '他说：“走吧”');
  assert.equal(tidy('“走吧。”他说，'), '“走吧。”他说');
  assert.equal(tidy('售价 1,000 美元。'), '售价 1,000 美元');
  assert.equal(tidy('。'), '');
  // Non-Chinese targets keep their own punctuation.
  assert.equal(tidy('Hello, world.', 'en'), 'Hello, world.');
  assert.equal(tidy('Привет, мир.', 'ru'), 'Привет, мир.');
});

test('target language controls same-language skipping and Han sentence translation', () => {
  const yt = load();
  const text = JSON.stringify({ events: [{ tStartMs: 0, dDurationMs: 2000, segs: [{ utf8: '你好世界。' }] }] });
  const enText = JSON.stringify({ events: [{ tStartMs: 0, dDurationMs: 2000, segs: [{ utf8: 'Hello world.' }] }] });
  const cap = (url, body, lang) => yt.capture({ source: 'newrss-captions', url, text: body }, href, lang);

  // Chinese captions with English or Japanese target must be translated.
  const zhForEn = cap('/api/timedtext?v=abc&lang=zh-CN', text, 'en');
  assert.equal(zhForEn.sentences.length, 1);
  assert.deepEqual(plain(yt.nextBatches(zhForEn.sentences, new Map(), 0, 1, 'en')), [['你好世界。']]);
  const zhForJa = cap('/api/timedtext?v=abc&lang=zh-CN', text, 'ja');
  assert.deepEqual(plain(yt.nextBatches(zhForJa.sentences, new Map(), 0, 1, 'ja')), [['你好世界。']]);

  // Same primary language is shown as-is without translation.
  assert.equal(cap('/api/timedtext?v=abc&lang=en-US', enText, 'en').sentences.length, 0);
  assert.equal(cap('/api/timedtext?v=abc&lang=zh-TW', text, 'zh-Hans').sentences.length, 0);
  assert.equal(cap('/api/timedtext?v=abc&lang=zh-Hans', text, 'zh-Hant').sentences.length, 0);
  assert.equal(cap('/api/timedtext?v=abc&lang=pt-BR', enText, 'pt').sentences.length, 0);
});

test('long Latin, Cyrillic and Korean translations group by punctuation without losing spaces', () => {
  const yt = load();
  const en = 'As we can see right here, I have a clean pane listing all my spaces, and below that are all my agents, plus the conveniences I expect from tmux.';
  const sentence = { start: 0, end: 8000 };
  const cues = [
    { start: 0, end: 2000 }, { start: 2000, end: 4000 },
    { start: 4000, end: 6000 }, { start: 6000, end: 8000 },
  ];
  const enParts = [500, 2500, 4500, 6500].map((t) => yt.translationAt(en, sentence, cues.find((c) => c.start <= t && t < c.end), t, 'en'));
  assert.equal(enParts.length, 4);
  assert.ok(enParts.every((part) => part.length < en.length));
  assert.equal(enParts.join(' '), en);
  // Short sentence merges adjacent clauses with a space, never dropping spaces.
  const short = { start: 0, end: 3000 };
  const merged = yt.translationAt(en, short, short, 0, 'en');
  assert.ok(!merged.includes(',I') && !merged.includes(',and') && !merged.includes(',plus'));
  assert.ok(merged.includes(', I') || merged.includes(', and') || merged.includes(', plus'));
  // Unpunctuated very long Latin text splits on word boundaries instead of showing all 200 chars at once.
  const plainEn = 'word '.repeat(40).trim();
  const plainStart = yt.translationAt(plainEn, { start: 0, end: 9000 }, { start: 0, end: 9000 }, 0, 'en');
  const plainEnd = yt.translationAt(plainEn, { start: 0, end: 9000 }, { start: 0, end: 9000 }, 8500, 'en');
  assert.ok(plainStart.length < plainEn.length && plainEnd.length < plainEn.length);
  assert.ok(plainStart.includes(' '));

  // Cyrillic and Korean also split cleanly and keep spaces when merging.
  const ru = 'Как мы видим прямо здесь, у меня есть удобная панель со всеми пространствами, а ниже расположены все агенты, и это работает очень быстро.';
  const ruParts = [500, 3000, 5500, 7500].map((t) => yt.translationAt(ru, sentence, cues.find((c) => c.start <= t && t < c.end), t, 'ru'));
  assert.ok(new Set(ruParts).size >= 2);
  assert.ok(ruParts.every((part) => !/,\S/.test(part)));

  const ko = '여기에서 볼 수 있듯이, 모든 공간을 나열하는 깔끔한 창이 있고, 그 아래에는 모든 에이전트가 있으며, 편리하게 계속 사용할 수 있습니다.';
  const koParts = [500, 3000, 5500, 7500].map((t) => yt.translationAt(ko, sentence, cues.find((c) => c.start <= t && t < c.end), t, 'ko'));
  assert.ok(new Set(koParts).size >= 2);
  assert.ok(koParts.every((part) => !/,\S/.test(part)));
});

test('hook chooses target language human captions first, respecting Chinese script variants', async () => {
  const ar = { languageCode: 'ar' };
  const en = { languageCode: 'en-GB' };
  const zhHans = { languageCode: 'zh-Hans' };
  const zhTw = { languageCode: 'zh-TW' };
  const ja = { languageCode: 'ja' };
  const ptBr = { languageCode: 'pt-BR' };
  const asr = { languageCode: 'en', kind: 'asr' };
  const url = (lang, more = '') => `/api/timedtext?v=abc&lang=${lang}${more}`;

  // Traditional Chinese prefers zh-TW over zh-Hans, falling back to zh-Hans when zh-TW is absent.
  assert.deepEqual((await hookWithLanguage('zh-Hant', [zhHans, zhTw, asr], url('zh-Hans'))).switched,
    [{ languageCode: 'zh-TW', kind: '' }]);
  assert.deepEqual((await hookWithLanguage('zh-Hant', [zhHans, en, asr], url('en-GB'))).switched,
    [{ languageCode: 'zh-Hans', kind: '' }]);

  // Japanese target prefers Japanese human track; without it, falls back to spoken language, not Chinese.
  assert.deepEqual((await hookWithLanguage('ja', [zhHans, en, asr, ja], url('en-GB'))).switched,
    [{ languageCode: 'ja', kind: '' }]);
  assert.deepEqual((await hookWithLanguage('ja', [zhHans, en, asr], url('zh-Hans'))).switched,
    [{ languageCode: 'en-GB', kind: '' }]);

  // Portuguese matches regional variant pt-BR; English matches en-GB.
  assert.deepEqual((await hookWithLanguage('pt', [zhHans, asr, ptBr], url('zh-Hans'))).switched,
    [{ languageCode: 'pt-BR', kind: '' }]);
  assert.deepEqual((await hookWithLanguage('en', [zhHans, en, asr], url('zh-Hans'))).switched,
    [{ languageCode: 'en-GB', kind: '' }]);

  // Invalid configured code falls back to simplified Chinese.
  assert.deepEqual((await hookWithLanguage('xx', [zhTw, zhHans], url('zh-TW'))).switched,
    [{ languageCode: 'zh-Hans', kind: '' }]);
});

test('failure pill format defaults to Chinese when omitted and accepts custom localized format', () => {
  const yt = load();
  // Omitted / undefined / invalid template keeps exact existing Chinese behavior.
  assert.equal(yt.formatFailure('HTTP 500'), '字幕翻译失败：HTTP 500，点击重试');
  assert.equal(yt.formatFailure('HTTP 500', undefined), '字幕翻译失败：HTTP 500，点击重试');
  assert.equal(yt.formatFailure('HTTP 500', 'no placeholder'), '字幕翻译失败：HTTP 500，点击重试');
  // Custom English template replaces {error} safely (including replacement-pattern chars like $&).
  assert.equal(
    yt.formatFailure('HTTP 401 $&', 'Subtitle translation failed: {error}. Click to retry'),
    'Subtitle translation failed: HTTP 401 $&. Click to retry',
  );
});
