const http = require('node:http');
const https = require('node:https');
const zlib = require('node:zlib');
const net = require('node:net');
const tls = require('node:tls');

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

const defaultPortFor = (url) => (url.port ? Number(url.port) : url.protocol === 'https:' ? 443 : 80);

const abortError = (signal) =>
  signal?.reason || new DOMException('This operation was aborted', 'AbortError');

const proxyAuthorizationHeader = (proxy) => {
  if (!proxy.username && !proxy.password) {
    return null;
  }
  const credentials = `${decodeURIComponent(proxy.username)}:${decodeURIComponent(proxy.password)}`;
  return `Basic ${Buffer.from(credentials, 'utf8').toString('base64')}`;
};

const createSocketReader = (socket) => {
  let buffer = Buffer.alloc(0);
  let closedError = null;
  let waiter = null;

  const settleWaiter = () => {
    if (!waiter) {
      return;
    }
    if (buffer.length >= waiter.length) {
      const { length, resolve } = waiter;
      waiter = null;
      const chunk = buffer.subarray(0, length);
      buffer = buffer.subarray(length);
      resolve(chunk);
      return;
    }
    if (closedError) {
      const { reject } = waiter;
      waiter = null;
      reject(closedError);
    }
  };

  const onData = (chunk) => {
    buffer = Buffer.concat([buffer, chunk]);
    settleWaiter();
  };
  const onError = (error) => {
    closedError = closedError || error;
    settleWaiter();
  };
  const onEnd = () => {
    closedError = closedError || new Error('socks5 proxy closed connection during handshake');
    settleWaiter();
  };

  socket.on('data', onData);
  socket.once('error', onError);
  socket.once('end', onEnd);
  socket.once('close', onEnd);

  return {
    readExact(length) {
      if (buffer.length >= length) {
        const chunk = buffer.subarray(0, length);
        buffer = buffer.subarray(length);
        return Promise.resolve(chunk);
      }
      if (closedError) {
        return Promise.reject(closedError);
      }
      return new Promise((resolve, reject) => {
        waiter = { length, resolve, reject };
      });
    },
    release() {
      socket.off('data', onData);
      socket.off('error', onError);
      socket.off('end', onEnd);
      socket.off('close', onEnd);
      if (buffer.length > 0 && !socket.destroyed) {
        socket.pause();
        socket.unshift(buffer);
        buffer = Buffer.alloc(0);
      }
    },
  };
};

const socks5Handshake = async (socket, proxy, url, targetPort) => {
  const reader = createSocketReader(socket);
  try {
    const hasAuth = Boolean(proxy.username || proxy.password);
    // Offer no-auth (0x00), plus username/password (0x02) when credentials are configured.
    const greeting = hasAuth ? Buffer.from([0x05, 0x02, 0x00, 0x02]) : Buffer.from([0x05, 0x01, 0x00]);
    socket.write(greeting);

    const selection = await reader.readExact(2);
    if (selection[0] !== 0x05 || (selection[1] !== 0x00 && (!hasAuth || selection[1] !== 0x02))) {
      throw new Error(`socks5 handshake failed: ${selection[0]}/${selection[1]}`);
    }

    if (selection[1] === 0x02) {
      const username = Buffer.from(decodeURIComponent(proxy.username), 'utf8');
      const password = Buffer.from(decodeURIComponent(proxy.password), 'utf8');
      if (username.length > 255 || password.length > 255) {
        throw new Error('socks5 proxy credentials exceed 255 bytes');
      }
      const authPacket = Buffer.alloc(3 + username.length + password.length);
      authPacket.writeUInt8(0x01, 0);
      authPacket.writeUInt8(username.length, 1);
      username.copy(authPacket, 2);
      authPacket.writeUInt8(password.length, 2 + username.length);
      password.copy(authPacket, 3 + username.length);
      socket.write(authPacket);

      const authReply = await reader.readExact(2);
      if (authReply[0] !== 0x01 || authReply[1] !== 0x00) {
        throw new Error(`socks5 auth failed: ${authReply[0]}/${authReply[1]}`);
      }
    }

    // CONNECT with a domain name (ATYP 0x03) so the proxy resolves the host.
    const host = Buffer.from(url.hostname, 'utf8');
    if (host.length > 255) {
      throw new Error('socks5 target hostname exceeds 255 bytes');
    }
    const request = Buffer.alloc(7 + host.length);
    request.writeUInt8(0x05, 0);
    request.writeUInt8(0x01, 1);
    request.writeUInt8(0x00, 2);
    request.writeUInt8(0x03, 3);
    request.writeUInt8(host.length, 4);
    host.copy(request, 5);
    request.writeUInt16BE(targetPort, 5 + host.length);
    socket.write(request);

    const head = await reader.readExact(4);
    if (head[0] !== 0x05 || head[1] !== 0x00) {
      throw new Error(`socks5 connect failed: ${head[1]}`);
    }

    const atyp = head[3];
    if (atyp === 0x01) {
      await reader.readExact(6);
    } else if (atyp === 0x03) {
      const [addrLength] = await reader.readExact(1);
      await reader.readExact(addrLength + 2);
    } else if (atyp === 0x04) {
      await reader.readExact(18);
    } else {
      throw new Error(`socks5 unsupported address type: ${atyp}`);
    }

    return socket;
  } finally {
    reader.release();
  }
};

