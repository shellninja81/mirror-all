# Changelog

All notable changes are listed here. Versions follow
[Semantic Versioning](https://semver.org/).

## [1.0.0] - unreleased

First public release.

### Added

- `sync`, `mirror` and `all`: one-way mirror of a repository and all of its
  submodules (recursive, including submodules that exist only on other
  branches) from origin to a second GitHub account or organization, verified
  with `git ls-remote`.
- `status`: read-only branch status, local ↔ origin ↔ target.
- `compare` and `push`: move branches between origin and target in both
  directions, submodules first, never forced.
- `remotes check|fix`: recognize and repair origin and target remotes by owner.
- `config`: owner and gh account of each side; the right account is switched
  in for each step and restored at exit.
- `exclude`: permanent submodule excludes.
- `repos`: a list of repositories driven together, with its own owners.
- `unmirror`: delete the target repositories, with safety checks.
- `update`: self-update from the latest release, with SHA256 check.
- `install.sh`: installs into `~/.local/bin` (or `$XDG_BIN_HOME`) with the
  `mall` alias.
- Concise output by default; `-v` for details, `-vv` for commands and git
  output; `MIRROR_ALL_VERBOSITY` for the default level.

### Fixed

- Relative submodule URLs are resolved against the parent's source remote.
  `git submodule sync` resolves them against the remote of the current
  branch's upstream, so a branch tracking the target pointed every
  submodule's `origin` to the target; `sync` now repairs such submodules.
- `push target origin` fetches origin first, so a branch that moved on origin
  after the last `sync` is reported as diverged instead of failing on push,
  and a root branch is never pushed while it points to a submodule commit
  that origin does not have.
