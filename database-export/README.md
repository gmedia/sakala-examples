# Mengambil isi database terkelola

Proyek sementara untuk membawa keluar isi [database terkelola](https://sakala.dev/docs/database-terkelola) Sakala sebagai berkas dump PostgreSQL. Alamat database hanya bisa dijangkau dari proyek Sakala, jadi `pg_dump` dijalankan di sini, bukan di laptop.

**Berkas hasilnya berisi seluruh database, termasuk data pribadi pengguna aplikasimu.** Simpan di tempat yang hanya bisa kamu buka, dan hapus proyek ini begitu berkasnya sudah kamu periksa.

Ikuti langkah lengkapnya di [Mengambil Isi Database](https://sakala.dev/docs/ambil-isi-database): membuat proyek, memeriksa berkas, memulihkannya di laptop atau penyedia lain, dan membersihkan semuanya. README ini hanya menjelaskan isi contohnya.

## Dua cara

| Cara                         | Setelan                                                 | Hasil                                                  |
| ---------------------------- | ------------------------------------------------------- | ------------------------------------------------------ |
| Unggah ke S3, **disarankan** | **Release command** `./upload.sh`, dan bucket S3 privat | Berkas `database-export/database-<waktu UTC>.dump`     |
| Unduh lewat HTTPS            | Variabel `EXPORT_TOKEN`, minimal 32 karakter acak       | `GET /download` dengan `Authorization: Bearer <token>` |

Pilih unggah kalau bisa. Di cara itu tidak ada alamat publik yang menyerahkan isi database. Di cara kedua, siapa pun yang memegang token bisa mengunduh semuanya selama proyek ini masih ada.

Untuk keduanya, **Root directory** diisi `database-export`, dan database dipasang ke proyek ini sebelum deploy.

## Variabel

| Variabel                                     | Diisi oleh                    | Dipakai untuk                                                                     |
| -------------------------------------------- | ----------------------------- | --------------------------------------------------------------------------------- |
| `DB_HOST`, `DB_PORT`, `DB_DATABASE`, `DB_USERNAME`, `DB_PASSWORD` | Sakala, dari database | Koneksi `pg_dump`, selalu lewat TLS                           |
| `AWS_ENDPOINT_URL_S3` atau `AWS_ENDPOINT`    | Sakala dari bucket, atau kamu | Alamat S3, harus `https://`                                                       |
| `AWS_BUCKET`, `AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY` | Sakala dari bucket, atau kamu | Bucket tujuan dan kuncinya                                          |
| `AWS_REGION` atau `AWS_DEFAULT_REGION`       | Sakala dari bucket, atau kamu | Region S3. Tanpa ini dipakai `us-east-1`                                          |
| `AWS_USE_PATH_STYLE_ENDPOINT`                | Sakala dari bucket, atau kamu | `false` hanya kalau penyediamu tidak menerima alamat path-style                   |
| `EXPORT_TOKEN`                               | kamu, simpan sebagai secret   | Menyalakan unduhan. Kalau tidak diisi, unduhan mati. Buat dengan `openssl rand -hex 32` |

## Yang dijaga contoh ini

- Berjalan bukan sebagai root, dan tidak mencetak password, kunci, atau token.
- Tidak mau menyala kalau `EXPORT_TOKEN` kurang dari 32 karakter.
- Token hanya dibaca dari header. Alamat bisa tercatat di log dan riwayat, header biasanya tidak.
- Token dibandingkan dalam waktu tetap, sebelum pemeriksaan lain dan sebelum database disentuh.
- Satu unduhan pada satu waktu. Yang kedua mendapat `409`.
- `/` dan `/healthz` hanya bilang prosesnya hidup.
- `upload.sh` membaca ulang seluruh berkas sebelum mengunggah, jadi dump yang gagal di tengah tidak pernah masuk ke bucket.
- Kalau `pg_dump` gagal di tengah unduhan, koneksinya diputus supaya `curl --fail` ikut gagal. Tetap periksa berkasnya dengan `pg_restore -f /dev/null`. `pg_restore --list` tidak cukup, karena menerima berkas yang terpotong.

## Isi folder

| Berkas       | Isi                                                                          |
| ------------ | ---------------------------------------------------------------------------- |
| `dump.sh`    | `pg_dump` ke stdout, dipakai oleh dua berkas di bawah                        |
| `upload.sh`  | Dump ke berkas, periksa, lalu unggah dengan [rclone](https://rclone.org)     |
| `server.mjs` | Server unduhan, hanya memakai modul bawaan Node.js                           |
| `Dockerfile` | Alpine dengan paket resmi Node.js, rclone, dan client PostgreSQL 18          |

## Menguji di laptop

Butuh Docker, `curl`, dan `openssl`. Test ini menjalankan PostgreSQL dengan aturan yang sama seperti database terkelola, penyimpanan S3, dan proxy HTTPS di container sekali pakai, lalu memutus `pg_dump` di tengah jalan.

```bash
docker build -t sakala-example-database-export .
tests/image-smoke.sh
```

## English

A temporary project that takes the content of a Sakala [managed database](https://sakala.dev/en/docs/database-terkelola) out as a PostgreSQL dump. The database is reachable only from projects on Sakala, so `pg_dump` runs here. Set **Root directory** to `database-export` and attach the database before deploying. Recommended: set **Release command** to `./upload.sh` and attach a bucket, or fill in `AWS_*` for a private bucket elsewhere; the dump is read back in full, then uploaded over HTTPS. Without S3 storage, set the secret `EXPORT_TOKEN` (32 random characters or more) and download `/download` with an `Authorization: Bearer` header. The file holds your whole database, including your users' personal data. Delete the project as soon as you have checked the file. The full guide is [Taking Your Database Out](https://sakala.dev/en/docs/ambil-isi-database).
