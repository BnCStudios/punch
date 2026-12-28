# punch

A Zig library that derives command lines, JSON, HTTP routes, MCP schemas, and docs
from types at compile time. This file only points to where things are.

## Commands

Needs Zig 0.17.1 or newer.

- `zig build audit-map` - modules and their imports, build steps, and entrypoints.
  Start here
- `zig fmt --check build.zig build.zig.zon src examples tools` - formatting, as in CI
- `zig build test -j2 --summary all` - unit tests and the quickstart
- `zig build chaos` - only the seeded random tests of registry and projection
- `zig build audit -j2 --summary all` - everything that must pass before a push
- `zig build audit-boundaries` - required files are there, and private ones are not
- `zig build docs` - write the texts of `examples/agent_docs`, which are never
  edited by hand

## Where to look

- What it does, with examples: [README.md](README.md)
- Public modules: [src/root.zig](src/root.zig)
- Every feature in use: [examples/quickstart.zig](examples/quickstart.zig)
- What a registry and its texts promise: `assertInvariants` in
  [src/registry.zig](src/registry.zig) and [src/projection.zig](src/projection.zig)
- Random tests, and how to run one seed: [src/chaos.zig](src/chaos.zig)
- Build steps: [build.zig](build.zig), and the tool behind `audit-map`:
  [tools/audit.zig](tools/audit.zig)
- CI: [.github/workflows/ci.yml](.github/workflows/ci.yml)
- Checks before a commit and a push: [.githooks](.githooks)
- Vulnerabilities: [SECURITY.md](SECURITY.md)
