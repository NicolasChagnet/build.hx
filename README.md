# build.hx

> [!NOTE]
> This plugin was generated using an LLM.

build.hx adds a command picker to Helix. It lists commands from the current
project, runs the selected command, and shows the result. Long-running commands
such as development servers can run in the background with live output.

The picker includes commands for common build tools, so a `cargo`, `just`, `make`,
`npm`, or `dune` project has useful commands without configuration. A project can
also declare its own commands, and `init.scm` can register commands that apply
everywhere.

## Requirements

- A Helix build with Steel plugin support, such as the
  [`steel-event-system`](https://github.com/mattwparas/helix/tree/steel-event-system)
  branch.
- A POSIX-compatible shell as Helix's configured shell. The plugin wraps
  commands with `{ ...; } 2>&1` to capture both output streams.
- `/bin/sh`, `pgrep`, and `kill` for background commands. Background commands
  always use `/bin/sh`, regardless of Helix's configured shell.

## Installation

Clone this repositor, then require it
from `~/.config/helix/init.scm`:

```scheme
(require "/path/to/build.hx/main.scm")
```

Restart Helix. `:build-picker`, `:build-processes`, and `:build-run` are now
available as commands.

To bind the picker to a key, add this to `~/.config/helix/config.toml`:

```toml
[keys.normal]
";" = ":build-picker"
```

## Usage

Run `:build-picker` or press the binding.

- Type to filter by label or command.
- Use `Up` and `Down` (or `Ctrl-p` and `Ctrl-n`) to move.
- Use `PageUp` and `PageDown` to move by eight rows.
- Press `Enter` to run the selected command.
- Press `Esc` or `Ctrl-c` to close the picker.
- Press `Ctrl-b` to run the selected command in the background.
- Press `Ctrl-t` to open the background process list.

Foreground commands run asynchronously. When one finishes, Helix shows a popup
with combined stdout and stderr, followed by an `[exit N]` line. The popup is
the same one used by `:run-shell-command`, so `Esc` closes it. Output appears
only after the command finishes, it does not stream.

`:build-run` prompts for a shell command and uses the same output handling. It
accepts commands that are not in the picker.

## Background commands

Some commands are marked as background commands and start in the background
when selected. This applies to `package.json` scripts named `dev`, `start`,
`serve`, `watch`, or `preview`, and to Make targets or just recipes with those
names. `Ctrl-b` starts any selected command in the background. `Ctrl-t` from
the command picker opens the background process list.

A background command opens a live output view:

- `x` stops the process.
- `Esc` closes the view and leaves the process running.
- `Up`, `Down`, `PageUp`, and `PageDown` scroll the output.
- `Home` and `End` jump to the oldest and newest output.

Use `:build-processes` to list background processes. The list shows whether each
process is running, stopped, or killed.

- `Enter` opens the output view.
- `Ctrl-k` stops the selected process.
- `Ctrl-d` removes a stopped process and its log files.
- `Esc` closes the list.
- Type to filter by label, command, or status.

Stopping a process sends `TERM` to the process tree, waits one second, then
sends `KILL` to any process that remains. This uses `pgrep` to find child
processes. Quitting Helix stops every running background process the same way.
Closing one of several views leaves the processes running.

The process list refreshes when it opens. A running process that exits while
the list is open keeps its old status until the list is reopened.

Background output is written to `/tmp/build-hx-*.log`. A stopped process keeps
its log until `Ctrl-d` removes it. The view does not emulate a terminal, so
colors and progress displays may be missing or malformed.

## Custom commands

Register commands in `init.scm` after requiring the plugin:

```scheme
(require "plugins/build.hx/main.scm")

(build-add-command! "Deploy staging" "just deploy staging")
(build-add-command! "Check" "cargo check --all-targets")
(build-add-command! "Dev server" "npm run dev" #true)
```

The optional third argument marks a command as a background command.

Project-specific commands can live in a `.build-commands` file in the working
directory. The file is read each time the picker opens. Lines are comments
(`#`), commands, or `label = command` pairs. The spaces around `=` matter, so a
command such as `FOO=1 make` stays a plain command. A trailing `&` marks the
command as a background command.

```text
# .build-commands
Serve = ./scripts/serve.sh --port 8000 &
Lint staged = git diff --name-only --cached | xargs ruff check
make clean
```

Commands added with `build-add-command!` come first, followed by
`.build-commands` commands and then detected commands. Duplicate shell commands
are shown once.

## Detected build files

Discovery reads files in Helix's working directory. It does not walk up to
parent directories.

| File | Commands |
| --- | --- |
| `Cargo.toml` | `cargo build`, `test`, `run`, `clippy`, `fmt`, `doc` |
| `Makefile`, `GNUmakefile` | `make` and parsed targets |
| `justfile`, `Justfile` | `just` and parsed public recipes |
| `package.json` | Each script, run with npm, pnpm, yarn, or bun based on the lockfile |
| `dune-project` | `dune build`, `dune runtest`, `dune fmt` |
| `uv.lock` or `pyproject.toml` | `uv sync`, `uv run pytest`, or `pytest` |
| `go.mod` | `go build`, `go test`, `go vet` |
| `CMakeLists.txt` | `cmake` configure, build, and `ctest` |
| `meson.build` | `meson` setup, compile, and test |
| `build.zig` | `zig build` and `zig build test` |
| `build.gradle`, `build.gradle.kts`, `gradlew` | Gradle build and test |
| `pom.xml` | `mvn package` and `mvn test` |
| `Package.swift` | `swift build` and `swift test` |
| `mix.exs` | `mix compile` and `mix test` |
| `stack.yaml` or `*.cabal` | Stack or Cabal build and test |
| `Rakefile`, `Gemfile` | `rake`, `bundle install`, `bundle exec rake` |
| `flake.nix` | `nix build` and `nix flake check` |
| `composer.json` | `composer install` |

Ruff commands are added only when `pyproject.toml` mentions `ruff`.

Scripts and targets named `dev`, `start`, `serve`, `watch`, or `preview` are
marked as background commands.

## Limitations

- Commands run with Helix's working directory, not the focused file's
  directory.
- Commands receive no stdin, so interactive tools such as `npm init` do not
  work.
- Background commands are managed by the editor, not a service manager. They
  are not intended to outlive the Helix session.
- The exit status is printed in the popup rather than reported as a Helix
  error.
- Discovery parses build files directly. Make targets and just recipes with
  computed names or nonstandard syntax may be missed.
