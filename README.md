# opm — the Odin package manager

A lightweight, decentralized, Git-based package manager for [Odin](https://odin-lang.org), written in Odin.

- **Git is the registry.** A package is any Git repository of Odin source. Publishing is `git tag v0.1.0 && git push origin v0.1.0`.
- **No compiler changes.** Dependencies are plain Odin packages exposed through Odin's existing `-collection:` flags.
- **Reproducible.** `odin.lock` records exact commits, content hashes and the resolved graph. Nothing is ever updated implicitly.
- **Fast.** A warm `opm build` costs about 2–3 ms on top of the compiler (measured on macOS/arm64). It spawns no git and makes no network calls, does no resolution and hashes nothing.
- **Offline.** After one sync, builds need neither the network nor git.
- **Pinned compilers.** A project can pin its Odin compiler, official or a patched fork, and `opm build` installs and uses it. Nobody has to install the right Odin by hand.

```console
$ opm init
$ opm add github.com/laytan/odin-http --name http
$ opm run
```

```odin
import "lib:http"                           // short name (applications)
import "pkg:github.com/laytan/odin-http"     // canonical path (libraries)
```

## Install

opm needs `git` and `curl` on `PATH`. It also needs the [Odin compiler](https://odin-lang.org/docs/install/), unless the project pins one with [`[toolchain]`](#toolchains), in which case opm installs it.

**macOS / Linux**

```sh
curl -fsSL https://raw.githubusercontent.com/zeronsh/opm/main/install.sh | sh
```

Installs to `~/.local/bin/opm` (override with `OPM_INSTALL_DIR=/usr/local/bin`; pin a
release with `OPM_VERSION=v0.1.0`).

**Windows** (PowerShell)

```powershell
irm https://raw.githubusercontent.com/zeronsh/opm/main/install.ps1 | iex
```

Installs to `%LOCALAPPDATA%\opm\bin\opm.exe` and adds it to your user `PATH`.

**Updating**

```console
$ opm upgrade --check     # is there a newer release?
$ opm upgrade             # replace opm with the latest release
$ opm upgrade v0.1.0      # install a specific release
```

Both the installers and `opm upgrade` download prebuilt binaries from
[GitHub releases](https://github.com/zeronsh/opm/releases) and verify them against the
release's `checksums.txt` (sha256) before running or installing anything. Re-running the
installer also updates.

**From source**

```console
$ git clone https://github.com/zeronsh/opm && cd opm
$ ./build.sh            # or build.bat on Windows
$ cp opm ~/.local/bin/  # anywhere on PATH
```

## The manifest: `odin.toml`

```toml
[package]
name = "zeron"
version = "0.1.0"
module = "github.com/zeronsh/zeron"   # optional: canonical path of this package

[dependencies]
zgx   = { git = "https://github.com/zeronsh/zgx", version = "v0.3.0" }
zsp   = { git = "https://github.com/zeronsh/zeron-state-protocol", branch = "main" }
rivet = { git = "https://github.com/zeronsh/rivet", rev = "a1b2c3d" }
geom  = { git = "https://github.com/zeronsh/mono", subdir = "libs/geom", version = "v1.0.0" }
local = { path = "../local-lib" }
short = "github.com/zeronsh/zgx@v0.3.0"   # string shorthand
odinlibs = { git = "https://github.com/acme/odinlibs", version = "v1.1.0" }   # has [exports], see Imports

[exports]                                  # optional: packages this repository offers under lib:
async = "./async"
http  = "./http"

[overrides]                                # root package only
"github.com/zeronsh/rivet" = { version = "v0.4.0" }
# zgx = { path = "../zgx" }                # overrides may also point at a fork or a path

[collections]                              # project-specific collections
app = "src"

[build]
src = "src"                                # default package for build/run/test/check
flags = ["-vet", "-strict-style"]          # always passed to the compiler

[toolchain]                                # optional: pin the compiler (see Toolchains)
version = "dev-2026-12"
```

| Dependency key | Meaning |
|---|---|
| `git` | Any URL git understands: `https://`, `ssh://`, `git@host:owner/repo`, `file://`. `host/owner/repo` implies `https://`. |
| `version` | A semantic version tag (`v1.2.3` or `1.2.3`). It is a **minimum**; see *Resolution*. |
| `branch` | Tracks a branch. The lockfile pins the commit until `opm update`. |
| `rev` | An exact commit (≥ 7 hex digits). |
| `tag` | An arbitrary (non-semver) tag, treated as an exact pin. |
| *(none)* | The remote's default branch, pinned in the lockfile. |
| `subdir` | The package lives in a monorepo subdirectory. Version tags may be prefixed Go-style (`libs/geom/v1.0.0`) or plain. |
| `path` | A local directory. Allowed only in local packages. A remote manifest may combine `path` with `git` + `version`, and remote consumers then use the git source. |
| `module` | Override the canonical module path. By default it is derived from the URL plus `subdir`. |
| `packages` | For a dependency with `[exports]`: which exported packages to import, as a list (`["http", "nbio"]`) or a renaming table (`{ web = "http" }`). Default: all of them. |

For a dependency without `[exports]`, the key (`zgx`) is its import name, `lib:zgx`. It must be a valid Odin identifier.

## Imports

Every dependency has a **canonical module path** derived from its git URL: `https://github.com/zeronsh/zgx` → `github.com/zeronsh/zgx`. SSH, `.git` suffixes and credentials are normalised away. The path is the same everywhere in the graph, so portable libraries should import with it:

```odin
import "pkg:github.com/zeronsh/zgx"
import "pkg:github.com/acme/odinlibs/http"   // a package inside a repository
```

Applications use short names from the `lib:` collection:

```odin
import "lib:zgx"
import "lib:http"
import "lib:websocket"
```

Both forms resolve to one directory, so Odin treats them as one package and types unify across them. (`libs:` is still accepted as an older spelling of `lib:`.)

### Packages within a repository: `[exports]`

A repository can hold several packages and offer each one under its own name, so consumers never see the repository's name:

```toml
# odinlibs/odin.toml
[exports]
async     = "./async"
http      = "./http"
websocket = "./websocket"
nbio      = "./nbio"
```

`opm add github.com/acme/odinlibs` then gives you `lib:async`, `lib:http`, `lib:websocket` and `lib:nbio`. opm fetches and stores the repository once, however many of its packages you import. To take only some of them, or rename one, use `packages`:

```toml
odinlibs = { git = "https://github.com/acme/odinlibs", version = "v1.1.0", packages = ["http", "websocket"] }
odinlibs = { git = "https://github.com/acme/odinlibs", version = "v1.1.0", packages = { web = "http" } }
```

The generated layout is:

```text
.opm/
├── pkg/github.com/acme/odinlibs → cache snapshot (one per commit)
└── lib/
    ├── http      → …/odinlibs/http
    ├── websocket → …/odinlibs/websocket
    ├── nbio      → …/odinlibs/nbio
    └── internal  → …/odinlibs/internal   (implicit, see below)
```

**Relative imports inside a repository keep working.** Odin resolves `import "../nbio"` from the path it reached the package by, so from `.opm/lib/http` it means `.opm/lib/nbio`, not the repository's `nbio` directory. opm reads the imports of every exported package and also links into `lib/` each sibling directory they reach this way, such as an unexported `internal/`. This is checked on macOS, Linux and Windows (symlinks and junctions).

**Name collisions are errors, never silent.** If two dependencies want the same `lib:` name, opm stops and suggests a rename (`packages = { other_http = "http" }`). The same applies when a library's relative import needs a name that your project already uses for something else, because the build would otherwise compile the wrong code.

**Guidance for library authors:** inside your repository, use relative imports between packages. For other repositories, use canonical `pkg:` imports. `lib:` names belong to the application. A relative import that climbs out of `lib/`, such as `../../util` from an export at `net/http`, cannot work through `lib:`; opm warns and suggests the `pkg:` path.

`lib:` names come from local packages only: the root, workspace members, and path or linked packages. Libraries' own dependencies are reachable through `pkg:`.

## Commands

| Command | |
|---|---|
| `opm init [dir] [--lib]` | Create `odin.toml` (and `src/main.odin`) |
| `opm add <spec> [--name a] [--branch b \| --rev r \| --tag t] [--subdir d]` | Add a git dependency. `spec` is `host/owner/repo[/subdir][@ref]` or a URL. With no ref, the newest stable tag is chosen (or the default branch if the repo has no tags). |
| `opm add --path <dir>` | Add a local dependency |
| `opm remove <name>…` | Remove dependencies |
| `opm update [name…]` | Move to the newest compatible versions / branch heads and rewrite `odin.lock` |
| `opm sync [--locked] [--offline]` | Make `odin.lock` match the manifests and install everything. `--locked` fails instead of changing the lock (use it in CI). |
| `opm tree` / `opm why <name>` | Inspect the graph |
| `opm build\|run\|test\|check [pkg] [odin args…]` | Run the compiler with dependency collections. Arguments are forwarded unchanged; `--locked`/`--offline` are recognised before `--`. |
| `opm link <name> <dir>` / `opm unlink <name>` | Use a local checkout instead of the locked source |
| `opm env [--flags\|--json\|--ols]` | Collection mappings for editors and other build systems. `--ols` merges them into `ols.json`. |
| `opm vendor [--remove]` | Copy locked sources into `opm_vendor/` (commit it for hermetic builds) |
| `opm verify [--git]` | Re-hash cached sources against `odin.lock`. `--git` also re-derives every hash from its commit. |
| `opm gc [--dry-run] [--now] [--git]` | Delete cache objects no registered project uses |
| `opm toolchain use <version\|repo@tag>` | Pin the compiler in `odin.toml` and install it: `dev-2026-12`, `latest`, `github.com/you/odin@tag` |
| `opm toolchain install [version]` / `which` / `list` / `remove <version>` | Manage installed compilers |
| `opm toolchain trust\|untrust <repo>` | Allow a non-official compiler source on this machine |
| `opm update --toolchain` | Re-resolve the pinned compiler release (moves `version = "latest"` forward) |
| `opm upgrade [version] [--check]` | Update opm itself to the latest (or given) release |

Global options: `-q`, `-v` (shows every git invocation), `-C <dir>`. Environment: `ODIN` (compiler executable; overrides a pinned toolchain), `OPM_CACHE` (cache directory), `GITHUB_TOKEN` (raises the GitHub API rate limit when resolving toolchains).

## Resolution

opm uses **Minimal Version Selection** (as in Go):

1. Starting from the root package and workspace members, opm reads the requirements of every `(module, version)` it reaches. Each manifest is read straight from git or from the cache, without a checkout.
2. For each module, the selected version is the **highest version anyone requires**, never the newest version that happens to exist. Results are deterministic and change only when a manifest changes.
3. Versions are compatible when they share a major version (`v0.x`, `v1.x`, `v2.x`, …). Requiring `v1.4.0` and `v2.0.0` of one module is an error that names both requirers and suggests an `[overrides]` entry. Two branches, or two different commit pins, of one module are errors in the same way.
4. `[overrides]` in the root replace a module's source or version everywhere in the graph. Overrides in dependencies are ignored.
5. Cycles between modules are reported with the full path, since Odin forbids import cycles.
6. The previous `odin.lock` acts as a floor: a re-resolution never moves a version down, and branch dependencies stay on their locked commit. Only `opm update` moves things forward, and only within a compatible major version.

`odin.lock` stores, for every package, its source, the requested ref, the exact commit, a SHA-256 content hash of the snapshot and the edges of the graph. It also stores `inputs`, a hash of everything that affects resolution. When the manifests change, `opm build` re-resolves automatically (unless `--locked`). When they don't, the lock is trusted as-is.

## Toolchains

A project can pin the compiler it builds with. `opm build` then installs it if it is missing, so a fresh clone needs only `opm`, `git` and `curl` (plus the system linker Odin uses).

```toml
[toolchain]
version = "dev-2026-12"            # an official odin-lang/Odin release
```

```toml
[toolchain]
git = "github.com/zeronsh/odin"    # a fork with patches
tag = "zsp-v0.1.0"                 # one of its GitHub releases
```

```console
$ opm toolchain use dev-2026-12                       # official release
$ opm toolchain use latest                            # newest official release, pinned by tag
$ opm toolchain use github.com/zeronsh/odin@zsp-v0.1.0
$ opm toolchain which                                 # the compiler this project uses
```

- **Lockfile.** `odin.lock` gains a `[toolchain]` section with the release tag, its commit, and the URL and SHA-256 of the compiler archive for *every* platform the release ships. A teammate on another OS gets an equally pinned artifact. Checksums come from GitHub's published asset digests. If a release has none, the first download is pinned and a warning says so.
- **Installation.** The whole distribution (`odin`, `base/`, `core/`, `vendor/` and the bundled LLVM) is downloaded once per machine, verified, extracted and renamed atomically into `~/.cache/opm/toolchains/<sha256>/`. Projects share it, and its files are read-only. Builds run that `odin` with `ODIN_ROOT` pointing at it, so they never mix with a system install.
- **Nothing implicit.** A missing pinned toolchain is installed, but never upgraded. `opm update --toolchain` re-resolves the release; with `version = "latest"` this moves to the newest release. `opm sync --locked` refuses any toolchain change, and `--offline` works once it is installed.
- **Warm builds are unchanged.** The compiler path is part of `.opm/state`, so warm builds still make no network or git calls and add about 2 ms.
- **Editors.** `opm env` prints `ODIN`/`ODIN_ROOT`, and `opm env --ols` sets `odin_command` in `ols.json`.
- **Garbage collection.** `opm gc` deletes toolchains that no registered project uses. `opm toolchain remove <version>` deletes one explicitly.

### Publishing a patched compiler

A fork needs GitHub releases whose assets follow Odin's naming, `odin-<os>-<arch>-<anything>.tar.gz` (`.zip` on Windows). Each archive holds the distribution, with `odin` and `core/` at its root or inside a single top-level directory. `os` is `linux`, `macos` or `windows` (also `ubuntu`, `darwin`); `arch` is `amd64` or `arm64` (also `x86_64`, `aarch64`).

[`contrib/odin-fork-release.yml`](contrib/odin-fork-release.yml) produces exactly that. Copy it into your fork's `.github/workflows/` and push a tag. It builds Linux amd64/arm64, macOS arm64 and Windows amd64 with the same steps as upstream's nightly workflow, then publishes the release. (It is adapted from upstream's workflow; opm's own CI does not run it.)

### Trust

Only the **root** project's `[toolchain]` counts. Dependencies, including path dependencies and workspace members, can never select a compiler. Official `odin-lang/Odin` releases are trusted. Any other source must be trusted once per machine, because otherwise cloning a repository and running `opm build` would download and run a binary of the repository's choosing:

```console
$ opm toolchain trust github.com/zeronsh/odin     # `opm toolchain use` does this for you
$ export OPM_TRUSTED_TOOLCHAINS=github.com/zeronsh/odin   # CI / containers
```

Artifact URLs must be release downloads of the declared repository, and every archive is checked against its locked SHA-256 before it is unpacked. Extraction is done by opm itself (no `tar`/`unzip`) and rejects absolute paths, `..`, device files, links that escape the tree, and writes through links.

### Containers

```dockerfile
FROM debian:trixie-slim AS build
RUN apt-get update && apt-get install -y ca-certificates curl git clang
RUN curl -fsSL https://raw.githubusercontent.com/zeronsh/opm/main/install.sh | OPM_INSTALL_DIR=/usr/local/bin sh
ENV OPM_TRUSTED_TOOLCHAINS=github.com/zeronsh/odin   # only for a non-official [toolchain]
WORKDIR /src
COPY . .
RUN opm build --locked -out:/out/app
```

## Storage

```text
~/.cache/opm/                (OPM_CACHE; %LOCALAPPDATA%\opm\cache on Windows)
├── git/<id>                 bare mirrors used for fetching
├── objects/<sha256>/<pkg>/  immutable, read-only package snapshots
├── index/                   (commit, subdir) → content hash
├── toolchains/<sha256>/dist/ installed compilers (read-only)
├── projects/                registered projects (used by `opm gc`)
└── tmp/                     staging; entries are renamed into place atomically

project/
├── odin.toml
├── odin.lock                commit this
├── .opm/                    generated, self-ignoring
│   ├── pkg/github.com/…     → links into the cache (the `pkg` collection)
│   ├── lib/<name>           → links into the cache (the `lib` collection; `libs` too)
│   ├── links.toml           local `opm link` overrides (never committed)
│   └── state                warm-build fingerprint + compiler flags
└── src/
```

- **Content-addressed.** A snapshot's name is the hash of its contents, so every project on the machine shares one copy.
- **Platform-independent snapshots.** They are extracted from raw git blobs (`git ls-tree` + `git cat-file --batch`), never checked out. `core.autocrlf`, `.gitattributes` filters, LFS and hooks therefore can't change them, and a snapshot hashes identically on every OS.
- **Atomic installs.** Snapshots are staged under `tmp/` and moved into place with a rename. Concurrent `opm` processes cannot observe or produce a partial object, and git fetches are serialised per repository with an OS file lock.
- **Concurrent downloads.** Repositories are fetched in parallel, and only once per invocation.
- **Linked, not copied.** Projects link into the cache (symlinks on macOS/Linux; symlinks or directory junctions on Windows).

## Workspaces

```toml
# odin.toml at the repository root
[workspace]
members = ["libs/*", "apps/cli"]
```

- All members share one resolution, one `odin.lock` and one `.opm/` at the workspace root.
- When any package in the graph requires a module that is a workspace member (matched by the member's `module`), the local member is used. Interconnected libraries can be developed together without publishing or pushing anything.
- New members under a glob are discovered automatically.
- `opm build` works from any member directory and builds that member's `[build] src`.

## Local development across repositories

```console
$ opm link zgx ../zgx     # build against your checkout
$ opm unlink zgx          # back to the locked version
```

- Links live in `.opm/links.toml` and never change `odin.lock`.
- Edits in the linked checkout are visible immediately.
- If the linked package's own `odin.toml` changes, opm re-resolves on the next build.

Odin releases before dev-2026-12 name an import after its directory, so for them clone the checkout into a directory named after its package.

## Editors and external build systems

```console
$ opm env --ols          # add pkg/lib/… to ols.json for the OLS language server
$ opm env --flags        # -collection:pkg=… lines, e.g. odin build . $(opm env --flags)
$ opm env --json         # machine-readable mappings
```

## Publishing

A package is a git repository containing Odin source, optionally with an `odin.toml` declaring its own dependencies. To release a version:

```console
$ git tag v0.1.0
$ git push origin v0.1.0
```

For a package in a monorepo subdirectory, tag `path/to/pkg/v0.1.0`.

Private repositories work through your existing git setup: SSH keys, `ssh-agent`, credential helpers and `url.insteadOf`. opm disables interactive prompts because fetches run in parallel. If `git ls-remote <url>` works without prompting, opm works too. Never put tokens in `odin.toml` URLs. opm warns if you do, and strips them from `odin.lock`.

## Security model

- **No code execution.** opm never runs dependency-provided scripts or hooks. Git runs with `core.hooksPath` disabled, and snapshots are read as raw blobs, so no filters run.
- **Integrity.** Every installed snapshot is checked against the lockfile's content hash, so a moved tag, force-pushed commit or tampered cache is a hard error. Cache files are read-only, which stops "go to definition" edits from silently changing a shared dependency. `opm verify` re-hashes everything, and `verify --git` re-derives each hash from its commit.
- **Path safety.** Manifest `subdir`, `path` and `[collections]` values, module paths, lockfile entries and git tree entries are validated: no `..`, no absolute paths, no drive letters, no Windows device names in module paths, no case-colliding files. Symlinks inside packages are materialised as plain files. Cleanup never follows symlinks or junctions.
- **Strict remote manifests.** Remote packages cannot declare path dependencies or overrides.
- **Credentials.** URLs are redacted in all output. `GITHUB_TOKEN` is passed to curl through a private header file, never on a command line, and only to `api.github.com`.
- **Generated state is authenticated.** `.opm/state` decides which compiler the warm path runs, so it must carry a per-user secret key stored in the cache (`state-key`, mode 0600). A state file committed to a repository is ignored, and a pinned compiler must live in the cache's toolchain store.
- **Compilers.** Only the root project picks a compiler, non-official sources need explicit trust, and archives are checksum-verified and safely extracted (see *Toolchains*).

## Performance

`opm build` reads `.opm/state`, `stat`s the recorded inputs (`odin.toml`, `odin.lock`, links, member and path manifests), the linked source directories and the pinned compiler, then calls `exec` on the compiler. The test suite measures the overhead with `ODIN=/usr/bin/true` and requires it to stay below 10 ms. It is about 2–3 ms on an Apple-silicon Mac, most of which is process startup.

If an input changed, opm falls back to the slow path: it re-checks the lockfile's `inputs` hash and re-resolves only if the dependency declarations actually changed. Merely touching `odin.toml` does not trigger resolution.

## Development

```console
$ ./build.sh
$ odin test tests/unit -define:ODIN_TEST_TRACK_MEMORY=false
$ tests/e2e.sh    # needs git + odin; builds real projects against local git fixtures
$ tests/install_test.sh   # install.sh + `opm upgrade` against a local fake release server
$ tests/toolchain_test.sh # toolchains against a fake GitHub API (incl. malicious archives)
```

Releasing opm: push a `vX.Y.Z` tag. `.github/workflows/release.yml` builds
`opm-{macos,linux}-{amd64,arm64}` and `opm-windows-amd64.exe` with the version stamped in,
then publishes them with a `checksums.txt` as a GitHub release.

`tests/e2e.sh` serves fixture repositories under real-looking `https://git.test/...` URLs using `url.insteadOf`. It covers MVS, monorepos, offline builds, shared caches, lockfile reproducibility on a fresh cache, branch pinning, updates, conflicts, cycles, path-traversal attempts, links, tamper detection, `[exports]` and `lib:` collisions, vendoring, workspaces, gc and concurrent installs.

## Limitations (for now)

- Git submodules inside dependencies are skipped, with a warning.
- One major version of a module per build (Go would use `/v2` import paths for a second one).
- Nested module paths (depending on both `a/b` and `a/b/c`) are rejected.
- A relative import that climbs out of `lib/` (`../../x` from a nested export) cannot be resolved through `lib:`. Use `pkg:` for it.
- The `opm` CLI shells out to `git`; there is no built-in git implementation yet.
- Toolchains come from GitHub releases only. Building a compiler fork from source, and letting libraries declare which compiler versions they support, are not implemented yet.
- There is no official macOS/Intel Odin build, so `[toolchain]` with official releases does not work there (use `ODIN=...`).
