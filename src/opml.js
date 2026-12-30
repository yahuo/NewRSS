const { JSDOM } = require('jsdom');
const { normalizeFolderPath, normalizeWhitespace } = require('./utils');

const normalizeFolderSegment = (value) => normalizeWhitespace(value);

const joinFolderPath = (parts) => normalizeFolderPath(parts.join('/'));

const parseOpml = (xml) => {
  const dom = new JSDOM(xml, { contentType: 'text/xml' });
  const { document } = dom.window;
  const parserError = document.querySelector('parsererror');

  if (parserError) {
    throw new Error('invalid OPML');
  }

  const body = document.querySelector('body');
  if (!body) {
    throw new Error('OPML body missing');
  }

  const entries = [];

  const walk = (node, folderParts) => {
    const xmlUrl = node.getAttribute('xmlUrl') || node.getAttribute('xmlurl') || '';
    const text = node.getAttribute('text') || node.getAttribute('title') || '';
    const nextParts = xmlUrl ? folderParts : [...folderParts, normalizeFolderSegment(text)];

    if (xmlUrl) {
      entries.push({
        sourceUrl: xmlUrl.trim(),
        title: normalizeFolderSegment(text),
        folder: joinFolderPath(folderParts),
      });
    }

    for (const child of node.children) {
      if (child.tagName === 'outline') {
        walk(child, nextParts);
      }
    }
  };

  for (const outline of body.children) {
    if (outline.tagName === 'outline') {
      walk(outline, []);
    }
  }

  return entries;
};

const invalidOpmlError = (message) => {
  const error = new Error(message);
  error.code = 'VALIDATION_ERROR';
  return error;
};

const parseSubscriptionsOpml = (xml) => {
  let dom;
  try {
    dom = new JSDOM(xml, { contentType: 'text/xml' });
  } catch {
    throw invalidOpmlError('invalid OPML');
  }

  const { document } = dom.window;
  const parserError = document.querySelector('parsererror');

  if (parserError) {
    throw invalidOpmlError('invalid OPML');
  }

  const root = document.documentElement;
  if (!root || root.tagName.toLowerCase() !== 'opml') {
    throw invalidOpmlError('invalid OPML');
  }

  const body = document.querySelector('body');
  if (!body) {
    throw invalidOpmlError('invalid OPML: body missing');
  }

  const entries = [];

  const walk = (node, folders) => {
    const hasXmlUrlAttr = node.hasAttribute('xmlUrl') || node.hasAttribute('xmlurl');
    const outlineType = (node.getAttribute('type') || '').trim().toLowerCase();
    const isFeedOutline = hasXmlUrlAttr || outlineType === 'rss' || outlineType === 'atom';
    const xmlUrl = (node.getAttribute('xmlUrl') || node.getAttribute('xmlurl') || '').trim();
    const title = (node.getAttribute('title') || node.getAttribute('text') || '').trim();

    if (isFeedOutline) {
      let folder = '';
      for (let i = folders.length - 1; i >= 0; i -= 1) {
        if (folders[i]) {
          folder = folders[i];
          break;
        }
      }
      entries.push({
        url: xmlUrl,
        title: title || xmlUrl,
        folder,
      });
    }

    const nextFolders = [...folders, isFeedOutline ? '' : title];
    for (const child of node.children) {
      if (child.tagName === 'outline') {
        walk(child, nextFolders);
      }
    }
  };

  for (const outline of body.children) {
    if (outline.tagName === 'outline') {
      walk(outline, []);
    }
  }

  return entries;
};

const renderSubscriptionsOpml = (subscriptions = [], folders = []) => {
  const ungrouped = [];
  const grouped = new Map();

  for (const subscription of subscriptions) {
    const folder = String(subscription.folder || '');
    if (!folder) {
      ungrouped.push(subscription);
      continue;
    }
    if (!grouped.has(folder)) {
      grouped.set(folder, []);
    }
    grouped.get(folder).push(subscription);
  }

  const orderedFolders = [];
  const seenFolders = new Set();
  for (const folder of Array.isArray(folders) ? folders : []) {
    const name = String(folder || '');
    if (name && grouped.has(name) && !seenFolders.has(name)) {
      seenFolders.add(name);
      orderedFolders.push(name);
    }
  }
  for (const folder of grouped.keys()) {
    if (!seenFolders.has(folder)) {
      seenFolders.add(folder);
      orderedFolders.push(folder);
    }
  }

  const formatOutline = (subscription, indent) => {
    const title = escapeXml(subscription.title || subscription.url);
    const url = escapeXml(subscription.url);
    return `${indent}<outline type="rss" text="${title}" title="${title}" xmlUrl="${url}" />`;
  };

  const lines = [
    '<?xml version="1.0" encoding="UTF-8"?>',
    '<opml version="2.0">',
    '  <head>',
    '    <title>NewRSS Subscriptions</title>',
    '  </head>',
    '  <body>',
  ];

  for (const subscription of ungrouped) {
    lines.push(formatOutline(subscription, '    '));
  }

  for (const folder of orderedFolders) {
    const items = grouped.get(folder);
    const escapedFolder = escapeXml(folder);
    lines.push(`    <outline text="${escapedFolder}" title="${escapedFolder}">`);
    for (const subscription of items) {
      lines.push(formatOutline(subscription, '      '));
    }
    lines.push('    </outline>');
  }

  lines.push('  </body>', '</opml>');
  return lines.join('\n');
};

const removeInvalidXmlCharacters = (value) =>
  String(value).replace(
    /[^\u0009\u000A\u000D\u0020-\uD7FF\uE000-\uFFFD\u{10000}-\u{10FFFF}]/gu,
    ''
  );

const escapeXml = (value) =>
  removeInvalidXmlCharacters(value)
    .replace(/&/g, '&amp;')
    .replace(/</g, '&lt;')
    .replace(/>/g, '&gt;')
    .replace(/"/g, '&quot;')
    .replace(/'/g, '&apos;')
    .replace(/\r/g, '&#13;')
    .replace(/\n/g, '&#10;')
    .replace(/\t/g, '&#9;');

module.exports = {
  parseOpml,
  parseSubscriptionsOpml,
  renderSubscriptionsOpml,
};
