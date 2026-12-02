# Dovecot 2.3 (Alpine 3.20) with implicit TLS on 993, IDLE, and a static
# test password. FOR LOCAL TESTS ONLY.
FROM alpine:3.20
RUN apk add --no-cache dovecot openssl \
 && addgroup -g 1000 vmail && adduser -D -H -u 1000 -G vmail -s /sbin/nologin vmail \
 && mkdir -p /etc/dovecot/certs /srv/mail && chown vmail:vmail /srv/mail \
 && openssl req -x509 -newkey rsa:2048 -nodes -days 3650 \
      -subj "/CN=localhost" -addext "subjectAltName=DNS:localhost,IP:127.0.0.1" \
      -keyout /etc/dovecot/certs/key.pem -out /etc/dovecot/certs/cert.pem \
 && rm -f /etc/dovecot/conf.d/*.conf
COPY dovecot.conf /etc/dovecot/dovecot.conf
EXPOSE 993
CMD ["dovecot", "-F"]
