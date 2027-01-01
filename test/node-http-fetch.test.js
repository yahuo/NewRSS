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

test('fetchViaNodeHttp routes through an http proxy with a CONNECT tunnel', async () => {
  const net = require('node:net');
  const origin = http.createServer((request, response) => {
    response.writeHead(200, { 'content-type': 'text/plain' });
    response.end('proxied body');
  });
  await new Promise((resolve) => origin.listen(0, '127.0.0.1', resolve));
  const originPort = origin.address().port;

  let connectRequests = 0;
  const proxy = http.createServer();
  proxy.on('connect', (request, clientSocket) => {
    connectRequests += 1;
    const [hostname, port] = request.url.split(':');
    const target = net.connect(Number(port), hostname, () => {
      clientSocket.write('HTTP/1.1 200 Connection Established\r\n\r\n');
      target.pipe(clientSocket);
      clientSocket.pipe(target);
    });
    target.on('error', () => clientSocket.destroy());
    clientSocket.on('error', () => target.destroy());
  });
  await new Promise((resolve) => proxy.listen(0, '127.0.0.1', resolve));
  const proxyPort = proxy.address().port;

  try {
    const result = await fetchViaNodeHttp(`http://127.0.0.1:${originPort}/proxied`, {
      proxyUrl: `http://127.0.0.1:${proxyPort}`,
      headers: new Headers({ 'user-agent': 'NewRSS test' }),
    });

    assert.equal(result.status, 200);
    assert.equal(await result.text(), 'proxied body');
    assert.equal(connectRequests, 1);
  } finally {
    proxy.closeAllConnections?.();
    proxy.close();
    origin.closeAllConnections?.();
    origin.close();
  }
});

test('fetchViaNodeHttp routes through a socks5 proxy', async () => {
  const net = require('node:net');
  const origin = http.createServer((request, response) => {
    response.writeHead(200, { 'content-type': 'text/plain' });
    response.end('socks5 body');
  });
  await new Promise((resolve) => origin.listen(0, '127.0.0.1', resolve));
  const originPort = origin.address().port;

  const socks5 = net.createServer((socket) => {
    socket.on('error', () => socket.destroy());
    let buffer = Buffer.alloc(0);
    let phase = 'greeting';
    socket.on('data', (data) => {
      if (phase === 'tunnel') {
        return;
      }
      buffer = Buffer.concat([buffer, data]);
      if (phase === 'greeting') {
        if (buffer.length < 3) {
          return;
        }
        socket.write(Buffer.from([0x05, 0x00]));
        buffer = buffer.slice(3);
        phase = 'connect';
      }
      if (buffer.length < 7) {
        return;
      }
      const hostLength = buffer[4];
      if (buffer.length < 7 + hostLength) {
        return;
      }
      const hostname = buffer.slice(5, 5 + hostLength).toString();
      const port = buffer.readUInt16BE(5 + hostLength);
      const rest = buffer.slice(7 + hostLength);
      phase = 'tunnel';
      const target = net.connect(port, hostname, () => {
        const reply = Buffer.alloc(10);
        reply.writeUInt8(0x05, 0);
        reply.writeUInt8(0x00, 1);
        reply.writeUInt8(0x00, 2);
        reply.writeUInt8(0x01, 3);
        reply.writeUInt16BE(0, 4);
        reply.writeUInt16BE(port, 8);
        socket.write(reply);
        if (rest.length) {
          target.write(rest);
        }
        target.pipe(socket);
        socket.pipe(target);
      });
      target.on('error', () => socket.destroy());
    });
  });
  await new Promise((resolve) => socks5.listen(0, '127.0.0.1', resolve));
  const socks5Port = socks5.address().port;

  try {
    const result = await fetchViaNodeHttp(`http://127.0.0.1:${originPort}/socks5`, {
      proxyUrl: `socks5://127.0.0.1:${socks5Port}`,
    });

    assert.equal(result.status, 200);
    assert.equal(await result.text(), 'socks5 body');
  } finally {
    socks5.closeAllConnections?.();
    socks5.close();
    origin.closeAllConnections?.();
    origin.close();
  }
});

