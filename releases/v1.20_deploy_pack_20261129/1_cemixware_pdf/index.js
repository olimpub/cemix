'use strict';

var http = require('http');
var fs = require('fs');
var path = require('path');
var pdfService = require('./packingListPdf');

var port = parseInt(process.env.PORT || '3002', 10);
var host = process.env.HOST || '127.0.0.1';

var logsDir = path.join(__dirname, 'logs');
if (!fs.existsSync(logsDir)) {
  try { fs.mkdirSync(logsDir, { recursive: true }); } catch (_) {}
}
var logFile = path.join(logsDir, 'pdf_service.log');

function log(msg) {
  var line = new Date().toISOString() + ' ' + msg;
  console.log(line);
  try {
    fs.appendFileSync(logFile, line + '\n');
  } catch (_) {}
}

function sendJson(res, statusCode, obj) {
  var body = JSON.stringify(obj);
  res.writeHead(statusCode, {
    'Content-Type': 'application/json; charset=utf-8',
    'Content-Length': Buffer.byteLength(body, 'utf8')
  });
  res.end(body);
}

var server = http.createServer(function (req, res) {
  var urlPath = (req.url || '/').split('?')[0];

  if (req.method === 'GET' && (urlPath === '/' || urlPath === '/health' || urlPath === '/pdf/health')) {
    return sendJson(res, 200, {
      status: 'ok',
      service: 'cemixware-pdf',
      port: port
    });
  }

  if (req.method === 'POST' && (
    urlPath === '/pdf/generate' ||
    urlPath === '/generate' ||
    urlPath === '/api/v4/documents/generate'
  )) {
    var chunks = [];
    var totalBytes = 0;

    req.on('data', function (chunk) {
      totalBytes += chunk.length;
      if (totalBytes > 20 * 1024 * 1024) {
        req.destroy();
        return;
      }
      chunks.push(chunk);
    });

    req.on('end', function () {
      var raw = Buffer.concat(chunks).toString('utf8');
      var payload;
      try {
        payload = JSON.parse(raw);
      } catch (parseErr) {
        log('[ERROR] Invalid JSON body: ' + parseErr.message);
        return sendJson(res, 400, { error: 'Invalid JSON request body' });
      }

      var started = Date.now();
      pdfService.generatePackingListPdfBuffer(payload)
        .then(function (pdfBuffer) {
          var elapsed = Date.now() - started;
          var data = (payload && payload.template && payload.template.data) ? payload.template.data : payload;
          var delNo = (data && data.deliveryNo) ? data.deliveryNo : '-';
          var lang = (payload && payload.template && payload.template.id) ? payload.template.id : (data && data.language ? data.language : 'HU');
          log('[OK] Generated Packing List PDF (' + lang + ') for delivery=' + delNo + ' size=' + pdfBuffer.length + 'B in ' + elapsed + 'ms');

          return sendJson(res, 200, {
            response: pdfBuffer.toString('base64'),
            meta: {
              name: (payload && payload.name) ? payload.name : ('PL_' + delNo),
              bytes: pdfBuffer.length,
              elapsedMs: elapsed
            }
          });
        })
        .catch(function (err) {
          log('[ERROR] PDF generation failed: ' + (err && err.stack ? err.stack : err));
          return sendJson(res, 500, { error: 'PDF generation failed: ' + (err && err.message ? err.message : String(err)) });
        });
    });

    req.on('error', function (err) {
      log('[ERROR] Request stream error: ' + err.message);
    });

    return;
  }

  return sendJson(res, 404, { error: 'Not found: ' + req.method + ' ' + urlPath });
});

server.listen(port, host, function () {
  log('Cemix Packing List PDF service listening on http://' + host + ':' + port + '/pdf/generate');
});
