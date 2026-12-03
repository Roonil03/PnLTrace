FROM elixir:1.18-otp-27

RUN apt-get update \
    && apt-get install -y --no-install-recommends build-essential cmake python3 \
    && rm -rf /var/lib/apt/lists/*

WORKDIR /app
COPY mix.exs .formatter.exs ./
COPY lib ./lib
COPY native ./native
COPY kernel ./kernel
COPY test ./test
COPY examples/trades.tsv ./examples/trades.tsv
ENV PNLTRACE_KERNEL=/app/build/pnltrace-kernel

RUN cmake -S kernel -B build -DCMAKE_BUILD_TYPE=Release \
    && cmake --build build --config Release --parallel \
    && ctest --test-dir build -C Release --output-on-failure \
    && mix format --check-formatted \
    && mix compile --warnings-as-errors \
    && mix test --exclude integration \
    && mix test \
    && mix escript.build \
    && python3 test/cli_roundtrip.py

ENTRYPOINT ["escript", "/app/pnltrace"]
CMD ["--help"]
