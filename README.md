# opm — the Odin package manager

A lightweight, decentralized, Git-based package manager for [Odin](https://odin-lang.org), written in Odin.

- **Git is the registry.** A package is any Git repository of Odin source. Publishing is `git tag v0.1.0 && git push origin v0.1.0`.
- **No compiler changes.** Dependencies are plain Odin packages exposed through Odin's existing `-collection:` flags.
- **Reproducible.** `odin.lock` records exact commits, content hashes and the resolved graph. Nothing is ever updated implicitly.
- **Fast.** A warm `opm build` costs about 2–3 ms on top of the compiler (measured on macOS/arm64). It spawns no git and makes no network calls, does no resolution and hashes nothing.
- **Offline.** After one sync, builds need neither the network nor git.

```console
$ opm init
$ opm add github.com/laytan/odin-http --name http
$ opm run
```

```odin
import "libs:http"                          // convenient alias (applications)
import "pkg:github.com/laytan/odin-http"     // canonical path (libraries)
```

## Install

opm needs `git` and the [Odin compiler](https://odin-lang.org/docs/install/) on `PATH`.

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

[overrides]                                # root package only
"github.com/zeronsh/rivet" = { version = "v0.4.0" }
# zgx = { path = "../zgx" }                # overrides may also point at a fork or a path

[collections]                              # project-specific collections
app = "src"

[build]
src = "src"                                # default package for build/run/test/check
flags = ["-vet", "-strict-style"]          # always passed to the compiler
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

The dependency key (`zgx`) is the import alias, `libs:zgx`. It must be a valid Odin identifier.

## Imports

Every dependency has a **canonical module path** derived from its git URL: `https://github.com/zeronsh/zgx` → `github.com/zeronsh/zgx`. SSH, `.git` suffixes and credentials are normalised away. The path is the same everywhere in the graph, so portable libraries should import with it:

```odin
import "pkg:github.com/zeronsh/zgx"
```

Applications can use the shorter aliases declared in their own manifest:

```odin
import "libs:zgx"
```

Both forms resolve to the **same real directory**, so Odin treats them as one package and types unify across them. The directory is named after the package's `package` clause. A repository called `zeron-state-protocol` that declares `package zsp` is therefore imported as `zsp` through either path. Odin derives default import names from the resolved directory name.

Aliases come from local packages only: the root, workspace members, and path or linked packages. If two of them use one alias for different modules, that is an explicit error, and so are two dependencies defining the same `[collections]` name differently.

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
| `opm upgrade [version] [--check]` | Update opm itself to the latest (or given) release |

Global options: `-q`, `-v` (shows every git invocation), `-C <dir>`. Environment: `ODIN` (compiler executable), `OPM_CACHE` (cache directory).

## Resolution

opm uses **Minimal Version Selection** (as in Go):

1. Starting from the root package and workspace members, opm reads the requirements of every `(module, version)` it reaches. Each manifest is read straight from git or from the cache, without a checkout.
2. For each module, the selected version is the **highest version anyone requires**, never the newest version that happens to exist. Results are deterministic and change only when a manifest changes.
3. Versions are compatible when they share a major version (`v0.x`, `v1.x`, `v2.x`, …). Requiring `v1.4.0` and `v2.0.0` of one module is an error that names both requirers and suggests an `[overrides]` entry. Two branches, or two different commit pins, of one module are errors in the same way.
4. `[overrides]` in the root replace a module's source or version everywhere in the graph. Overrides in dependencies are ignored.
5. Cycles between modules are reported with the full path, since Odin forbids import cycles.
6. The previous `odin.lock` acts as a floor: a re-resolution never moves a version down, and branch dependencies stay on their locked commit. Only `opm update` moves things forward, and only within a compatible major version.

`odin.lock` stores, for every package, its source, the requested ref, the exact commit, a SHA-256 content hash of the snapshot and the edges of the graph. It also stores `inputs`, a hash of everything that affects resolution. When the manifests change, `opm build` re-resolves automatically (unless `--locked`). When they don't, the lock is trusted as-is.

## Storage

```text
~/.cache/opm/                (OPM_CACHE; %LOCALAPPDATA%\opm\cache on Windows)
├── git/<id>                 bare mirrors used for fetching
├── objects/<sha256>/<pkg>/  immutable, read-only package snapshots
├── index/                   (commit, subdir) → content hash
├── projects/                registered projects (used by `opm gc`)
└── tmp/                     staging; entries are renamed into place atomically

project/
├── odin.toml
├── odin.lock                commit this
├── .opm/                    generated, self-ignoring
│   ├── pkg/github.com/…     → links into the cache (the `pkg` collection)
│   ├── libs/<alias>         → links into the cache (the `libs` collection)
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

Odin names an import after its directory, so clone the checkout into a directory named after its package; `opm link` warns you otherwise.

## Editors and external build systems

```console
$ opm env --ols          # add pkg/libs/… to ols.json for the OLS language server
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
- **Credentials.** URLs are redacted in all output.

## Performance

`opm build` reads `.opm/state`, `stat`s the recorded inputs (`odin.toml`, `odin.lock`, links, member and path manifests) and the linked source directories, then calls `exec` on the compiler. The test suite measures the overhead with `ODIN=/usr/bin/true` and requires it to stay below 10 ms. It is about 2–3 ms on an Apple-silicon Mac, most of which is process startup.

If an input changed, opm falls back to the slow path: it re-checks the lockfile's `inputs` hash and re-resolves only if the dependency declarations actually changed. Merely touching `odin.toml` does not trigger resolution.

## Development

```console
$ ./build.sh
$ odin test tests/unit -define:ODIN_TEST_TRACK_MEMORY=false
$ tests/e2e.sh    # needs git + odin; builds real projects against local git fixtures
$ tests/install_test.sh   # install.sh + `opm upgrade` against a local fake release server
```

Releasing opm: push a `vX.Y.Z` tag. `.github/workflows/release.yml` builds
`opm-{macos,linux}-{amd64,arm64}` and `opm-windows-amd64.exe` with the version stamped in,
then publishes them with a `checksums.txt` as a GitHub release.

`tests/e2e.sh` serves fixture repositories under real-looking `https://git.test/...` URLs using `url.insteadOf`. It covers MVS, monorepos, offline builds, shared caches, lockfile reproducibility on a fresh cache, branch pinning, updates, conflicts, cycles, path-traversal attempts, links, tamper detection, vendoring, workspaces, gc and concurrent installs.

## Limitations (for now)

- Git submodules inside dependencies are skipped, with a warning.
- One major version of a module per build (Go would use `/v2` import paths for a second one).
- Nested module paths (depending on both `a/b` and `a/b/c`) are rejected.
- The `opm` CLI shells out to `git`; there is no built-in git implementation yet.
