# Continuous chaos on a local kind cluster

Runs the chart's cases back to back against builds of `oxia-db/oxia` main, with the Go and the Rust data servers, and checks each run more strictly than `make test` does. The plan and the results of the long-running instance are tracked in oxia-db/chaos#91.

## Layout

| path | what |
|---|---|
| `start.sh <sha> [scenario]` | builds `oxia/oxia:chaos-main-<sha>` from `OXIA_SRC` if missing, then starts `run.sh` detached as the systemd user unit `chaos-e2e-<NNN>` |
| `run.sh <scenario> <run-dir> <sha>` | one run: reset, deploy (`make up` of `deploy/`), workflow + overlays, wait for every runner, then the checks |
| `scenarios/*.yaml` | profiles: server count and implementation, cases, shards, duration, fault workflow, overlays, timeline steps |
| `scenarios/nasty-overlay.yaml` | the `nasty-network` (netem) and `nasty-cpu` (stress) Schedules that run for the whole run |
| `image/` | wrapper image over the oxia build: `oxia server` starts the Go or the Rust data server per pod (`IMPL_DEFAULT` rust, go, odd-rust or even-rust; `/data/oxia-impl` on the pod's volume wins), every other command is Go's |
| `image/gen-tls.sh` | throwaway test CA and certificate for the TLS scenarios (generated on first use, git-ignored) |
| `chaos-daemon-nft/` | Chaos Mesh 2.8.4's daemon switched to iptables-nft (kernels without the legacy `filter` table never inject NetworkChaos otherwise) |
| `node-processes.sh` | lists the processes of the run's pods, on the kind node, for the check of the servers and the zombies |
| `replica-check.sh` | after a run: stops the servers, copies every volume and compares each shard's replicas with `db_digest` |
| `metrics-compare.sh` | compares the Go and the Rust servers' `/metrics` (mixed scenarios) |

## Running

Prerequisites: Docker, kind, kubectl, Helm, jq, yq (mikefarah, v4), openssl, a kind cluster created from `deploy/kind/cluster.yaml`, systemd user services (with lingering, so runs outlive the login) and an `oxia-db/oxia` checkout.

```shell
export OXIA_SRC=~/src/oxia            # oxia-db/oxia checkout; start.sh checks out <sha> detached
export DB_DIGEST=~/bin/db_digest      # built from oxia: see below
deploy/continuous/start.sh "$(git -C $OXIA_SRC rev-parse --short origin/main)" mixed-nasty
```

Results go to `$RUNS_DIR/<NNN>-<scenario>/` (default `~/chaos-runs`); `$RUNS_DIR/state` describes the latest run, and `exit` appears in the run directory when it ends. `image.txt` records the base image, the tag and the harness commit (`-dirty` with local changes), and `coordinator-stream/`, `server-stream/` has the logs of every coordinator, across its restarts.

`db_digest` prints one line per shard: `commit_offset`, the replicated `checksum`, `keys`/`digest` (FNV-1a over every key and value of a full list) and `raw_keys`/`raw_digest` (FNV-1a over the raw store keys only). It reads both the Go (Pebble) and the Rust formats. `replica-check.sh` compares `checksum`, `raw_keys` and `raw_digest`. Build it from an oxia checkout at `c0ba49cb` (it uses the crate layout before oxia-db/oxia#2232) with `tools/db_digest.rs` copied to `crates/oxia-dataserver/examples/` and `cargo build --release --example db_digest -p oxia-dataserver`; the binary reads databases written by later versions as long as the on-disk formats don't change.

## Checks

A run fails when any of these fails:

1. **verdicts**: every case ends with `chaos case passed` and a passed final checkpoint.
2. **processes**: one server process per server pod, and no zombie process in the run's pods (`zombies.txt` names each zombie's parent). Other namespaces of the node don't count.
3. **crashes**: no server exit other than a kill's (0, 137, 143), no panic in a server log.
4. **http2**: no HTTP/2 protocol error in the servers' logs, and no `GOAWAY`/`PROTOCOL_ERROR` seen by a runner (`client-h2.txt`), past the `NO_ERROR` GOAWAY of a server that a pod kill stops gracefully.
5. **grpc**: no handler panic.
6. **metrics** (mixed scenarios): same metric families, labels and buckets past the documented Go/Rust differences.
7. **replicas**: every shard compared on all its replicas (count must match), none diverged or lagging.
8. **env**: no VM reboot during the run; one makes the run invalid rather than an Oxia result.

Faults that a workflow counts aren't necessarily injected: check the server restarts and the Chaos Mesh status of each fault. TimeChaos (crashes Oxia on arm64 kind) and IOChaos (toda can't start under cgroup v2 on kind) are left out.
