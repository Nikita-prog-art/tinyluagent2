FROM alpine:3.20

# LuaJIT pulls in libgcc. OpenSSL 3 and CA certificates are part of the
# Alpine base image; the agent talks to HTTPS via LuaJIT FFI + libssl.
# xz is needed by busybox tar -J for compressing archived sessions.
RUN apk add --no-cache luajit xz

WORKDIR /workspace

COPY agent.lua /app/agent.lua
COPY lib /app/lib
COPY integrations /app/integrations

RUN chmod -R a+rX /app

ENTRYPOINT ["luajit", "/app/agent.lua"]
