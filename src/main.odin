package opm

import "core:fmt"
import "core:os"

// Release builds pass -define:OPM_VERSION=vX.Y.Z (see .github/workflows/release.yml).
VERSION :: #config(OPM_VERSION, "dev")

USAGE :: `opm — the Odin package manager

Usage: opm <command> [options]

Project
  init [dir] [--lib]          Create odin.toml (and src/main.odin) in a directory
  add <spec> [options]        Add a dependency, e.g. github.com/zeronsh/zgx@v0.3.0
        --name <alias>          import name (lib:<alias>); default: repo name.
                                A repository with [exports] adds lib:<export> for each package
        --branch <b> | --rev <sha> | --tag <t>
        --subdir <dir>          package lives in a monorepo subdirectory
        --path <dir>            local path dependency
  remove <name>...            Remove dependencies
  update [name...]            Move dependencies to their newest compatible versions
        --toolchain             re-resolve the pinned compiler release instead
  sync [--locked] [--offline] Resolve, lock and install dependencies
  tree                        Show the dependency graph
  why <name>                  Show why a package is in the graph

Build (compiler arguments are forwarded to odin unchanged)
  build [pkg] [args...]       odin build with dependency collections
  run   [pkg] [args...]       odin run
  test  [pkg] [args...]       odin test
  check [pkg] [args...]       odin check

Compiler
  toolchain use <version>     Pin the compiler: dev-2026-12, latest, github.com/you/odin@tag
  toolchain install|which|list|remove|trust
                              Manage installed compilers (opm toolchain help)

Local development
  link <name> <dir>           Use a local checkout instead of the locked source
  unlink <name> | --all       Remove a link
  link                        List links

Tooling
  env [--flags|--json|--ols]  Print collection mappings (or update ols.json)
  vendor [--remove]           Copy locked sources into opm_vendor/
  verify [--git]              Verify cached sources against odin.lock
  gc [--dry-run] [--git]      Delete cache entries no project uses
  upgrade [version] [--check] Update opm itself to the latest (or given) release

Global options
  -q, --quiet    -v, --verbose    -C <dir>    --version

Environment
  ODIN        compiler executable (default: the pinned toolchain, else odin)
  OPM_CACHE   cache directory (default: ~/.cache/opm)

Install / update: https://github.com/zeronsh/opm#install
`

main :: proc() {
	args := os.args[1:]
	// Global options precede the command.
	for len(args) > 0 {
		switch args[0] {
		case "-q", "--quiet":
			g_quiet = true
		case "-v", "--verbose":
			g_verbose = true
		case "-C":
			if len(args) < 2 {
				fmt.eprintln("error: -C needs a directory")
				os.exit(2)
			}
			if err := os.set_working_directory(args[1]); err != nil {
				fmt.eprintfln("error: cannot change directory to %s: %v", args[1], err)
				os.exit(2)
			}
			args = args[1:]
		case:
			break
		}
		if args[0] != "-q" && args[0] != "--quiet" && args[0] != "-v" && args[0] != "--verbose" && args[0] != "-C" do break
		args = args[1:]
	}
	if len(args) == 0 {
		fmt.print(USAGE)
		os.exit(0)
	}
	cmd, rest := args[0], args[1:]

	// Hot path: keep startup work for build commands to a minimum.
	switch cmd {
	case "build", "run", "test", "check":
		init_output()
		os.exit(cmd_compile(cmd, rest))
	}

	init_output()
	code := 0
	switch cmd {
	case "init":
		code = cmd_init(rest)
	case "add":
		code = cmd_add(rest)
	case "remove", "rm":
		code = cmd_remove(rest)
	case "update", "up":
		code = cmd_update(rest)
	case "sync", "install", "i":
		code = cmd_sync(rest)
	case "tree":
		code = cmd_tree(rest)
	case "why":
		code = cmd_why(rest)
	case "link":
		code = cmd_link(rest)
	case "unlink":
		code = cmd_unlink(rest)
	case "env":
		code = cmd_env(rest)
	case "vendor":
		code = cmd_vendor(rest)
	case "verify":
		code = cmd_verify(rest)
	case "gc":
		code = cmd_gc(rest)
	case "help", "-h", "--help":
		fmt.print(USAGE)
	case "version", "--version", "-V":
		fmt.printf("opm %s\n", VERSION)
	case "toolchain", "tc":
		code = cmd_toolchain(rest)
	case "upgrade", "self-update":
		code = cmd_upgrade(rest)
	case:
		errorf("unknown command %q", cmd)
		fmt.eprintln("run `opm help` for usage")
		code = 2
	}
	os.exit(code)
}
