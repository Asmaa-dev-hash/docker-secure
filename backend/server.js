const http = require('http');
const H = {
  'Content-Type': 'application/json',
  'X-Content-Type-Options': 'nosniff',
  'Cache-Control': 'no-store'
};
http.createServer((req, res) => {
  if (req.url === '/health') { res.writeHead(200, H); return res.end('{"status":"ok"}'); }
  res.writeHead(404, H); res.end('{"error":"not found"}');
}).listen(3000, '0.0.0.0');
