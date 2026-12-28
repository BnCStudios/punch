# notes

An example of texts for agents that cannot go out of date. The commands are types
in [`main.zig`](main.zig), and [`AGENTS.md`](AGENTS.md) and
[`llms.txt`](llms.txt) are written from them.

    notes docs
    notes docs --check

The first command writes both files. With `--check` it compares them instead, and
also looks for commands and flags in this README that do not exist, such as a
`notes add --text "Buy milk" --tag home` whose flags were renamed.
