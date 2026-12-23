# Working in this repository

The scripts run under bash 3.2 and BSD userland (macOS) as well as Linux. The repository is public: use invented names,
paths and ids everywhere.

**Before a push**, run:

- `shellcheck skills/anderton/scripts/*.sh test/*.sh`, `bash test/structure.test.sh` and `python3 -B test/codex.test.py`, always;
- each suite that covers a script you changed; for `retire.sh`, `grep -l -- retire.sh test/*.test.sh` lists them.
  `test/scripts.test.sh` covers most scripts and takes 10 minutes or more.

CI runs all of them but `test/live-prompt.test.sh`, which needs a logged-in Claude; run that by hand before changing
`prompt.sh` or `permission-relay.sh`. The suites use throwaway homes: never point one at your own `~/.claude`.
