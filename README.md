# Rinha de Backend 2026 — Zig

Fraud-detection API for the [Rinha de Backend 2026](https://github.com/zanfranceschi/rinha-de-backend-2026)
challenge, in Zig. It vectorizes each transaction into 14 normalized dimensions,
finds the 5 nearest reference vectors among the 3,000,000 references, and returns
`approved = (frauds_among_5 / 5) < 0.6`.

Endpoints (port 9999): `GET /ready`, `POST /fraud-score`.

## Layout

```
src/
  vec.zig          vectorizer, quantization, distance, top-5
  index.zig        binary index format + loader
  knn.zig          nearest-neighbour search
  json.zig         payload parser
  http.zig         request head parser
  fdpass.zig       fd-passing helpers
  lb.zig           load balancer
  server.zig       API worker
  preprocessor.zig build-time index builder
  bench.zig        offline accuracy harness
build.zig
Dockerfile
docker-compose.yml           local build
docker-compose.nginx.yml     nginx variant
submission/                  files for the submission branch
```

## Build & run

```sh
zig build test
docker compose up --build      # :9999
```

The amd64 image (for submission) is built with:

```sh
docker buildx build --platform linux/amd64 -t <registry>/<image>:latest --push .
```

## Measure search performance

Use Zig 0.16.0 and the challenge's generated `test-data.json`. The index
format is v5; rebuild any older `index.bin`.

```sh
zig build preprocessor bench -Doptimize=ReleaseFast
mkdir -p data
gunzip -c resources/references.json.gz > data/references.json
zig-out/bin/preprocessor data/references.json data/index.bin 2560 200000 15
zig-out/bin/bench data/index.bin /path/to/test-data.json
```

The default run uses the Compose settings (1 seed cluster, 16384-block
repair budget) and prints, per query, the time and how many centroid
blocks, bounds and vector blocks were read. Times cover only the search and
are the best of 5 passes; use the challenge's k6 test for HTTP p99. Compare
the `decisions` checksum across runs with the same inputs.

| flag | effect |
|------|--------|
| `--seed=N`, `--budget=N`, `--reps=N` | override one setting |
| `--sweep` | seeds 1-4 x several budgets |
| `--brute` | check every entry against brute force (minutes) |
| `--fuzz=N` | check N perturbed queries against brute force |
| `--nprobe` | plain IVF accuracy table, no repair |

## How the search works

References are stored in 256-byte blocks of 8 vectors (7 coordinate pairs
plus the 8 ids, with the label in the low bit of each id), grouped by k-means
cluster and split inside each cluster along high-variance dimensions into
32-vector leaves. At startup the worker copies the index into anonymous
memory (huge pages when the host allows `madvise`), then derives bounding
boxes for every leaf, cluster and run of 8 clusters, plus one centroid list
per category (transaction history and the three binary fields).

A query scans the leaves of its nearest cluster, closest leaf first. The
answer only depends on whether the third-nearest fraud is closer than the
third-nearest legitimate reference, so the worker then looks only for
references of the losing label that could still beat that distance, pruning
by bounding box and by how many such references each box holds. If the
losing label wins, the same check runs once for the other label. Without
the repair budget this decision equals brute force; `fraud_score` is the
count among the neighbours found and is only guaranteed on the right side
of the 0.6 threshold.

## License

MIT.
