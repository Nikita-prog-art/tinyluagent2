FROM alpine:3.20

# LuaJIT pulls in libgcc. OpenSSL 3, CA certificates, and busybox gzip are
# part of the Alpine base image; the agent talks to HTTPS via LuaJIT FFI + libssl.
RUN apk add --no-cache luajit

WORKDIR /workspace

COPY agent.lua /app/agent.lua
COPY lib /app/lib
COPY integrations /app/integrations

RUN chmod -R a+rX /app

ENTRYPOINT ["luajit", "/app/agent.lua"]
