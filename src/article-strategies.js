const { fetchViaNodeHttp } = require('./node-http-fetch');

const ECONOMIST_MIRROR_PREFIX = 'https://freedium-mirror.cfd/';
const FT_CONTENT_API_PREFIX = 'https://app-api.ft.com/__content/v6/article/';
const FT_ARTICLE_ID_PATTERN = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
const NYTIMES_USER_AGENT = 'Mozilla/5.0 (compatible; Google-InspectionTool/1.0)';
const HYPEBEAST_RSS_FOOTER_PATTERN = /\bread more at hypebeast\s*$/i;
const SLASHDOT_RSS_FOOTER_PATTERN = /^read more of this story at slashdot\.?$/i;

const matchesDomain = (hostname, domain) =>
  hostname === domain || hostname.endsWith(`.${domain}`);

const isNewYorkTimesLiveUrl = (url) => {
  let parsedUrl;
  try {
    parsedUrl = new URL(url);
  } catch {
    return false;
  }

  return matchesDomain(parsedUrl.hostname.toLowerCase(), 'nytimes.com') && parsedUrl.pathname.startsWith('/live/');
};

const mergeNewYorkerBody = (document) => {
  const containers = Array.from(document.querySelectorAll('.body__inner-container'));
  if (containers.length < 2) {
    return;
  }

  const primary = containers[0];
  for (const container of containers.slice(1)) {
    while (container.firstChild) {
      primary.appendChild(container.firstChild);
    }
    container.remove();
  }
};

const exposeForeignPolicyBody = (document) => {
  const preview = document.querySelector('div.content-ungated');
  if (!preview) {
    return;
  }

  preview.remove();
  document.querySelector('div.content-gated')?.classList.remove('content-gated');
};

const removeNewYorkTimesAds = (document) => {
  const ads = document.querySelectorAll(
    'div#top-wrapper, div#bottom-wrapper, div#dock-container, div[data-testid^="Dropzone-"]'
  );
  ads.forEach((element) => element.remove());

  document.querySelectorAll('div[class]').forEach((element) => {
    const isAdContainer = Array.from(element.classList).some(
      (className) =>
        className === 'ad-wrapper' || className.endsWith('-ad-wrapper') || className.startsWith('adunit_')
    );
    if (isAdContainer) {
      element.remove();
    }
  });

  document.querySelectorAll('div[data-testid="StandardAd"]').forEach((element) => {
    const container = element.parentElement;
    if (container?.matches('div[class^="css-"]')) {
      container.remove();
    } else {
      element.remove();
    }
  });
};

const buildEconomistMirrorUrl = (url) => `${ECONOMIST_MIRROR_PREFIX}${new URL(url).toString()}`;

const resolveFtContentApiUrl = (url) => {
  let parsedUrl;
  try {
    parsedUrl = new URL(url);
  } catch {
    return url;
  }

  const articleId = parsedUrl.pathname.match(/^\/content\/([^/]+)\/?$/)?.[1];
  if (!articleId || !FT_ARTICLE_ID_PATTERN.test(articleId)) {
    return url;
  }

  return `${FT_CONTENT_API_PREFIX}${articleId}?useVanities=false`;
};

const escapeFtHtmlText = (value) =>
  String(value).replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;');

