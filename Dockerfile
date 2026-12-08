# The build and runtime share the same OTP, libc and system-library baseline.
FROM elixir:1.18-otp-27-slim@sha256:7316ac000a9e5c503388d792dab2567c8c9af2871a408008f8464611b867cbd6 AS base

FROM base AS build
RUN apt-get update \
    && apt-get install -y --no-install-recommends build-essential cmake python3 \
    && rm -rf /var/lib/apt/lists/*

WORKDIR /app
COPY mix.exs .formatter.exs ./
COPY lib ./lib
COPY priv ./priv
COPY native ./native
COPY kernel ./kernel
COPY examples/synthetic.py ./examples/synthetic.py
ENV PNLTRACE_KERNEL=/app/build/pnltrace-kernel

RUN cmake -S kernel -B build -DCMAKE_BUILD_TYPE=Release \
    && cmake --build build --config Release --parallel \
    && mix format --check-formatted \
    && mix compile --warnings-as-errors \
    && mix escript.build \
    && python3 examples/synthetic.py /tmp/order.tsv

FROM base AS runtime
LABEL org.opencontainers.image.title="PnLTrace" \
      org.opencontainers.image.description="Deterministic P&L attribution capture and replay CLI" \
      org.opencontainers.image.source="https://github.com/Roonil03/PnLTrace" \
      org.opencontainers.image.version="0.1.0"

# The kernel and embedded POSIX supervisor need the C++ runtime, not a compiler.
RUN apt-get update \
    && apt-get install -y --no-install-recommends libstdc++6 \
    && rm -rf /var/lib/apt/lists/* \
    && mkdir -p /app/snapshots /snapshots /home/pnltrace \
    && chown 10001:10001 /app/snapshots /snapshots /home/pnltrace

WORKDIR /app
COPY --from=build /app/pnltrace /app/pnltrace
COPY --from=build /app/build/pnltrace-kernel /app/build/pnltrace-kernel
ENV HOME=/home/pnltrace \
    PNLTRACE_KERNEL=/app/build/pnltrace-kernel
USER 10001:10001

# Exercise the actual runtime as its default user, without build tools or sources.
RUN --mount=type=bind,from=build,source=/tmp/order.tsv,target=/tmp/order.tsv escript /app/pnltrace --help >/dev/null \
    && store="$(mktemp -d)" \
    && snapshot="$(escript /app/pnltrace capture --input /tmp/order.tsv --kernel /app/build/pnltrace-kernel --store "$store")" \
    && escript /app/pnltrace replay "$snapshot" --kernel /app/build/pnltrace-kernel --store "$store" >"$store/replay.json" \
    && cmp "$store/$snapshot/result.json" "$store/replay.json" \
    && rm -rf "$store"

ENTRYPOINT ["escript", "/app/pnltrace"]
CMD ["--help"]
