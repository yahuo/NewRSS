const test = require('node:test');
const assert = require('node:assert/strict');
const http = require('node:http');

const { fetchViaNodeHttp } = require('../src/node-http-fetch');

test('fetchViaNodeHttp sends Host first with conventional header casing', async () => {
  let rawHeaders;
  const server = http.createServer((request, response) => {
    rawHeaders = request.rawHeaders;
    response.writeHead(200, { 'content-type': 'text/plain' });
    response.end('ok body');
  });
  await new Promise((resolve) => server.listen(0, '127.0.0.1', resolve));

  try {
    const port = server.address().port;
    const result = await fetchViaNodeHttp(`http://127.0.0.1:${port}/test`, {
      headers: new Headers({ 'user-agent': 'NewRSS test', accept: 'text/html' }),
    });

    assert.equal(result.status, 200);
    assert.equal(await result.text(), 'ok body');

    const headerNames = [];
    for (let index = 0; index < rawHeaders.length; index += 2) {
      headerNames.push(rawHeaders[index]);
    }
    assert.equal(headerNames[0], 'Host');
    assert.equal(rawHeaders[1], `127.0.0.1:${port}`);
    assert.ok(headerNames.includes('User-Agent'));
    assert.ok(headerNames.includes('Accept'));
    for (const name of headerNames) {
      assert.match(name, /^[A-Z][a-z]+(-[A-Z][a-z]+)*$/, `${name} lost its casing`);
    }
  } finally {
    server.close();
  }
});

test('fetchViaNodeHttp decompresses gzip responses and reports error statuses', async () => {
  const zlib = require('node:zlib');
  const server = http.createServer((request, response) => {
    if (request.url === '/missing') {
      response.writeHead(404);
      response.end('not found body');
      return;
    }
    response.writeHead(200, { 'content-encoding': 'gzip' });
    response.end(zlib.gzipSync(Buffer.from('gzip body')));
  });
  await new Promise((resolve) => server.listen(0, '127.0.0.1', resolve));

  try {
    const port = server.address().port;
    const gzipResult = await fetchViaNodeHttp(`http://127.0.0.1:${port}/gz`);
    assert.equal(gzipResult.status, 200);
    assert.equal(await gzipResult.text(), 'gzip body');

    const missingResult = await fetchViaNodeHttp(`http://127.0.0.1:${port}/missing`);
    assert.equal(missingResult.status, 404);
    assert.equal(await missingResult.text(), 'not found body');
  } finally {
    server.close();
  }
});