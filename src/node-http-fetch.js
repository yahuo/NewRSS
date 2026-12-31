const http = require('node:http');
const https = require('node:https');
const zlib = require('node:zlib');

const NULL_BODY_STATUSES = new Set([204, 205, 304]);

// Cloudflare in front of app-api.ft.com rejects a request unless `Host` is the
// first header and header names keep their conventional casing. undici
// lowercases every header name and node's http client appends `Host` last, so
// this transport sends the request the way curl does.
const toHeaderName = (name) =>
  String(name)
    .toLowerCase()
    .split('-')
    .map((part) => (part ? part[0].toUpperCase() + part.slice(1) : part))
    .join('-');

const collectHeaderEntries = (headers) => {
  if (!headers) {
    return [];
  }

  if (typeof headers.entries === 'function') {
    return Array.from(headers.entries());
  }

  return Object.entries(headers);
};

const readNodeResponseBuffer = (nodeResponse) =>
  new Promise((resolve, reject) => {
    const chunks = [];
    nodeResponse.on('data', (chunk) => chunks.push(chunk));
    nodeResponse.on('end', () => resolve(Buffer.concat(chunks)));
    nodeResponse.on('error', reject);
  });

const decompressBuffer = (buffer, contentEncoding) => {
  const encoding = String(contentEncoding || '').toLowerCase();
  if (encoding === 'gzip') {
    return zlib.gunzipSync(buffer);
  }
  if (encoding === 'deflate') {
    return zlib.inflateSync(buffer);
  }
  if (encoding === 'br') {
    return zlib.brotliDecompressSync(buffer);
  }
  return buffer;
};

const fetchViaNodeHttp = (rawUrl, init = {}) =>
  new Promise((resolve, reject) => {
    const url = new URL(rawUrl);
    const transport = url.protocol === 'http:' ? http : https;
    const headers = [['Host', url.host]];
    const seenNames = new Set(['host']);

    for (const [name, value] of collectHeaderEntries(init.headers)) {
      const normalizedName = String(name).toLowerCase();
      if (seenNames.has(normalizedName)) {
        continue;
      }
      seenNames.add(normalizedName);
      headers.push([toHeaderName(name), value]);
    }

    const request = transport.request(url, {
      method: init.method || 'GET',
      headers,
    });

    if (init.signal) {
      if (init.signal.aborted) {
        request.destroy();
      } else {
        init.signal.addEventListener('abort', () => request.destroy(), { once: true });
      }
    }

    request.on('error', reject);
    request.on('response', (nodeResponse) => {
      const responseHeaders = new Headers();
      for (let index = 0; index < nodeResponse.rawHeaders.length; index += 2) {
        responseHeaders.append(nodeResponse.rawHeaders[index], nodeResponse.rawHeaders[index + 1]);
      }

      readNodeResponseBuffer(nodeResponse)
        .then((buffer) => {
          const status = nodeResponse.statusCode;
          if (NULL_BODY_STATUSES.has(status)) {
            resolve(new Response(null, { status, headers: responseHeaders }));
            return;
          }

          const body = buffer.length
            ? decompressBuffer(buffer, responseHeaders.get('content-encoding'))
            : Buffer.alloc(0);
          resolve(new Response(Buffer.from(body), { status, headers: responseHeaders }));
        })
        .catch(reject);
    });

    request.end();
  });

module.exports = {
  fetchViaNodeHttp,
};