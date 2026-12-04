#!/bin/bash
# build_pkg.sh - Runs inside a build container. Installs one package with
# `--build` and publishes the results to the cycle's data directory (/mnt).
# Its output (the container log) is the build log that bioc-build judges.
#
# Ported from dispatch_k8s_job.sh in r-container-binaries-k8s-builder. The
# publish protocol is unchanged (see that repo's
# docs/adr/0001-atomic-publish-to-shared-nfs-library.md): a package directory
# in /mnt/library is immutable once published, and files are staged in
# /mnt/.staging and renamed into place, so concurrent builds never see a
# partially written package or tarball.
#
# Input: the PKG environment variable, and optionally BUILD_NCPUS (cores
# for parallel dependency installs and make -j; default 1) and
# BUILD_RUNIVERSE (0 turns off R-universe CRAN binaries on R-devel;
# default 1), BUILD_P3M (0 turns off P3M CRAN binaries on release images
# with a source-only CRAN repository; default 1), and BIOC_MIRROR (a local Bioconductor mirror mounted by
# bioc-build; Bioconductor software sources then come from it).

set -euxo pipefail
shopt -s nullglob

: "${PKG:?PKG must be set}"

export TEMP_LIBRARY="/tmp/library"
export SHARED_LIBRARY="/mnt/library"
TARDIR="/mnt/tarballs"
# Same filesystem as the destinations (so rename is atomic) but outside
# every directory that is read (library, tarballs).
STAGEDIR="/mnt/.staging"
# Unique per container; names staging paths on the shared volume.
STAGE_TAG="$(hostname)"
WORKDIR="/tmp/build"
export BUILD_NCPUS="${BUILD_NCPUS:-1}"
export BUILD_RUNIVERSE="${BUILD_RUNIVERSE:-1}"
if [ "${BUILD_NCPUS}" -gt 1 ] && [ -z "${MAKEFLAGS:-}" ]; then
  export MAKEFLAGS="-j${BUILD_NCPUS}"
fi

mkdir -p "${TARDIR}" "${TEMP_LIBRARY}" "${SHARED_LIBRARY}" "${STAGEDIR}" "${WORKDIR}"

# Publish a package into the shared library atomically: copy to a staging
# dir, then rename into place. First published copy wins.
publish_pkg() {
  local name="$1"
  local dest="${SHARED_LIBRARY}/${name}"
  local stage="${STAGEDIR}/library-${name}-${STAGE_TAG}"
  if [ -e "${dest}" ]; then
    echo "Skipping ${name}: already in shared library"
    return 0
  fi
  rm -rf "${stage}"
  cp -r "${TEMP_LIBRARY}/${name}" "${stage}"
  # rename(2) refuses to replace a non-empty directory, so losing a race
  # with another publisher fails here instead of overwriting.
  if mv -T "${stage}" "${dest}"; then
    echo "Published ${name}"
  elif [ -d "${dest}" ]; then
    echo "Skipping ${name}: published concurrently by another build"
    rm -rf "${stage}" || true
  else
    echo "Error: failed to publish ${name} to shared library" >&2
    rm -rf "${stage}" || true
    return 1
  fi
}

ls -1 "${TEMP_LIBRARY}" > /tmp/initial_libs.txt

