// Serves one thing: a dump of the attached database, to whoever has the token.
// Without EXPORT_TOKEN the download is off and only / and /healthz answer,
// which is what the upload to S3 (upload.sh) needs.
import { spawn } from 'node:child_process';
import { createHash, timingSafeEqual } from 'node:crypto';
import { createServer } from 'node:http';
import { fileURLToPath } from 'node:url';

const MIN_TOKEN_LENGTH = 32;
// A client that stops reading must not hold the only download slot forever.
const STALLED_AFTER_MS = 5 * 60 * 1000;
const DUMP_COMMAND = fileURLToPath(new URL('./dump.sh', import.meta.url));

const { PATH, PORT, EXPORT_TOKEN: token, DB_HOST, DB_PORT, DB_DATABASE, DB_USERNAME, DB_PASSWORD } = process.env;
// pg_dump gets what it needs and nothing else, so not the token.
const dumpEnv = { PATH, DB_HOST, DB_PORT, DB_DATABASE, DB_USERNAME, DB_PASSWORD };

if (token !== undefined && token.length < MIN_TOKEN_LENGTH) {
  console.error(`EXPORT_TOKEN harus paling sedikit ${MIN_TOKEN_LENGTH} karakter. Buat dengan: openssl rand -hex 32`);
  process.exit(1);
}

// Hashing first gives timingSafeEqual the equal lengths it needs, and hides the
// token's length.
const digest = (value) => createHash('sha256').update(value).digest();
const expected = token === undefined ? null : digest(`Bearer ${token}`);
const isAuthorized = (request) => timingSafeEqual(digest(request.headers.authorization ?? ''), expected);

function answer(response, status, text, headers = {}) {
  response.writeHead(status, { 'Content-Type': 'text/plain; charset=utf-8', ...headers });
  response.end(`${text}\n`);
}

let downloading = false;

function sendDump(response) {
  downloading = true;
  console.log('Unduhan dimulai');
  const dump = spawn(DUMP_COMMAND, { env: dumpEnv, stdio: ['ignore', 'pipe', 'inherit'] });

  // Sent with the first bytes of the dump, so a pg_dump that cannot even start
  // still gets a proper error status below.
  response.setHeader('Content-Type', 'application/octet-stream');
  response.setHeader('Content-Disposition', 'attachment; filename="database.dump"');
  response.setTimeout(STALLED_AFTER_MS, () => response.destroy());
  dump.stdout.pipe(response, { end: false });

  // Also fires after a complete response, when there is nothing left to stop.
  response.on('close', () => {
    dump.stdout.destroy();
    dump.kill();
  });
  dump.on('error', (error) => console.error(`pg_dump tidak bisa dijalankan: ${error.code}`));
  dump.on('close', (code) => {
    downloading = false;
    if (response.destroyed) {
      console.error('Unduhan terputus sebelum selesai');
    } else if (code === 0) {
      response.end();
      console.log('Unduhan selesai');
    } else if (response.headersSent) {
      // Cutting the connection is the only way left to say the file is not
      // complete. A normal end would look like success to curl.
      console.error('pg_dump gagal di tengah, koneksi diputus');
      response.destroy();
    } else {
      response.removeHeader('Content-Disposition');
      answer(response, 502, 'pg_dump gagal. Alasannya ada di log proyek.');
    }
  });
}

const server = createServer((request, response) => {
  response.setHeader('Cache-Control', 'no-store');
  response.setHeader('X-Content-Type-Options', 'nosniff');
  response.setHeader('X-Robots-Tag', 'noindex');

  if (request.url === '/healthz') return answer(response, 200, 'ok');
  if (request.url === '/') return answer(response, 200, 'Proyek sementara untuk mengambil isi database. Hapus proyek ini setelah selesai.');
  if (request.url !== '/download' || !expected) return answer(response, 404, 'Tidak ditemukan.');
  // The token comes before everything else, so nobody without it learns
  // anything, not even whether a download is running.
  if (!isAuthorized(request)) return answer(response, 401, 'Token salah atau tidak ada.', { 'WWW-Authenticate': 'Bearer' });
  if (request.method !== 'GET') return answer(response, 405, 'Pakai GET.', { Allow: 'GET' });
  if (downloading) return answer(response, 409, 'Unduhan lain masih berjalan. Coba lagi setelah selesai.');
  return sendDump(response);
});

server.listen(Number(PORT) || 3000, () => {
  console.log(expected ? 'Siap: unduhan menyala di /download' : 'Siap: unduhan mati karena EXPORT_TOKEN tidak diisi');
});

for (const signal of ['SIGTERM', 'SIGINT']) {
  process.on(signal, () => {
    server.close();
    server.closeAllConnections();
  });
}