const escapeFtHtmlAttribute = (value) => escapeFtHtmlText(value).replace(/"/g, '&quot;');

const renderFtBodyNode = (node) => {
  const childrenHtml = (node.children || []).map(renderFtBodyNode).join('');

  switch (node.type) {
    case 'text':
      return escapeFtHtmlText(node.value || '');
    case 'link':
      return `<a href="${escapeFtHtmlAttribute(node.url || '')}">${childrenHtml}</a>`;
    case 'emphasis':
      return `<em>${childrenHtml}</em>`;
    case 'paragraph':
      return `<p>${childrenHtml}</p>`;
    default:
      return childrenHtml;
  }
};

const transformFtArticleResponse = (text) => {
  let payload;
  try {
    payload = JSON.parse(text);
  } catch {
    throw new Error('ft content api returned a non-JSON response');
  }

  const content = payload?.data?.content;
  const tree = content?.body?.structured?.tree;
  if (!tree) {
    throw new Error('ft content api response has no article body');
  }

  const escapedTitle = escapeFtHtmlText(content.title || '');
  const mainImage = content.mainImage?.url
    ? `<img src="${escapeFtHtmlAttribute(content.mainImage.url)}" alt="${escapeFtHtmlAttribute(content.mainImage.altText || content.mainImage.caption || '')}">`
    : '';

  return `<!doctype html>
<html>
  <head><title>${escapedTitle}</title></head>
  <body>
    <article>
      <h1>${escapedTitle}</h1>
      ${mainImage}
      ${renderFtBodyNode(tree)}
    </article>
  </body>
</html>`;
};

const validateEconomistMirrorDocument = (document) => {
  const errorCard = document.querySelector('.error-card');
  if (!errorCard || document.querySelector('article')) {
    return;
  }

  const message =
    errorCard.querySelector('.error-message')?.textContent?.trim() ||
    errorCard.querySelector('.error-title')?.textContent?.trim() ||
    'mirror returned an error page';
  throw new Error(`economist mirror failed: ${message}`);
};

const isEmptyParagraph = (element) =>
  element.tagName === 'P' &&
  !element.querySelector('img, video, iframe, audio, source') &&
  !element.textContent.trim();

const isSlashdotDiscussIframe = (element) => {
  if (element.tagName !== 'IFRAME') {
    return false;
  }

  try {
    const parsedUrl = new URL(element.getAttribute('src') || '');
    return matchesDomain(parsedUrl.hostname.toLowerCase(), 'slashdot.org');
  } catch {
    return false;
  }
};

const isSlashdotReadMoreParagraph = (element) =>
  element.tagName === 'P' &&
  SLASHDOT_RSS_FOOTER_PATTERN.test(element.textContent.replace(/\s+/g, ' ').trim());

const isSlashdotShareBlock = (element) =>
  element.tagName === 'DIV' && element.classList.contains('share_submission');

const removeSlashdotRssFooter = (document) => {
  const { body } = document;
  if (!body) {
    return;
  }

  let removedFooter = false;
  const trailingNodes = [];

  for (let node = body.lastChild; node; ) {
    const previous = node.previousSibling;
    if (node.nodeType === 3 && !node.textContent.trim()) {
      trailingNodes.push(node);
      node = previous;
      continue;
    }

    if (node.nodeType === 1) {
      if (isEmptyParagraph(node)) {
        trailingNodes.push(node);
        node = previous;
        continue;
      }

      if (
        isSlashdotDiscussIframe(node) ||
        isSlashdotReadMoreParagraph(node) ||
        isSlashdotShareBlock(node)
      ) {
        node.remove();
        for (const trailingNode of trailingNodes) {
          trailingNode.remove();
        }
        trailingNodes.length = 0;
        removedFooter = true;
        node = previous;
        continue;
      }
    }

    break;
  }

  if (removedFooter) {
    for (const trailingNode of trailingNodes) {
      trailingNode.remove();
    }
  }
};

const ARTICLE_STRATEGIES = [
  {
    name: 'economist',
    domain: 'economist.com',
    preferPage: true,
    resolveFetchUrl: buildEconomistMirrorUrl,
    prepareDocument: validateEconomistMirrorDocument,
  },
  {
    name: 'ft',
    domain: 'ft.com',
    preferPage: true,
    resolveFetchUrl: resolveFtContentApiUrl,
    fetchImpl: fetchViaNodeHttp,
    transformResponse: transformFtArticleResponse,
  },
  {
    name: 'new-yorker',
    domain: 'newyorker.com',
    preferPage: true,
    prepareDocument: mergeNewYorkerBody,
  },
  {
    name: 'foreign-policy',
    domain: 'foreignpolicy.com',
    preferPage: true,
    prepareDocument: exposeForeignPolicyBody,
  },
  {
    name: 'new-york-times',
    domain: 'nytimes.com',
    preferPage: true,
    userAgent: NYTIMES_USER_AGENT,
    prepareDocument: removeNewYorkTimesAds,
  },
  {
    name: 'hypebeast',
    domain: 'hypebeast.com',
    acceptTruncatedEmbeddedContent: (text) => HYPEBEAST_RSS_FOOTER_PATTERN.test(text),
  },
  {
    name: 'slashdot',
    domain: 'slashdot.org',
    minEmbeddedContentLength: 1,
    acceptTruncatedEmbeddedContent: () => true,
    prepareEmbeddedDocument: removeSlashdotRssFooter,
  },
];

const getArticleStrategy = (url) => {
  let hostname;
  try {
    hostname = new URL(url).hostname.toLowerCase();
  } catch {
    return null;
  }

  return ARTICLE_STRATEGIES.find((strategy) => matchesDomain(hostname, strategy.domain)) || null;
};

module.exports = {
  ECONOMIST_MIRROR_PREFIX,
  FT_CONTENT_API_PREFIX,
  NYTIMES_USER_AGENT,
  getArticleStrategy,
  isNewYorkTimesLiveUrl,
};
