# Webiny standalone on managed AWS services: 6.6.0-alpha.13

## TL;DR

- **Setup.** Two copies of the Webiny API (Node.js), each on an EC2 machine of its own, behind an
  AWS load balancer. Postgres on RDS, Valkey on ElastiCache, uploaded files in S3. This is how a
  customer would run the standalone API on AWS. Earlier rounds ran everything on one machine.
- **File delivery streams.** Memory per API process stayed at 335-522 MB from the first minute to
  the last while the two processes delivered 84 GB (164 MB/s on average), 50 MB files included.
  Before webiny-js #6323 a delivered file cost its whole size in memory.
- **Capacity.** About 80 file downloads/s, 200 reads/s or 180 req/s of 90/10 mixed traffic with
  p95 under 1 s.
- **What runs out first.** In all three tests, the API processes' Node main thread. Not the
  network, and not the database: RDS reached at most 41% CPU.
- **One bug.** Sporadic 502s from the load balancer (3 across the three runs): the API closes idle
  connections after 5 s, and the load balancer keeps them for 60 s.

## Summary

The highest load each test took with p95 under 1 s, and what ran out first:

| test | holds up to | breaks at | first to saturate |
| --- | --- | --- | --- |
| file downloads (80% 200 KB, 15% 5 MB, 5% 50 MB) | 80 downloads/s (small files p95 316 ms) | 90/s | the API processes' Node main thread |
| CMS reads (list + get) | 200 req/s (p95 328 ms) | 220 req/s | the API processes' Node main thread |
| 90% reads / 10% writes | 180 req/s (p95 202 ms) | 200 req/s | the API processes' Node main thread |

Findings:

| # | finding | effect |
| --- | --- | --- |
| A | The API leaves Node's keep-alive timeout at 5 s; the load balancer keeps idle connections for 60 s | sporadic 502s that never reach the API, on any deployment behind an AWS load balancer |
| B | `create-webiny-project --help` names `--hosting-type server`, which picks the AWS template and fails | only `--hosting-type standalone` works |
| C | `security.createApiKey` requires `slug`, which the GraphQL input marks optional | the error ("expected string, received undefined") doesn't name the field |

## What was deployed

Every part runs on a machine or a managed service of its own, created for the test in a VPC of
its own and deleted afterwards (`ec2-managed/`).

![What was deployed](report/deployment-managed.svg)

- **Runner** (c7g.xlarge, 4 cores) runs k6, the tool that sends the test traffic, and the
  samplers. It sits on its own machine so that generating the load does not take CPU from Webiny.
- **Load balancer** is an AWS Application Load Balancer inside the VPC. It sends requests to
  api-1 and api-2 in turn. Its idle timeout is the default 60 s.
- **api-1, api-2** run the same Webiny API build, one Node process per machine, each on a
  c7g.large (2 cores, 4 GB) with no container limits. "The Node main thread is full" in this
  report means one of these processes.
- **Postgres** is RDS Postgres 17 on db.m7g.large (2 vCPUs, 8 GB), reached over TLS.
- **Valkey** is ElastiCache Valkey 8 on cache.t4g.small. It carries websocket messages from one
  API process to the other.
- **S3** holds uploaded files. With two machines a file uploaded through api-1 has to be readable
  from api-2, so local disk storage can't work here.

## Method

