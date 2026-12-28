# notes

Keeps short notes.

## Commands

| Command | Capabilities | Description |
| --- | --- | --- |
| `notes add` | mutating | Add a note |
| `notes docs` | mutating | Write the texts for agents |
| `notes list` | read_only | List the notes |

Every command takes `--help`.

### `notes add`

| Flag | Type | Required | Description |
| --- | --- | --- | --- |
| `--tag` | string, repeatable | no | Words to find it by |
| `--text` | string | yes | Text of the note |

### `notes docs`

| Flag | Type | Required | Description |
| --- | --- | --- | --- |
| `--check` | bool | no | Compare the files instead of writing them |
| `--dir` | string | no, default "." | Directory of the files |

### `notes list`

| Flag | Type | Required | Description |
| --- | --- | --- | --- |
| `--limit` | u16 | no, default 20 | Notes to show at most |
| `--order` | newest\|oldest | no, default newest | Which notes come first |

## Exit codes

| Code | Description |
| --- | --- |
| 0 | Success, or a text that was asked for |
| 1 | A file is out of date |
| 2 | Mistake in the arguments |