test('fetchViaNodeHttp sends Proxy-Authorization for authenticated http proxies', async () => {
  const net = require('node:net');
  const origin = http.createServer((request, response) => {
    response.writeHead(200, { 'content-type': 'text/plain' });
    response.end('authed connect body');
  });
  await new Promise((resolve) => origin.listen(0, '127.0.0.1', resolve));
  const originPort = origin.address().port;

  let receivedAuth = null;
  const proxy = http.createServer();
  proxy.on('connect', (request, clientSocket) => {
    receivedAuth = request.headers['proxy-authorization'] || null;
    if (receivedAuth !== `Basic ${Buffer.from('alice:s:ecret').toString('base64')}`) {
      clientSocket.write('HTTP/1.1 407 Proxy Authentication Required\r\n\r\n');
      clientSocket.destroy();
      return;
    }
    const [hostname, port] = request.url.split(':');
    const target = net.connect(Number(port), hostname, () => {
      clientSocket.write('HTTP/1.1 200 Connection Established\r\n\r\n');
      target.pipe(clientSocket);
      clientSocket.pipe(target);
    });
    target.on('error', () => clientSocket.destroy());
    clientSocket.on('error', () => target.destroy());
  });
  await new Promise((resolve) => proxy.listen(0, '127.0.0.1', resolve));
  const proxyPort = proxy.address().port;

  try {
    const result = await fetchViaNodeHttp(`http://127.0.0.1:${originPort}/authed`, {
      proxyUrl: `http://alice:s%3Aecret@127.0.0.1:${proxyPort}`,
    });

    assert.equal(result.status, 200);
    assert.equal(await result.text(), 'authed connect body');
    assert.equal(receivedAuth, `Basic ${Buffer.from('alice:s:ecret').toString('base64')}`);
  } finally {
    proxy.closeAllConnections?.();
    proxy.close();
    origin.closeAllConnections?.();
    origin.close();
  }
});

test('fetchViaNodeHttp handles authenticated socks5 proxies and split handshake chunks', async () => {
  const net = require('node:net');
  const origin = http.createServer((request, response) => {
    response.writeHead(200, { 'content-type': 'text/plain' });
    response.end('authed socks5 body');
  });
  await new Promise((resolve) => origin.listen(0, '127.0.0.1', resolve));
  const originPort = origin.address().port;

  let receivedCreds = null;
  const socks5 = net.createServer((socket) => {
    socket.on('error', () => socket.destroy());
    let buffer = Buffer.alloc(0);
    let phase = 'greeting';
    socket.on('data', (data) => {
      if (phase === 'tunnel') {
        return;
      }
      buffer = Buffer.concat([buffer, data]);
      if (phase === 'greeting') {
        if (buffer.length < 2 || buffer.length < 2 + buffer[1]) {
          return;
        }
        const nMethods = buffer[1];
        const methods = buffer.subarray(2, 2 + nMethods);
        assert.ok(methods.includes(0x02));
        buffer = buffer.subarray(2 + nMethods);
        phase = 'auth';
        // Send the 2-byte greeting reply split across two separate writes.
        socket.write(Buffer.from([0x05]));
        setTimeout(() => socket.write(Buffer.from([0x02])), 10);
        return;
      }
      if (phase === 'auth') {
        if (buffer.length < 2) {
          return;
        }
        const userLen = buffer[1];
        if (buffer.length < 3 + userLen) {
          return;
        }
        const passLen = buffer[2 + userLen];
        if (buffer.length < 3 + userLen + passLen) {
          return;
        }
        const user = buffer.subarray(2, 2 + userLen).toString('utf8');
        const pass = buffer.subarray(3 + userLen, 3 + userLen + passLen).toString('utf8');
        receivedCreds = { user, pass };
        buffer = buffer.subarray(3 + userLen + passLen);
        phase = 'connect';
        socket.write(Buffer.from([0x01]));
        setTimeout(() => socket.write(Buffer.from([0x00])), 10);
        return;
      }
      if (buffer.length < 7) {
        return;
      }
      const hostLength = buffer[4];
      if (buffer.length < 7 + hostLength) {
        return;
      }
      const hostname = buffer.subarray(5, 5 + hostLength).toString();
      const port = buffer.readUInt16BE(5 + hostLength);
      const rest = buffer.subarray(7 + hostLength);
      phase = 'tunnel';
      const target = net.connect(port, hostname, () => {
        const reply = Buffer.alloc(10);
        reply.writeUInt8(0x05, 0);
        reply.writeUInt8(0x00, 1);
        reply.writeUInt8(0x00, 2);
        reply.writeUInt8(0x01, 3);
        reply.writeUInt16BE(0, 4);
        reply.writeUInt16BE(port, 8);
        socket.write(reply.subarray(0, 3));
        setTimeout(() => {
          socket.write(reply.subarray(3));
          if (rest.length) {
            target.write(rest);
          }
          target.pipe(socket);
          socket.pipe(target);
        }, 10);
      });
      target.on('error', () => socket.destroy());
    });
  });
  await new Promise((resolve) => socks5.listen(0, '127.0.0.1', resolve));
  const socks5Port = socks5.address().port;

  try {
    const result = await fetchViaNodeHttp(`http://127.0.0.1:${originPort}/socks5-auth`, {
      proxyUrl: `socks5://bob:p%40ss@127.0.0.1:${socks5Port}`,
    });

    assert.equal(result.status, 200);
    assert.equal(await result.text(), 'authed socks5 body');
    assert.deepEqual(receivedCreds, { user: 'bob', pass: 'p@ss' });
  } finally {
    socks5.closeAllConnections?.();
    socks5.close();
    origin.closeAllConnections?.();
    origin.close();
  }
});

