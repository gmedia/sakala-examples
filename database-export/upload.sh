#!/bin/sh
# Dumps the attached database, reads the dump back in full, then uploads it to
# an S3 bucket. Set this as the project's Release command: its output goes to
# the deployment log, so it prints the file name, size, and checksum only.
set -eu
umask 077

no_bucket='bucket belum diatur. Pasang bucket Sakala ke proyek ini, atau isi variabel AWS_* dari penyedia S3-mu.'
endpoint="${AWS_ENDPOINT_URL_S3:-${AWS_ENDPOINT:?$no_bucket}}"
bucket="${AWS_BUCKET:?$no_bucket}"
: "${AWS_ACCESS_KEY_ID:?$no_bucket}" "${AWS_SECRET_ACCESS_KEY:?$no_bucket}"

case "$endpoint" in
  https://*) ;;
  *) echo 'Alamat endpoint S3 harus diawali https://, karena isinya seluruh database.' >&2; exit 1 ;;
esac

# rclone reads the key pair from AWS_* (env_auth) and needs no config file.
export RCLONE_CONFIG=''
export RCLONE_S3_PROVIDER=Other
export RCLONE_S3_ENV_AUTH=true
export RCLONE_S3_ENDPOINT="$endpoint"
export RCLONE_S3_REGION="${AWS_REGION:-${AWS_DEFAULT_REGION:-us-east-1}}"
export RCLONE_S3_FORCE_PATH_STYLE="${AWS_USE_PATH_STYLE_ENDPOINT:-true}"
# A bucket key is usually not allowed to create buckets, and must not need to.
export RCLONE_S3_NO_CHECK_BUCKET=true
# With the default of 10, an endpoint that refuses connections takes longer than
# the 10 minutes a release command gets, which hides the real reason.
export RCLONE_LOW_LEVEL_RETRIES=3

name="database-$(date -u +%Y%m%dT%H%M%SZ).dump"
file="/tmp/$name"
trap 'rm -f "$file"' EXIT

# To a file first, not straight into the bucket: a dump that fails halfway must
# never become an object that looks complete.
echo 'Mengambil isi database...'
"$(dirname "$0")/dump.sh" >"$file"

echo 'Memeriksa berkas sampai habis...'
pg_restore --file=/dev/null "$file"

echo 'Mengunggah ke bucket...'
rclone copyto "$file" ":s3:$bucket/database-export/$name"

echo "Selesai: database-export/$name"
echo "Ukuran: $(stat -c %s "$file") byte"
echo "SHA-256: $(sha256sum "$file" | cut -d ' ' -f 1)"