# Install with the container-local library first (new installs land there)
# and the shared library second (dependencies built earlier in the cycle).
cd "${WORKDIR}"
time Rscript -e '
  Sys.setenv(BIOCONDUCTOR_USE_CONTAINER_REPOSITORY = FALSE)
  pkg <- Sys.getenv("PKG")
  tmp <- Sys.getenv("TEMP_LIBRARY")
  .libPaths(c(tmp, Sys.getenv("SHARED_LIBRARY"), .libPaths()))
  options(Ncpus = as.integer(Sys.getenv("BUILD_NCPUS", "1")))
  # P3M has no CRAN binaries for R-devel, so on a devel image every CRAN
  # dependency would compile from source. R-universe builds CRAN binaries
  # for R-devel on Ubuntu; list its repo ahead of CRAN when it has one for
  # this distro, architecture and R version (on equal versions the first
  # repo wins). Same check as bioconductor_docker PR #149.
  # BUILD_RUNIVERSE=0 turns this off.
  osr <- readLines("/etc/os-release")
  codename <- sub("^VERSION_CODENAME=", "", grep("^VERSION_CODENAME=", osr, value = TRUE))
  # Some release images point CRAN at a source-only repository (the AnVIL
  # images use cloud.r-project.org), so every CRAN dependency compiles and
  # needs -dev libraries the image may lack. P3M serves CRAN binaries for
  # each Ubuntu release: use the one for this image'"'"'s codename. P3M picks
  # binaries by the HTTP user agent, so set the one it documents.
  # BUILD_P3M=0 turns this off.
  cran <- getOption("repos")[["CRAN"]]
  if (!grepl("devel", R.version$status) && !grepl("__linux__", cran) &&
      length(codename) == 1L && nzchar(codename) &&
      Sys.getenv("BUILD_P3M", "1") != "0") {
    p3m <- sprintf("https://p3m.dev/cran/__linux__/%s/latest", codename)
    repos <- getOption("repos")
    repos[["CRAN"]] <- p3m
    options(
      repos = repos,
      HTTPUserAgent = sprintf("R/%s R (%s)", getRversion(), paste(getRversion(),
        R.version[["platform"]], R.version[["arch"]], R.version[["os"]]))
    )
    message("Using P3M CRAN binaries: ", p3m, " (image CRAN: ", cran, ")")
  }
  if (grepl("devel", R.version$status) &&
      Sys.getenv("BUILD_RUNIVERSE", "1") != "0") {
    majmin <- paste(R.version$major, sub("\\..*", "", R.version$minor), sep = ".")
    runiverse <- sprintf(
      "https://cran.r-universe.dev/bin/linux/%s-%s/%s",
      codename, Sys.info()[["machine"]], majmin
    )
    found <- tryCatch({
      con <- url(paste0(runiverse, "/src/contrib/PACKAGES.gz"), "rb")
      close(con)
      TRUE
    }, error = function(e) FALSE)
    if (found) {
      message("Using R-universe CRAN binaries: ", runiverse)
      options(repos = c(RUNIVERSE = runiverse, getOption("repos")))
    } else {
      message("No R-universe CRAN binaries at ", runiverse, "; CRAN packages install from source")
    }
  }
  # With a local mirror, every Bioconductor software package (this one and
  # its dependencies) comes from the mirror: pass the package database of
  # the repositories with BioCsoft replaced, so install.packages() never
  # looks at bioconductor.org for software packages. NULL is the default.
  avail <- NULL
  if (nzchar(Sys.getenv("BIOC_MIRROR"))) {
    source("/mnt/.scripts/bioc_repos.R")
    repos <- bioc_repositories()
    message("Bioconductor software sources from ", repos[["BioCsoft"]])
    avail <- available.packages(repos = repos)
  }
  # Strong dependencies only (Depends, Imports, LinkingTo). The source
  # tarball already has its vignettes built, and install runs no tests or
  # examples, so Suggests are not needed to build the binary.
  BiocManager::install(
    pkg, INSTALL_opts = "--build", update = TRUE, quiet = FALSE,
    dependencies = NA, force = TRUE, keep_outputs = TRUE,
    available = avail
  )
  ok <- pkg %in% rownames(installed.packages(lib.loc = tmp))
  q(status = if (ok) 0L else 1L)
' 2>&1

# Publish newly installed packages to the shared library.
cd "${TEMP_LIBRARY}"
ls -1 > /tmp/final_libs.txt
comm -13 /tmp/initial_libs.txt /tmp/final_libs.txt | while read -r pkg; do
  if [ -d "${pkg}" ]; then
    publish_pkg "${pkg}"
  fi
done

# Publish build artifacts: stage, then rename.
cd "${WORKDIR}"
tarballs=(*.tar.gz)
echo "Tarballs detected: ${tarballs[*]:-none}"
for tarball in "${tarballs[@]}"; do
  cp "${tarball}" "${STAGEDIR}/${tarball}.${STAGE_TAG}"
  mv -f "${STAGEDIR}/${tarball}.${STAGE_TAG}" "${TARDIR}/${tarball}"
  rm -f "${tarball}"
done
echo "Build artifacts stored in ${TARDIR}"
