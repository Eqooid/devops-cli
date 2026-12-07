const http = require('node:http');

http.createServer((request, response) => {
  if (request.url === '/health') {
    response.end('ok');
  } else if (request.url === '/version') {
    response.end(`${process.env.SERVICE}-${process.env.RELEASE}`);
  } else {
    response.writeHead(404).end();
  }
}).listen(3000, '0.0.0.0');
