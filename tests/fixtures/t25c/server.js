const http = require('node:http');

http.createServer((request, response) => {
  if (request.url === '/health') {
    if (process.env.FAIL_HEALTH === '1') {
      response.writeHead(503).end('unhealthy');
    } else {
      response.end('ok');
    }
  } else if (request.url === '/version') {
    response.end(`${process.env.SERVICE}-${process.env.RELEASE}`);
  } else {
    response.writeHead(404).end();
  }
}).listen(3000, '0.0.0.0');
