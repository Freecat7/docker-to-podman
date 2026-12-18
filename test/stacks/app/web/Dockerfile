FROM alpine:3.20
RUN apk add --no-cache busybox-extras
EXPOSE 8000
CMD ["busybox-extras", "httpd", "-f", "-p", "8000", "-h", "/www"]
