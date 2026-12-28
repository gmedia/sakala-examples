# syntax=docker/dockerfile:1

# Alpine packages only: Node.js for the small download server, rclone for the
# upload to S3, and the PostgreSQL 18 client. pg_dump refuses a server newer
# than itself, so its major version must be at least that of Sakala's managed
# databases, which run PostgreSQL 18.
FROM alpine:3.24

RUN apk add --no-cache nodejs postgresql18-client rclone \
    && adduser -D -H -s /sbin/nologin app

WORKDIR /app
COPY --chmod=755 dump.sh upload.sh server.mjs ./

# Nothing here needs root. /tmp, where upload.sh keeps the dump for a moment,
# is writable by every user.
USER app

# Sakala sets PORT. 3000 is only the fallback for running the image yourself.
EXPOSE 3000

CMD ["node", "server.mjs"]
