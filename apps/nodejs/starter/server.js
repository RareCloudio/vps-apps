// The starter app of a new Node.js server: one page that says the server is ready and how to deploy
// your own app in its place. It needs nothing but Node.js itself. PM2 runs it from
// ecosystem.config.cjs; replace this folder with your app (the page explains how).
'use strict';

const fs = require('node:fs');
const http = require('node:http');
const path = require('node:path');

const page = fs.readFileSync(path.join(__dirname, 'index.html'));
const port = Number(process.env.PORT) || 3000;

const server = http.createServer((req, res) => {
  if (req.method !== 'GET' && req.method !== 'HEAD') {
    res.writeHead(405, { Allow: 'GET, HEAD' });
    res.end();
    return;
  }
  res.writeHead(200, {
    'Content-Type': 'text/html; charset=utf-8',
    'Content-Length': page.length,
    'Cache-Control': 'no-store',
  });
  res.end(req.method === 'HEAD' ? undefined : page);
});

// Every address: the proxy reaches the app from its container, on the host's address on the web
// network. The firewall lets only that network in on this port.
server.listen(port, () => {
  console.log(`listening on port ${port}`);
});

for (const signal of ['SIGINT', 'SIGTERM']) {
  process.on(signal, () => server.close(() => process.exit(0)));
}