- **Build.** The published `6.6.0-alpha.13`: a `create-webiny-project` project
  (`--hosting-type standalone`, `storageOps: postgres`) with `<Infra.FileStorage.S3>` in place of
  disk storage, built unlicensed. alpha.13 is the first published build with S3 storage and with
  streamed file delivery (#6323). alpha.12 has neither, so it was not run on this setup.
- **Data.** Model `loadArticle`, 20 fields, 3,000 published entries. The database was installed
  with `scripts/install.mjs` and seeded with `scripts/seed.mjs` (54 s). The read and mixed ramps
  start from that baseline, restored from a template database (`ec2-managed/reset-db.sh`).
- **Ramps.** A step lasts 60 s; its numbers are from the last 45 s. The run stops after the first
  step with p95 over 1 s or more than 1% failed requests. The file test judges p95 on the 200 KB
  files only, since a 50 MB file takes as long as the bandwidth needs.
- **File test.** `k6/files.js` uploads 20 files of 200 KB, 5 MB and 2 of 50 MB through the
  upload route, then downloads them through the delivery route in an 80/15/5 mix. A download cut
  short counts as failed.
- **Measurements.** CPU per API process every 5 s (`docker stats` over SSH), memory and event-loop
  lag every 5 s from inside each process (`monitor/monitor.mjs`), RDS and ElastiCache CPU per
  minute and network per machine per 5 minutes from CloudWatch.

## Results

### File delivery: memory stays flat

![Memory per API process during the file delivery ramp](report/alpha13/files-memory.svg)

After the first minute, memory per process held between 482 and 521 MB at every load, and moved
less than 40 MB from 20 to 90 downloads/s. The process never holds a whole file: it reads a
piece from S3 and writes it to the client.

![p95 download time per file size](report/alpha13/files-latency.svg)

The run stopped at 90 downloads/s, where the 200 KB files' p95 reached 1.1 s. The 50 MB files went
from 0.55 s to 2.7 s before that.

| downloads/s | 200 KB p95 | 5 MB p95 | 50 MB p95 | CPU per process (% of one core) |
| ---: | ---: | ---: | ---: | ---: |
| 10 | 48 ms | 82 ms | 551 ms | 13-27 |
| 40 | 107 ms | 176 ms | 883 ms | 40-49 |
| 60 | 170 ms | 279 ms | 1,084 ms | 84-88 |
| 80 | 316 ms | 548 ms | 2,734 ms | 99-107 |
| 90 (stopped) | 1,149 ms | 1,466 ms | 4,591 ms | 122-128 |

The network was not the limit. Each API machine moved 75-81 MB/s in and the same out (5-minute
average over the busy part), under a c7g.large's baseline of about 117 MB/s. RDS was at 3-4% CPU.
2 of 23,573 downloads failed, both 502s from the load balancer (finding A).

### GraphQL: reads and mixed traffic

![p95 per step for the read and mixed ramps](report/alpha13/ramps-latency.svg)

| ramp | holds up to | breaks at | RDS CPU at the break |
| --- | --- | --- | --- |
| reads | 200 req/s, p95 328 ms | 220 req/s | 35% |
| 90/10 mixed | 180 req/s, p95 202 ms | 200 req/s | 41% |

For reference only, since the build and the machines differ: alpha.10 on one machine broke reads
at 180-200 req/s and mixed traffic at 160-200 req/s, and there the 2-core Postgres container
reached 99% on mixed traffic. Here Postgres has room to spare.

### What runs out: the Node main thread

![CPU per API process by ramp step](report/alpha13/cpu.svg)

In all three runs the processes broke once they used a little more than one core. Node runs
JavaScript on one thread, so a process at 100-125% of one core is that thread full, plus the work
Node does on other threads. Event-loop lag in the file test rose from 9 ms to 158 ms (p99).
Adding API machines is how the standalone API scales; a faster machine helps less.

## Findings

**A. Sporadic 502s behind an AWS load balancer.** `createNodeHttpServer` (api-kernel-core) leaves
Node's `keepAliveTimeout` at its 5 s default. The load balancer keeps an idle connection to a
target for 60 s. When it sends a request down a connection that Node is closing, it answers 502
and the API never sees the request, so nothing is logged. 3 across the three runs here (2 of
23,573 downloads, 1 of 69,457 reads, 0 in the mixed run); none behind nginx in earlier rounds. The usual fix is a keep-alive
timeout above the load balancer's idle timeout: 65 s, with `headersTimeout` above that.

**B. `create-webiny-project --hosting-type`.** `--help` lists the values as `"aws"` and
`"server"`. With `server`, and also with `--template standalone`, it picks the AWS template and
fails with `ENOENT ... _templates/aws/postgres`. Only `--hosting-type standalone` works.

**C. `security.createApiKey` without `slug`.** The GraphQL input declares `slug: String`
(optional), but `createApiKeyInputSchema` requires it. The error is "Invalid input: expected
string, received undefined", without the field name.

## Not done

- A CPU profile of a process during file delivery, to see where the main thread's time goes per
  download (TLS for the S3 connection is one candidate).
- Write-only ramp, websockets, scheduled actions and SIGTERM scenarios on this setup.
- Repeat rounds: each ramp ran once here, so a one-step difference is within noise.
- A/B against an older build: none before alpha.13 has S3 storage.

Run folders: `results/20261127-122810-files-ramp`, `results/20261127-123934-read-ramp`,
`results/20261127-125046-mixed-ramp`. Charts: `node report/alpha13-charts.mjs`.
