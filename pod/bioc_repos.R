# bioc_repos.R - sourced by deps_json.R and build_pkg.sh.
#
# bioc_repositories() returns BiocManager::repositories(), with BioCsoft
# replaced by the local Bioconductor mirror that bioc-build mounts read-only
# at $BIOC_MIRROR (a mirror-sync site root from bioc-mirror-index). Without
# BIOC_MIRROR it returns BiocManager::repositories() unchanged.
#
# getOption("repos") can't replace a Bioconductor repository (BiocManager
# puts its own first), so build_pkg.sh passes available.packages() of these
# repositories to BiocManager::install(available = ...), which hands it on
# to install.packages() and update.packages().
bioc_repositories <- function() {
    repos <- BiocManager::repositories()
    mirror <- Sys.getenv("BIOC_MIRROR")
    if (!nzchar(mirror))
        return(repos)
    version <- as.character(BiocManager::version())
    soft <- file.path(mirror, "packages", version, "bioc")
    if (!file.exists(file.path(soft, "src", "contrib", "PACKAGES")))
        stop("the mirror has no ", file.path(soft, "src", "contrib", "PACKAGES"),
             "; run mirror-sync for Bioconductor ", version, call. = FALSE)
    repos[["BioCsoft"]] <- paste0("file://", soft)
    repos
}
