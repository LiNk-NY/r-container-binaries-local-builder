# R Binaries Local Builder

Builds Bioconductor R package binaries on a single machine with Docker.

This is a stripped-down version of
[r-container-binaries-k8s-builder](https://github.com/Bioconductor/r-container-binaries-k8s-builder).
It builds packages the same way, but has no Kubernetes, GitHub Actions or
upload steps:

| k8s-builder | local-builder |
| --- | --- |
| GitHub Actions run the loop every 5 minutes | `bin/bioc-build run` loops on the server |
| State lives in a `build/*` git branch | State lives in a cycle directory |
| One Kubernetes Job per package | One Docker container per package |
| Scheduler limits concurrency by CPU requests | `MAX_JOBS` build slots |
| `backoffLimit`, `activeDeadlineSeconds` | `BUILD_ATTEMPTS`, `BUILD_TIMEOUT_SECONDS` |
| 500Gi NFS volume per cycle | A directory on local disk, bind-mounted at `/mnt` |
| Index, merge old binaries from GCS, `rclone` upload | Index; `bin/bioc-upload` merges and uploads (see [Uploading to the Bioconductor bucket](#uploading-to-the-bioconductor-bucket)) |
| README status table, Slack notification | `bin/bioc-build status` |

## Requirements

- Linux with Docker (the user must be able to run `docker` without `sudo`,
  or set `DOCKER="sudo docker"`)
- `bash`, `python3` (standard library only), `flock`, GNU coreutils
- Internet access to pull the image and download package sources from CRAN
  and Bioconductor
- Disk space: k8s-builder allocates a 500 GiB volume per cycle for the
  shared library and tarballs, and the Bioconductor images are 5–8 GB each

## Quick start

```bash
export BIOC_BUILD_ROOT=/data/bioc-builds   # a large disk

# Smoke test: one package and its Bioconductor dependencies
bin/bioc-build start --only S4Vectors ghcr.io/bioconductor/bioconductor_docker:devel

# Full cycle; run it in tmux or screen (or see "Running unattended")
bin/bioc-build start ghcr.io/bioconductor/bioconductor_docker:RELEASE_3_22
```

`start` pulls the image, computes the dependency graph with `deps_json.R`,
then runs the build loop until every package has been built, has failed, or
is blocked by a failed dependency. It then writes the `PACKAGES` index.

The results are in `$BIOC_BUILD_ROOT/<cycle>/data/tarballs/`. That folder
is the `src/contrib` level of a repository, so give it to R as a
`contriburl`, inside a container from the same image:

```r
install.packages("S4Vectors", contriburl = "file:///data/bioc-builds/<cycle>/data/tarballs")
```

To serve it as a full repository (`repos = ...`), copy or link it to
`<repo>/src/contrib/`.

## Commands

```
bioc-build start [--only PKG,...] [--mirror DIR] [--no-pull] [--no-run] IMAGE
bioc-build run CYCLE_DIR          # run or resume until finished, then index
bioc-build status CYCLE_DIR       # progress and running builds
bioc-build stop CYCLE_DIR         # stop the driver and remove running builds
bioc-build index CYCLE_DIR        # (re)write the PACKAGES index
bioc-build clean [--all] CYCLE_DIR
bioc-build list
```

- `--only` limits a cycle to the named packages plus their Bioconductor
  dependencies (useful for testing). The full graph is kept as
  `biocdeps.full.json`.
- `--no-pull` uses a local image as is.
- `--mirror DIR` takes Bioconductor software sources from a local mirror
  (see [Building from a local mirror](#building-from-a-local-mirror)).
- `stop` then `run` resumes a cycle. Builds that were interrupted are
  started again. The same happens after a reboot.
- `clean` deletes the shared library and staging files (the bulk of the disk
  use) but keeps tarballs and logs. `clean --all` deletes the cycle directory.
  The builds run as root inside the container, so their files are owned by
  root; `clean` deletes them from inside a container, so you don't need
  `sudo`.

## Settings

| Variable | Default | Meaning |
| --- | --- | --- |
| `BIOC_BUILD_ROOT` | `~/bioc-builds` | Where cycle directories are created |
| `BIOC_MIRROR` | none | Local Bioconductor mirror for `start`, as with `--mirror` |
| `MAX_JOBS` | min(2/3 of CPUs, RAM GiB / 4) | Concurrent builds |
| `BUILD_TIMEOUT_SECONDS` | 3600 | A build running longer is killed (BBS `INSTALL` timeout) |
| `BUILD_ATTEMPTS` | 2 | Attempts per package before it is marked failed |
| `BUILD_MEMORY_LIMIT` | `16g` | `docker run --memory` for each build; a build that exceeds it is recorded as out of memory. Set to an empty string for no limit |
| `BUILD_NCPUS` | 1 | Cores per build: dependencies install in parallel (`Ncpus`) and `make` runs with `-j`. If a package fails, its last attempt runs serially, since some packages' Makefiles break under `-j` |
| `BUILD_CPU_LIMIT` | `BUILD_NCPUS` if above 1, else none | `docker run --cpus` for each build; set to an empty string for no cap |
| `BUILD_NICE` | none | Run each build under `nice -n` (e.g. `19`) |
| `BUILD_CPU_SHARES` | none | `docker run --cpu-shares` for each build; `2` gives the lowest CPU weight |
| `BUILD_P3M` | 1 | On release images whose CRAN repository serves only sources (the AnVIL images use `cloud.r-project.org`), install CRAN dependencies as [P3M](https://p3m.dev) binaries for the image's Ubuntu codename (`/etc/os-release`). Binaries still need their runtime libraries in the image. `0` keeps the image's CRAN repository |
| `BUILD_RUNIVERSE` | 1 | On R-devel images, install CRAN dependencies as [R-universe](https://cran.r-universe.dev) binaries when it has them for the image's distro, architecture and R version (P3M has no R-devel binaries). `0` installs them from source |
| `POLL_SECONDS` | 30 | How often the driver checks builds |
| `DOCKER` | `docker` | Container CLI command |
| `TERRA_R_PLATFORM`, `TERRA_R_PLATFORM_BINARY_VERSION` | none | Passed into every container of the cycle, for images that don't set them; see [Example: an AnVIL image](#example-an-anvil-image). Read by `start` and kept in `cycle.env` |

To run builds at low priority, set both `BUILD_NICE=19` and
`BUILD_CPU_SHARES=2`. Under cgroup v2 every container is its own cgroup, and
niceness only orders processes within a cgroup; against other users'
processes, the kernel goes by the container's CPU weight, which
`--cpu-shares` sets. Containers sit under `system.slice`, which has the same
weight as `user.slice` by default, so when other users keep the machine busy
the builds can still get up to half of the CPU time. Lowering that further
needs root (for example, a low `CPUWeight` on a slice passed with
`--cgroup-parent`).

`MAX_JOBS` and the limits are read when `run` starts, so you can change them
by stopping the cycle and running it again.

## Cycle directory

```
<cycle>/
├── cycle.env                 # cycle ID, image, pinned image ID, mirror
├── mirror-sync.txt           # with --mirror: the mirror's last-sync record
├── biocdeps.json             # dependency graph (Bioconductor software only)
├── uniquedeps.json
├── bioc_version  r_version  container_name
├── ready_packages.txt        # ready to build on the last poll
├── remaining-packages.json   # unbuilt packages and their unbuilt deps
├── logs/
│   ├── dispatched-packages.txt
│   ├── successful-packages.txt
│   ├── failed-packages.txt
│   └── <Package>/
│       ├── build-success.log | build-fail.log
│       ├── attempt-<n>.log    # logs of earlier failed attempts
│       └── attempts
├── PACKAGES  indexed_packages_count  cycle_complete_time   # after index
│   (logs/index.log has the indexing output)
└── data/                     # mounted at /mnt in every container
    ├── .scripts/             # copy of pod/ taken when the cycle started
    ├── library/              # shared library of built packages
    ├── tarballs/             # the binaries and PACKAGES index
    └── .staging/
```

The image is pinned by ID when the cycle starts, so every build in a cycle
uses the same image even if its tag is updated during the cycle.

## How a build is judged

A package succeeds when its container exits 0 and its log shows that the
binary tarball was produced (`packaged installation of '<pkg>' as
<pkg>_<version>_....tar.gz`). Otherwise it is retried until
`BUILD_ATTEMPTS` is reached and then recorded in `failed-packages.txt`. The
first line of `build-fail.log` gives the reason (exit code, out of memory,
timeout, or no tarball). Packages that depend on a failed package are never
started and are reported as blocked.

Packages are published to the shared library by an atomic rename (see ADR
0001 in r-container-binaries-k8s-builder), so builds running at the same time
never see a partly written package.

## Running unattended

`bin/bioc-tmux` runs `start` or `run` in a detached tmux session, so the
cycle keeps going after you log out, and also appends the output to
`$BIOC_BUILD_ROOT/tmux-logs/<session>-<time>.log`:

```bash
ssh supermicro
cd ~/r-container-binaries-local-builder
bin/bioc-tmux start ghcr.io/bioconductor/bioconductor_docker:devel
# detach with the tmux prefix then d (Ctrl-b d by default); reattach with:
tmux attach -t bioc-bioconductor-docker-devel
```

To detach, press the tmux prefix key followed by `d`. The prefix is
`Ctrl-b` unless your `~/.tmux.conf` changes it (`set -g prefix C-a` makes it
`Ctrl-a`). You can also press the prefix and `:` to open the tmux command
prompt, then type `detach`. Don't type `detach` in the pane itself: it shows
`bioc-build` output, not a shell.

- The session is named after the image (`start`) or the cycle directory
  (`run`); use `--session NAME` to choose another. If that session already
  exists, nothing is started.
- `--detach` starts the session without attaching to it.
- Settings such as `MAX_JOBS` or `BUILD_MEMORY_LIMIT` are taken from your
  current shell, even if a tmux server is already running.
- When `bioc-build` finishes, the window shows its exit status and waits for
  Enter before closing.
- After a reboot, resume with `bin/bioc-tmux run ~/bioc-builds/<cycle>`.

To reattach straight from your own machine, give ssh the command and `-t`:

```bash
ssh -t supermicro tmux attach -t <session>
```

ssh allocates a terminal for an interactive login, but not when it is given a
command to run. tmux needs a terminal (without one it fails with
`open terminal failed: not a terminal`), so `-t` asks for one. Commands that
only print output, such as
`ssh supermicro r-container-binaries-local-builder/bin/bioc-build list`,
don't need it.

### Example: a full cycle on a shared 96-core server

These are the settings used for a RELEASE_3_24 cycle on a shared server
with 96 CPUs and 1 TB of RAM. Adjust the numbers to your machine.

```bash
ssh supermicro
cd ~/r-container-binaries-local-builder
export BIOC_BUILD_ROOT=~/bioc-builds MAX_JOBS=48 BUILD_NCPUS=4 \
       BUILD_MEMORY_LIMIT=32g BUILD_NICE=19 BUILD_CPU_SHARES=2
bin/bioc-tmux --session bioc-3-24 start \
    ghcr.io/bioconductor/bioconductor_docker:RELEASE_3_24
# detach (prefix d, or prefix : then "detach"), then log out
```

Why these values:

- `MAX_JOBS=48` with `BUILD_NCPUS=4`: each build is capped at 4 CPUs, so
  at most 192 CPUs' worth of work is requested on 96 cores. Early in a cycle
  few packages are ready, and each build compiles many of its own
  dependencies, so it uses all 4. Later many packages are ready but most
  builds compile one package, so the slots keep the machine busy. In a
  smoke test from when builds still installed Suggests, the BiocGenerics
  build (which compiled most of its Suggests) took 13 minutes with 8 cores
  against 38 minutes with 1.
- `BUILD_MEMORY_LIMIT=32g`: parallel installs and `make -j` in one build use
  more memory than a serial build; 16g risks killing heavy C++ builds.
- `BUILD_NICE=19` and `BUILD_CPU_SHARES=2`: other users' work comes first,
  so oversubscribing the CPUs only slows the builds down (see Settings).
- `--session` gives the session a short fixed name. Add `--no-pull` if the
  image is already pulled and you want to use it as is.

Check progress from any login, without attaching:

```bash
cd ~/r-container-binaries-local-builder
export BIOC_BUILD_ROOT=~/bioc-builds
bin/bioc-build list                          # cycle directories and state
bin/bioc-build status ~/bioc-builds/<cycle>  # built, failed, running, blocked
tail -f ~/bioc-builds/tmux-logs/bioc-3-24-*.log
tmux attach -t bioc-3-24                     # watch live
```

To change settings partway through, stop the cycle, close the old tmux
session (press Enter in it, or `tmux kill-session -t bioc-3-24`), change the
exports, and resume. Packages already built are kept, and interrupted builds
start again:

```bash
bin/bioc-build stop ~/bioc-builds/<cycle>
export MAX_JOBS=32                           # for example
bin/bioc-tmux --session bioc-3-24 run ~/bioc-builds/<cycle>
```

The binaries and the `PACKAGES` index end up in
`~/bioc-builds/<cycle>/data/tarballs/`.

### Example: an AnVIL image

BiocManager looks for container binaries at
`https://bioconductor.org/packages/<bioc_version>/container-binaries/<platform>/`.
It takes `<platform>` from `BIOCONDUCTOR_NAME` when the image sets
`BIOCONDUCTOR_DOCKER_VERSION`, and otherwise from `TERRA_R_PLATFORM`, with
`TERRA_R_PLATFORM_BINARY_VERSION` as the version. That version's
major.minor must match `BiocManager::version()`.

The AnVIL RStudio images, such as
`ghcr.io/anvilproject/anvil-rstudio-r46:3.23.1`, set neither pair. They are
built on Terra's base image (Ubuntu 22.04) rather than on
`bioconductor_docker` (Ubuntu 24.04), so they can't use the
`bioconductor_docker` binaries and need their own. Set the two Terra
variables when starting the cycle: `start` records them in `cycle.env`,
passes them into every container, and the cycle's `container_name` becomes
`TERRA_R_PLATFORM`.

```bash
ssh supermicro
cd ~/r-container-binaries-local-builder
export BIOC_BUILD_ROOT=~/bioc-builds MAX_JOBS=48 BUILD_NCPUS=4 \
       BUILD_MEMORY_LIMIT=32g BUILD_NICE=19 BUILD_CPU_SHARES=2 \
       TERRA_R_PLATFORM=anvil-rstudio-r46 TERRA_R_PLATFORM_BINARY_VERSION=3.23
bin/bioc-tmux --session bioc-anvil-3-23 start \
    ghcr.io/anvilproject/anvil-rstudio-r46:3.23.1
cat ~/bioc-builds/<cycle>/container_name   # anvil-rstudio-r46
```

`bioc-upload` then uploads to
`gs://bioconductor-packages/3.23/container-binaries/anvil-rstudio-r46/`.
For BiocManager to use the binaries, the image (or the user's
`~/.Renviron`) needs the same two variables:

```
TERRA_R_PLATFORM=anvil-rstudio-r46
TERRA_R_PLATFORM_BINARY_VERSION=3.23
```

`BiocManager::containerRepository()` then returns the repository. Keep the
platform name for one OS and system library set: if a later image of the
same Bioconductor version moves to another Ubuntu release, rebuild, or use a
new name.

Alternatively, run it as a transient systemd user service, with its output
in the journal. Transient units don't survive a reboot either, so resume
with `run` after one:

```bash
systemd-run --user --unit=bioc-build-devel \
  -E BIOC_BUILD_ROOT=/data/bioc-builds \
  ~/r-container-binaries-local-builder/bin/bioc-build run /data/bioc-builds/<cycle>
journalctl --user -fu bioc-build-devel
```

For the service to keep running after you log out, enable lingering once
with `loginctl enable-linger`.

## Building from a local mirror

By default each build downloads its Bioconductor sources from
bioconductor.org. With `--mirror DIR` (or `BIOC_MIRROR=DIR`), a cycle
takes every Bioconductor software package, both the one being built and
its Bioconductor dependencies, from a local mirror instead. `DIR` is the
site root that
[bioc-mirror-index](https://github.com/LiNk-NY/bioc-mirror-index)'s
`mirror-sync` writes to: it must hold
`packages/<bioc_version>/bioc/src/contrib/PACKAGES` for the image's
Bioconductor version. The mirror's code index is built from the same
tarballs, so binaries and index match.

```bash
# On the server: a source-only mirror of release and devel
DEST=~/bioc-mirror REPOS=bioc INCLUDE='/src/contrib/' \
    ~/bioc-mirror-index/bin/mirror-sync

bin/bioc-tmux start --mirror ~/bioc-mirror \
    ghcr.io/bioconductor/bioconductor_docker:devel
```

How it works:

- The mirror is mounted read-only at `/bioc-mirror` in every container of
  the cycle. Its path is saved in `cycle.env`, so `run` uses the same
  mirror after a stop or a reboot.
- `pod/bioc_repos.R` replaces the `BioCsoft` repository with
  `file:///bioc-mirror/packages/<bioc_version>/bioc`, for both the
  dependency graph (`deps_json.R`) and the builds (`build_pkg.sh`).
  `getOption("repos")` can't replace a Bioconductor repository, so
  `build_pkg.sh` passes the package database to
  `BiocManager::install(available = ...)`, which hands it to
  `install.packages()`.
- Only `BioCsoft` comes from the mirror. CRAN (or R-universe),
  annotation and experiment-data packages still come from their usual
  repositories.
- `start` copies the mirror's `.mirror-sync/last-sync` to
  `mirror-sync.txt` in the cycle directory, as a record of which mirror
  state the cycle built from.

Each build installs whatever version the mirror's `PACKAGES` lists at that
moment. A sync during a cycle (for example from a nightly cron) can
therefore change versions partway through. bioconductor.org changes
during a cycle in the same way. `mirror-sync.txt` records the mirror's
state when the cycle started. To build exactly one mirror state, pause
the sync until the cycle finishes.

## Uploading to the Bioconductor bucket

Only authorized users can do this: it needs write access to the
`gs://bioconductor-packages` bucket, which is limited to the Bioconductor
core team. Without it, the binaries stay on disk and can be installed with
a `file://` `contriburl` (see [Quick start](#quick-start)).

Binaries are served from

```
gs://bioconductor-packages/<bioc_version>/container-binaries/<container_name>/src/contrib/
```

for example
`gs://bioconductor-packages/3.24/container-binaries/bioconductor_docker_devel-amd64/src/contrib/`
([browse in the Cloud console](https://console.cloud.google.com/storage/browser/bioconductor-packages/3.24)).
`<bioc_version>` and `<container_name>` are in the cycle directory's
`bioc_version` and `container_name` files. The container name comes from
`BIOCONDUCTOR_NAME` in the image, so devel and release images upload to
different directories.

`bin/bioc-upload` does the upload from the server that ran the cycle:

```bash
ssh supermicro
cd ~/r-container-binaries-local-builder
gcloud auth login --no-launch-browser        # once; an authorized account
bin/bioc-upload --dry-run ~/bioc-builds/<cycle>
bin/bioc-upload ~/bioc-builds/<cycle>
```

It needs the [Google Cloud CLI](https://cloud.google.com/sdk/docs/install)
and runs only on a finished, indexed cycle whose driver has stopped. It:

1. Checks that the active `gcloud` account can create and delete objects in
   the bucket, and stops before touching anything if not.
2. Merges the index. The cycle's `PACKAGES` lists only the packages this
   cycle built; uploading it as is would drop every package that failed, was
   blocked, or wasn't part of the cycle, although their older binaries are
   still in the bucket. As in k8s-builder, it downloads the bucket's
   `PACKAGES` and the binaries of those packages and indexes them with the
   new ones, in the cycle's image. It stops if the merged index has fewer
   packages than the bucket's.
3. Shows the destination, account and counts, and asks before uploading
   (`--yes` skips the question; `--dry-run` stops here).
4. Uploads the tarballs, then the index, so the index never lists a file
   that isn't there yet. The index is uploaded with `Cache-Control:
   no-cache`, so clients don't get a cached copy of the old one.
5. Appends a line to `uploads.log` in the cycle directory.

Tarballs already in the bucket are overwritten when a package is rebuilt at
the same version, which keeps them matching the `MD5sum` in the new index.
Older versions stay in the bucket; the index lists only the latest. To test
against another bucket, set `BIOC_UPLOAD_BUCKET`.

`--exclude REGEX` leaves out packages whose name matches a POSIX extended
regex, such as large data packages with no compiled code, which users can
install from the source repository just as quickly:

```bash
bin/bioc-upload --exclude '^(Xtra)?SNPlocs\.' ~/bioc-builds/<cycle>
```

Excluded packages are not uploaded, not carried over from the bucket, and
not listed in the new index. Their files already in the bucket are kept.
Repeat `--exclude` to give several patterns.

`--exclude-from FILE` reads the patterns from a file, one per line. Lines
are globs matched against the whole package name (`BSgenome.*`), or regexes
when they start with `re:`; blank lines and `#` comments are ignored.
[`upload-exclude.txt`](upload-exclude.txt) lists the large data packages
(SNPlocs, BSgenome, MafDb, phastCons and others; about 29 GB of a 3.24
release cycle):

```bash
bin/bioc-upload --exclude-from upload-exclude.txt ~/bioc-builds/<cycle>
```

### A core set within a size limit

`bin/bioc-core-set` picks the packages to upload when storage is limited
(for example the 10 GB free tier of Backblaze B2). It ranks Bioconductor
software packages by
[download score](https://bioconductor.org/packages/stats/) (distinct
downloaders over the last 12 months) and, from the top, adds each package
with the Bioconductor packages it needs to install (Depends, Imports,
LinkingTo), stopping at the first that would go over the limit. CRAN
packages are left out and don't count; they install from the container's
CRAN repository. Packages matching `--exclude-from` are never added.

```bash
bin/bioc-core-set --max-gb 9 --exclude-from upload-exclude.txt \
  --output upload-core-3.24.txt ~/bioc-builds/<cycle>
bin/bioc-upload --include-from upload-core-3.24.txt --max-gb 9 ~/bioc-builds/<cycle>
```

[`upload-core-3.24.txt`](upload-core-3.24.txt) is the 3.24 release list:
the top 1264 software packages and their dependencies, 1361 packages,
8.99 GB. With `--include-from`, packages not in the list are neither
uploaded nor kept in the index, even if the bucket already has them.
`--max-gb` stops before uploading if the packages in the new index take
more than that. Sizes are in GB of 10^9 bytes. Old versions stay in the
bucket and count towards storage, so leave room for them.

### Uploading to Backblaze B2 (or another rclone remote)

`--remote NAME` uploads with [rclone](https://rclone.org/) to the remote
`NAME` instead of with `gcloud`, to `NAME:<bucket>/<bioc_version>/...`.
Create the remote once with `rclone config` (type `b2`), using a B2
application key restricted to the bucket with the `listFiles`, `readFiles`,
`writeFiles` and `deleteFiles` capabilities:

```bash
bin/bioc-upload --remote b2 --include-from upload-core-3.24.txt --max-gb 9 \
  --dry-run ~/bioc-builds/<cycle>
```

B2 keys can't be asked what they're allowed to do, so the access check
writes a small file to the destination and deletes it. On B2:

- Overwriting a file keeps the old one as a hidden version, which still
  counts towards storage. Set the bucket's lifecycle rule to "Keep only the
  last version".
- The index is uploaded without `Cache-Control: no-cache`; set a short
  `Cache-Control` in the bucket's info if clients see a stale `PACKAGES`.

### Checking the upload

```r
contrib <- "https://storage.googleapis.com/bioconductor-packages/3.24/container-binaries/bioconductor_docker_devel-amd64/src/contrib"
nrow(available.packages(contriburl = contrib))
install.packages("S4Vectors", contriburl = contrib)
```

## Layout

```
bin/bioc-build             # the driver (all commands)
bin/bioc-tmux              # runs start/run in a detached tmux session
bin/bioc-upload            # uploads a cycle to the Bioconductor bucket (authorized users)
bin/bioc-core-set          # picks a core set of packages within a size limit
upload-exclude.txt         # packages bioc-upload --exclude-from leaves out
upload-core-3.24.txt       # 3.24 core set for bioc-upload --include-from
lib/find_ready_pkgs.py     # picks packages whose deps are built (unchanged from k8s-builder)
lib/cycle_status.py        # progress and completion check
pod/deps_json.R            # dependency graph (from k8s-builder; BioCsoft can come from a mirror)
pod/bioc_repos.R           # Bioconductor repositories, with BioCsoft from a local mirror
pod/build_pkg.sh           # runs in each build container
pod/index.sh               # writes PACKAGES
```