// Builds the socket a proxied request writes to: a CONNECT tunnel for http(s)
// proxies, or a SOCKS5 session for socks5 proxies. https targets get the tunnel
// socket TLS-wrapped before it is handed back.
const openProxySocket = (proxyUrl, url, signal) =>
  new Promise((resolve, reject) => {
    if (signal?.aborted) {
      reject(abortError(signal));
      return;
    }

    const proxy = new URL(proxyUrl);
    const proxyHost = proxy.hostname.replace(/^\[|\]$/g, '');
    const targetPort = defaultPortFor(url);
    let settled = false;
    let activeResource = null;

    const cleanup = () => {
      if (signal) {
        signal.removeEventListener('abort', onAbort);
      }
    };

    const fail = (error) => {
      if (settled) {
        return;
      }
      settled = true;
      cleanup();
      activeResource?.destroy?.();
      reject(error);
    };

    const succeed = (socket) => {
      if (settled) {
        socket.destroy();
        return;
      }
      settled = true;
      cleanup();
      resolve(socket);
    };

    const onAbort = () => fail(abortError(signal));
    if (signal) {
      signal.addEventListener('abort', onAbort, { once: true });
    }

    const finalizeTunnel = (socket) => {
      activeResource = socket;
      if (settled) {
        socket.destroy();
        return;
      }
      if (url.protocol !== 'https:') {
        succeed(socket);
        return;
      }
      const tlsSocket = tls.connect({ socket, servername: url.hostname }, () => {
        tlsSocket.off('error', fail);
        succeed(tlsSocket);
      });
      activeResource = tlsSocket;
      tlsSocket.once('error', fail);
    };

    if (proxy.protocol === 'socks5:') {
      const socket = net.connect({ host: proxyHost, port: Number(proxy.port) || 1080 });
      activeResource = socket;
      socket.once('error', fail);
      socket.once('connect', () => {
        if (settled) {
          socket.destroy();
          return;
        }
        socks5Handshake(socket, proxy, url, targetPort).then(
          (handshaken) => {
            socket.off('error', fail);
            finalizeTunnel(handshaken);
          },
          fail
        );
      });
      return;
    }

    const proxyTransport = proxy.protocol === 'https:' ? https : http;
    const connectHeaders = {};
    const proxyAuth = proxyAuthorizationHeader(proxy);
    if (proxyAuth) {
      connectHeaders['Proxy-Authorization'] = proxyAuth;
    }
    const connectRequest = proxyTransport.request({
      host: proxyHost,
      port: Number(proxy.port) || (proxy.protocol === 'https:' ? 443 : 80),
      method: 'CONNECT',
      path: `${url.hostname}:${targetPort}`,
      headers: connectHeaders,
    });
    activeResource = connectRequest;
    connectRequest.once('error', fail);
    connectRequest.once('connect', (connectResponse, socket, head) => {
      connectRequest.off('error', fail);
      connectRequest.destroy();
      if (settled) {
        socket.destroy();
        return;
      }
      if (connectResponse.statusCode !== 200) {
        socket.destroy();
        fail(new Error(`proxy CONNECT failed with status ${connectResponse.statusCode}`));
        return;
      }
      if (head?.length) {
        socket.pause();
        socket.unshift(head);
      }
      finalizeTunnel(socket);
    });
    connectRequest.end();
  });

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

    const sendRequest = (socket) => {
      if (init.signal?.aborted) {
        socket?.destroy?.();
        reject(abortError(init.signal));
        return;
      }

      const requestOptions = {
        method: init.method || 'GET',
        headers,
      };
      if (socket) {
        requestOptions.createConnection = () => socket;
      }

      const request = transport.request(url, requestOptions);
      const onAbort = () => request.destroy(abortError(init.signal));
      const removeAbortListener = () => init.signal?.removeEventListener('abort', onAbort);

      if (init.signal) {
        init.signal.addEventListener('abort', onAbort, { once: true });
      }

      request.on('error', (error) => {
        removeAbortListener();
        reject(error);
      });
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
          .catch(reject)
          .finally(removeAbortListener);
      });

      request.end();
    };

    if (init.proxyUrl) {
      openProxySocket(init.proxyUrl, url, init.signal).then(sendRequest, reject);
    } else {
      sendRequest(null);
    }
  });

module.exports = {
  fetchViaNodeHttp,
};