# CLAUDE.md

@AGENTS.md

Short version for Claude Code:

- To change how Marvin behaves on this Mac, use the `marvin` command
  (`marvin status --json`, `marvin describe --json`, `marvin set ...`,
  `marvin grid ...`) or edit the file `marvin config path` prints. Read state
  first, change only what was asked, then confirm with `marvin status --json`.
- To change the code, build with `./build.sh` and test with `./build.sh --test`.
  Keep the Vorssaint spelling of internal identifiers, the SPDX headers,
  LICENSE and TRADEMARKS.md.
