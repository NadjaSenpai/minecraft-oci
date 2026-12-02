# AGENTS.md

Guidance for AI coding agents working in the `minecraft-oci` repository.

## Development

- Shell tests: `bash tests/common_test.sh` (no root or network needed; the JSON tests are skipped without `jq`).
- Go: `make -C dashboard test vet` (Go 1.22+).
- CI (`.github/workflows/ci.yml`) runs shellcheck (`-S warning`), the shell tests and the linux/arm64 build. Keep it green.
- Line endings are LF (`.gitattributes`). Shared shell functions live in `lib/common.sh`; do not duplicate them into the scripts.
- Never commit the dashboard binary, `HANDOFF.md`, `crafty-attempt/` or `docs/` (see `.gitignore`). This repository is public: do not commit real domains, Access team names/AUD tags, IPs or credentials.

## Agent skills

### Issue tracker

Issues and PRDs are tracked as **GitHub issues** on `NadjaSenpai/minecraft-oci` via the `gh` CLI (the repo is inferred from the git remote). Details may live in `docs/agents/issue-tracker.md`, which is local-only (gitignored) and may be absent.

### Triage labels

Five canonical triage roles using their **default label names** (`needs-triage`, `needs-info`, `ready-for-agent`, `ready-for-human`, `wontfix`). Details may live in the local-only `docs/agents/triage-labels.md`.

### Domain docs

**Single-context**: one `CONTEXT.md` + `docs/adr/` at the repo root (created lazily by `/grill-with-docs`). Note that `docs/` is currently gitignored, so ADRs stay local unless that rule changes. Details may live in the local-only `docs/agents/domain.md`.