test('fetchViaNodeHttp closes stalled proxy sockets when aborted during handshake', async () => {
  const net = require('node:net');

  for (const protocol of ['http', 'socks5']) {
    let peerClosedResolve;
    const peerClosed = new Promise((resolve) => {
      peerClosedResolve = resolve;
    });
    const stalledProxy = net.createServer((socket) => {
      socket.resume();
      socket.on('close', () => peerClosedResolve(true));
      socket.on('error', () => {});
    });
    await new Promise((resolve) => stalledProxy.listen(0, '127.0.0.1', resolve));
    const proxyPort = stalledProxy.address().port;

    try {
      const controller = new AbortController();
      const timer = setTimeout(() => controller.abort(), 50);
      await assert.rejects(
        fetchViaNodeHttp('https://app-api.ft.com/__content/v6/article/test', {
          proxyUrl: `${protocol}://127.0.0.1:${proxyPort}`,
          signal: controller.signal,
        }),
        /abort/i
      );
      clearTimeout(timer);

      const closed = await Promise.race([
        peerClosed,
        new Promise((resolve) => setTimeout(() => resolve(false), 1000)),
      ]);
      assert.equal(closed, true, `${protocol} proxy socket should close after abort`);
    } finally {
      stalledProxy.closeAllConnections?.();
      stalledProxy.close();
    }
  }
});

test('fetchViaNodeHttp connects to IPv6 literal http and socks5 proxies', async () => {
  const net = require('node:net');
  const origin = http.createServer((request, response) => {
    response.writeHead(200, { 'content-type': 'text/plain' });
    response.end('ipv6 proxied body');
  });
  await new Promise((resolve) => origin.listen(0, '127.0.0.1', resolve));
  const originPort = origin.address().port;

  const httpProxy = http.createServer();
  httpProxy.on('connect', (request, clientSocket) => {
    const [hostname, port] = request.url.split(':');
    const target = net.connect(Number(port), hostname, () => {
      clientSocket.write('HTTP/1.1 200 Connection Established\r\n\r\n');
      target.pipe(clientSocket);
      clientSocket.pipe(target);
    });
    target.on('error', () => clientSocket.destroy());
    clientSocket.on('error', () => target.destroy());
  });
  await new Promise((resolve) => httpProxy.listen(0, '::1', resolve));

  const socks5Proxy = net.createServer((socket) => {
    socket.on('error', () => socket.destroy());
    socket.once('data', () => {
      socket.write(Buffer.from([0x05, 0x00]));
      socket.once('data', (req) => {
        const hostLen = req[4];
        const hostname = req.subarray(5, 5 + hostLen).toString();
        const port = req.readUInt16BE(5 + hostLen);
        const target = net.connect(port, hostname, () => {
          const reply = Buffer.from([0x05, 0x00, 0x00, 0x01, 127, 0, 0, 1, 0, 0]);
          reply.writeUInt16BE(port, 8);
          socket.write(reply);
          target.pipe(socket);
          socket.pipe(target);
        });
        target.on('error', () => socket.destroy());
      });
    });
  });
  await new Promise((resolve) => socks5Proxy.listen(0, '::1', resolve));

  try {
    const httpRes = await fetchViaNodeHttp(`http://127.0.0.1:${originPort}/v6-http`, {
      proxyUrl: `http://[::1]:${httpProxy.address().port}`,
    });
    assert.equal(httpRes.status, 200);
    assert.equal(await httpRes.text(), 'ipv6 proxied body');

    const socksRes = await fetchViaNodeHttp(`http://127.0.0.1:${originPort}/v6-socks5`, {
      proxyUrl: `socks5://[::1]:${socks5Proxy.address().port}`,
    });
    assert.equal(socksRes.status, 200);
    assert.equal(await socksRes.text(), 'ipv6 proxied body');
  } finally {
    httpProxy.closeAllConnections?.();
    httpProxy.close();
    socks5Proxy.closeAllConnections?.();
    socks5Proxy.close();
    origin.closeAllConnections?.();
    origin.close();
  }
});