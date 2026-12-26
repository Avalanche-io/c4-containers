# C4 Containers

Container images and deployment examples for the [C4](https://github.com/Avalanche-io/c4) content-addressable identification system.

## Images

### `ghcr.io/avalanche-io/c4` — Minimal CLI

Scratch-based image with just the static c4 binary (~7MB), TLS certificates, and timezone data. Works with local storage or S3-compatible object stores.

```bash
# Identify a directory
docker run -v $(pwd):/data ghcr.io/avalanche-io/c4 id /data

# Scan with local store
docker run -v $(pwd):/data -v c4store:/store -e C4_STORE=/store \
  ghcr.io/avalanche-io/c4 id -s /data

# Scan with S3 store
docker run -v $(pwd):/data \
  -e C4_STORE=s3://bucket/prefix?region=us-west-2 \
  -e AWS_ACCESS_KEY_ID=... \
  -e AWS_SECRET_ACCESS_KEY=... \
  ghcr.io/avalanche-io/c4 id -s /data

# Reconcile a directory to match a c4m manifest
docker run -v ./manifest.c4m:/manifest.c4m:ro -v ./target:/data \
  -v c4store:/store -e C4_STORE=/store \
  ghcr.io/avalanche-io/c4 patch /manifest.c4m /data/

# Diff two directories
docker run -v ./old:/old:ro -v ./new:/new:ro \
  ghcr.io/avalanche-io/c4 diff /old /new
```

### `ghcr.io/avalanche-io/c4-pipeline` — CI/CD and Media

Alpine-based with c4 + git, curl, jq, ffprobe. For build pipelines, media asset management, and automation scripts.

```bash
docker run -v $(pwd):/data ghcr.io/avalanche-io/c4-pipeline id /data
```

### `ghcr.io/avalanche-io/c4-s3worker` — S3 Bucket Scanner

Scans an S3 bucket and produces a c4m manifest. Downloads objects via the AWS CLI, then computes C4 IDs with the c4 binary. Works with any S3-compatible provider.

```bash
docker run \
  -e S3_BUCKET=my-bucket \
  -e S3_PREFIX=assets/ \
  -e AWS_ACCESS_KEY_ID=... \
  -e AWS_SECRET_ACCESS_KEY=... \
  -v ./output:/output \
  ghcr.io/avalanche-io/c4-s3worker
# Output: ./output/manifest.c4m
```

## Compose Examples

### Scanner — capture a directory state

```bash
C4_INPUT=/path/to/scan docker compose -f compose/scanner.yml up
```

Produces `compose/output/manifest.c4m`, with content stored in the `c4store` Docker volume. Compose resolves the relative paths in these files from the `compose/` folder.

### S3 Pipeline — scan, store, materialize

```bash
cp compose/.env.example compose/.env
# Edit .env with your S3 credentials
docker compose -f compose/s3-pipeline.yml run scan
docker compose -f compose/s3-pipeline.yml run materialize
docker compose -f compose/s3-pipeline.yml run verify
```

Full workflow: scan a directory, store content to S3, ship the c4m file, materialize at the destination, then `verify` prints any difference between the c4m and the result (nothing when they match; `c4 diff` exits 0 either way).

### Materializer — hydrate from stored content

```bash
C4_MANIFEST=$PWD/target.c4m docker compose -f compose/materializer.yml up
```

`C4_MANIFEST` names the c4m file; a relative path is taken from `compose/`. The result lands in `compose/output/`, from the content the scanner stored in the `c4store` volume. `compose/output/` is made equal to the c4m: anything else there is removed, the scanner's `manifest.c4m` included (the prior state is stored in the `c4store` volume, and the run prints the `c4 patch -r` command that restores it). Copy the scanner's c4m out of `compose/output/` before naming it here.

The files a run removes are kept only in the `c4store` volume, so `docker compose -f compose/materializer.yml down -v` deletes those kept copies with it. Get back what you need first: the whole prior state with the revert line the run printed (`C4_MANIFEST=$PWD/target.c4m docker compose -f compose/materializer.yml run --rm materialize patch -r <ID> /output/`), or one file by its C4 ID (`… run --rm materialize cat <C4 ID> > file`).

## Kubernetes Examples

### Render Pipeline (`k8s/render-pipeline.yaml`)

Full VFX/media render workflow:
1. **Init container** materializes assets from S3 to shared volume
2. **Render container** processes assets
3. **Sidecar** captures output to the S3 store and writes `output.c4m`

The c4m manifest is the contract: `assets.c4m` defines inputs (checked into source control), `output.c4m` captures outputs (build artifact). Content lives in S3. The example writes `output.c4m` to an `emptyDir`, which is deleted with the pod; the same c4m is in the S3 store, and `c4 cat` of the ID the sidecar's log prints (`stored: <ID>`) returns it. Mount a PersistentVolumeClaim at `/artifacts` to keep the file.

### Scanner CronJob (`k8s/scanner-cronjob.yaml`)

Daily snapshot of a PersistentVolume. Diff consecutive snapshots to see exactly what changed. The Job fails when `c4 id -s` does: exit 2 when a file was recorded with nulls, unreadable or not stored (the snapshot is written, but partial), and, from c4 1.0.27, exit 1 when the store fails.

### Materializer Job (`k8s/materializer-job.yaml`)

Hydrate a PersistentVolume from a c4m manifest. Pre-flight check ensures all content is available before writing.

## Building

```bash
# From a release tag (default: v1.0.28)
docker build --build-arg C4_VERSION=v1.0.28 -t ghcr.io/avalanche-io/c4:v1.0.28 c4/

```

### Base images

Every image a build pulls is pinned by digest, so the same commit builds from the same base images each time. None is pulled from Docker Hub, which limits pulls without a login.

| Image                           | Used by                       | Pulled from                                                                                                  |
| ------------------------------- | ----------------------------- | ------------------------------------------------------------------------------------------------------------ |
| `golang:1.24-alpine`            | all three images, to build c4 | `public.ecr.aws/docker/library/golang`, where Docker publishes its official images                           |
| `alpine:3.21`                   | `c4-pipeline`, `c4-s3worker`  | `public.ecr.aws/docker/library/alpine`, the same                                                             |
| `moby/buildkit:buildx-stable-1` | CI only, to run the builds    | `public.ecr.aws/vend/moby/buildkit`, a third party's mirror: BuildKit itself is published only on Docker Hub |

Each pin is the digest Docker Hub serves for that tag, so a mirror can drop an image but not substitute another. CI checks every pin before it builds. It fails, naming the pin, when ECR Public or Docker Hub no longer serves it. It warns when one of them could not be asked, and when the tag has moved to a newer image.

**Each release moves the pins first,** which is how security updates to the base images arrive:

```bash
.github/check-pins.sh --update
```

It prints each pin old and new, rewrites the Dockerfiles and the workflow, and checks the result. With nothing newer published it changes nothing. A release that skips it shows as "a newer … is published" warnings on its CI run. It needs `python3` and `git`. With no arguments the script checks every pin in the repository. It exits 1 when a pin is wrong and 2 when a registry could not be asked; a release needs 0.

## S3-Compatible Stores

All images support any S3-compatible object store. The `c4` binary reads
the endpoint from `C4_S3_ENDPOINT` (with `AWS_ACCESS_KEY_ID` and
`AWS_SECRET_ACCESS_KEY` for credentials); `compose/s3-pipeline.yml` passes
`C4_S3_ENDPOINT` from `compose/.env` to each c4 container. The `c4-s3worker` image also
accepts `S3_ENDPOINT` for its `aws s3 sync` step and passes it on to c4.

| Provider     | Endpoint                                                |
| ------------ | ------------------------------------------------------- |
| AWS S3       | (default, no endpoint needed)                           |
| MinIO        | `C4_S3_ENDPOINT=http://minio.local:9000`                |
| Backblaze B2 | `C4_S3_ENDPOINT=https://s3.us-west-002.backblazeb2.com` |
| Wasabi       | `C4_S3_ENDPOINT=https://s3.wasabisys.com`               |
| Ceph RGW     | `C4_S3_ENDPOINT=http://ceph-rgw.local`                  |

## License

Apache 2.0
