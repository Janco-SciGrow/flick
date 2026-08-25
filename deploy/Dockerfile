# Build from the repository root:  docker build -f deploy/Dockerfile -t flick-server .
FROM dart:3.5 AS build

WORKDIR /app
COPY packages/flick_protocol packages/flick_protocol
COPY packages/flick_server packages/flick_server

WORKDIR /app/packages/flick_server
RUN dart pub get
RUN dart compile exe bin/flick_server.dart -o /app/flick-server

# The compiled server is a self-contained native binary, so the runtime image
# needs nothing but Dart's minimal runtime layer.
FROM scratch
COPY --from=build /runtime/ /
COPY --from=build /app/flick-server /usr/local/bin/flick-server

# Artifacts and metadata live here. Mount a volume, or every patch you have ever
# published disappears when the container is replaced.
ENV FLICK_DATA_DIR=/data
ENV FLICK_PORT=8080
VOLUME ["/data"]
EXPOSE 8080

ENTRYPOINT ["/usr/local/bin/flick-server"]
