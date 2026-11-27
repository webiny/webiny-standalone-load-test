# Running the load tests on managed AWS services

`ec2/` puts the whole stack on one EC2 host. Here every part has a machine or a managed service of
its own, as a customer running the standalone API on AWS would set it up:

| part | runs on |
| --- | --- |
| API | `api-1` and `api-2`: c7g.large each (2 Graviton cores, 4 GB), one API process per machine, no container limits (`compose.api.yml`) |
| load balancer | internal Application Load Balancer, round-robin, port 80 to port 3000 on both machines |
| Postgres | RDS Postgres 17, db.m7g.large (2 vCPUs, 8 GB), single-AZ, TLS |
| Valkey | ElastiCache Valkey 8, cache.t4g.small, one node |
| uploaded files | an S3 bucket (`WEBINY_S3_BUCKET`), reached through the instance role |
| k6, Node clients, samplers | `runner`: c7g.xlarge (`compose.runner.yml`) |

A VPC of its own (10.89.0.0/16), two public subnets (the load balancer, RDS and ElastiCache need
two availability zones; the instances all run in the first one), and a security group that lets
everything in the VPC reach everything else and nothing in from outside. Access is through SSM.

The machines are about $0.40 an hour, RDS about $0.20, ElastiCache and the load balancer about
$0.05 each: about $0.70 an hour in eu-central-1, before traffic and storage. Check current prices.

## Builds

The API machines are separate, so uploaded files have to be in a bucket both can read. That takes
a build made with S3 file storage: in the project's `webiny.config.tsx`, replace
`<Infra.FileStorage path=... />` with

```tsx
<Infra.FileStorage.S3 bucket={process.env.WEBINY_S3_BUCKET || "set-at-runtime"} />
```

and keep the `uploadSecret`. The bucket name is not baked in: the API reads `WEBINY_S3_BUCKET` when
it starts, and `push.sh` sets it. The first published alpha with S3 storage is the one after
6.6.0-alpha.12. Older builds still run here with local storage, so the GraphQL scenarios compare,
but a file uploaded through one machine is not on the other.

## Running

```
AWS_PROFILE=default ec2-managed/up.sh        # ~15 minutes, most of it RDS; ids in ec2-managed/state.env
DB=webiny_alpha13 ec2-managed/push.sh 6.6.0-alpha.13-postgres-s3
ec2-managed/ssm.sh runner 'ec2-managed/run.sh files-ramp files.js -e START=10 -e STEP=10'
ec2-managed/ssm.sh runner 'ec2-managed/run.sh read-ramp ramp.js -e SCENARIO=read -e START=20 -e STEP=20'
ec2-managed/pull.sh                          # the runner's results/ into results/
ec2-managed/down.sh                          # removes everything up.sh made, both buckets included
```

`push.sh` ships the builds named and starts the first one on both API machines. A database copied
from the local Docker stack goes along with `DUMPS="webiny_alpha12"`; a new database starts empty
(install it, run `scripts/seed.mjs 3000` from the runner, add the `tasks` permission to the
load-test key, then `ec2-managed/reset-db.sh --save`).

On the runner, `ec2-managed/api.sh` starts, stops and waits for both API machines over SSH,
`ec2-managed/reset-db.sh` restores the baseline, and `ec2-managed/ab.sh` runs one test for several
builds in turn (`AB_BUILDS="label:build:database ..."`). Long runs: start them detached
(`nohup setsid ... &`) and poll, since an SSM command stops when it times out.

`run.sh` writes the same files as `scripts/run.sh`, so `scripts/steps.mjs` and
`scripts/resources.mjs` read them unchanged. On top of that, `cloudwatch.csv` has RDS and
ElastiCache CPU and connections per minute, the only view of their CPU from here.

## What differs from `ec2/`

- The load balancer's idle timeout is the default 60 s. A websocket with no traffic for 60 s, or a
  download that stalls for 60 s, is closed by it; behind nginx neither was.
- Deregistration delay is 30 s, not the default 300 s, so a restarted machine takes traffic again
  as soon as two health checks (10 s apart) pass.
- No container limits on the API: each process has a whole c7g.large. Under `ec2/` each had 1.5
  cores and 1 GB, so memory numbers here are not capped at 1 GB.
- Postgres connections go over TLS to another machine, and Valkey over the network, where `ec2/`
  had both on the same host.
