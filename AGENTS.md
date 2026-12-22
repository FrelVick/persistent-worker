# Working on persistent-worker

For people and coding agents alike. What the plugin does: [README.md](README.md). How and why:
[docs/design.md](docs/design.md).

## Check

```powershell
./check.ps1                      # everything CI runs
./check.ps1 -Only version,links  # some of it
```

Each check ends as PASS, FAIL or NOT RUN. NOT RUN means its tool is missing here; never report it as
passed. CI has every tool and fails on NOT RUN. The tools: git, the `claude` command, PSScriptAnalyzer,
and Pester 3.4 to 4 (5 has another syntax).

## Rules, and what enforces each

| Rule | Enforced by |
|---|---|
| Scripts parse and pass PSScriptAnalyzer; a rule left out has its reason in `PSScriptAnalyzerSettings.psd1` | `syntax`, `analyzer` |
| One version, in `plugin.json`, `PSWorker.psd1` and the first `CHANGELOG.md` entry | `version` |
| A change to a shipped file raises the version, or users get no update | `released` |
| An exported command is in both `PSWorker.psd1` and `PSWorker.psm1`, with help and an example | `exports` |
| Docs name only commands and `pw` switches that exist, and link only to files that exist | `docs`, `links` |
| A skill is named after its folder and says when to use it | `skill` |
| No home folder, token or private key in the repo | `private` |
| The manifests pass `claude plugin validate --strict` | `manifests` |
| A reply, the lifecycle, the installer and the hooks behave as documented, on Windows and Linux | `tests` |
| A check can fail: each one but `analyzer`, `manifests` and `tests` is run against a planted mistake | `tests/Check.Tests.ps1` |
| A bug fix starts with a test that fails | review |
| The hooks never fail or hold up a session, and start no worker | `tests/Plugin.Tests.ps1`, review |
| A number in the code says what forces it, or that it is a choice | review |
| Commits read `type(scope): summary`: feat, fix, docs, test, ci, chore | review |

## Layout

| Path | Holds |
|---|---|
| `module/PSWorker/PSWorker.psm1` | The commands: finds or starts the worker, sends requests |
| `module/PSWorker/Worker.ps1` | The worker process: pipe, lanes, history |
| `module/PSWorker/Reply.ps1` | How results, errors and warnings read |
| `hooks/`, `skills/`, `install.ps1` | What the plugin adds around the module |
| `.claude-plugin/` | Plugin and marketplace manifests; the repo is its own marketplace |

## Release

Raise the version in `plugin.json` and `PSWorker.psd1`, add the `CHANGELOG.md` entry, and merge to `main`.
When CI is green there, it creates the tag `persistent-worker--v<version>` and the GitHub release from that
entry.
