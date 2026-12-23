# Falcyon GitHub Action

Scans your repository at the commit being built (`GITHUB_SHA`) with Falcyon, writes a job summary, saves the findings as SARIF, and fails the step when the score is below a minimum.

The scan runs on falcyon.com through its public API (`POST /api/scan`, then `GET /api/scan/<id>` until it is done, then `/r/<id>/report.sarif`). Nothing from your repository runs on the runner, and the action needs no token from your workflow: it only uses `bash`, `curl` and `jq`, which every GitHub-hosted runner has.

**By default only public repositories can be scanned**, because falcyon.com reads the repository like any visitor. For private ones, set `mode: checkout` (after `actions/checkout`): the Falcyon CLI then scans the checked-out code on the runner and nothing is uploaded. The Falcyon GitHub App (https://falcyon.com/github) also checks every push and pull request by itself. To bring the App's report of a private repository into a workflow instead, a repo admin makes a CI read token (`falr_…`) on the repo's CI tokens page on falcyon.com; `GET /api/scan/latest?commit=${{ github.sha }}` with `Authorization: Bearer falr_…` finds the commit's report and `/r/<id>/report.sarif` downloads it (https://falcyon.com/docs/api). The action itself doesn't take that token.

## Use it

```yaml
name: Falcyon
on: [push, pull_request]
permissions:
  contents: read
  security-events: write # only for the SARIF upload
jobs:
  scan:
    runs-on: ubuntu-latest
    steps:
      - id: falcyon
        uses: aw3-technology/falcyon-action@<commit sha> # see "Where the action lives" below
        with:
          min-score: 40
          # api-key: ${{ secrets.FALCYON_API_KEY }}  # optional
      - if: always()
        uses: github/codeql-action/upload-sarif@915412ff23e8b7659517e607487dbeae018f2934 # v4.39.5
        with:
          sarif_file: ${{ steps.falcyon.outputs.sarif-file }}
          category: falcyon
```

The `upload-sarif` step (#50) puts every finding in the repository's **Security → Code scanning** tab, with severities GitHub can rank. `if: always()` uploads the findings even when the score fails the build. Code scanning needs `security-events: write`, and on private repositories GitHub Advanced Security (needed only with `mode: checkout`). In the default `remote` mode `actions/checkout` isn't needed: the scan reads the commit from GitHub, not from the runner.

## Inputs

| Input | Default | What it does |
|-------|---------|--------------|
| `min-score` | `40` | Fail the step when the score is below this. 40 is where "dangerous" starts; 70 also fails "risky". |
| `api-key` | none | A Falcyon API key (`fal_…`), sent as `Authorization: Bearer <key>`. Keep it in a secret. Masked in logs. |
| `base-url` | `https://falcyon.com` | Another Falcyon server. |
| `sarif-file` | `falcyon.sarif` | Where to save the SARIF report. |
| `mode` | `remote` | `checkout` scans the checked-out code on the runner with the CLI, for private repositories. |
| `cli-version` | `0.9.0` | The CLI version `checkout` runs, from npm. |

## Outputs

`score`, `verdict` (`clear`, `review`, `risky`, `dangerous`), `report-url` and `sarif-file`.

## What it sends

The repository's name (`github.repository`) and the commit (`github.sha`) to falcyon.com, and the API key if you give one. Nothing else. The job summary holds the score, the verdict and Falcyon's own finding titles with their counts; no file contents or paths from the scan.

## Where the action lives

The action is the two files in this folder: `action.yml` and `scan.sh`. Until it is published from a public repository, copy both into `.github/actions/falcyon/` in your repository and use `uses: aw3-technology/falcyon-action@<commit sha>`, as above. Once published from `aw3-technology/falcyon-action`, use `uses: aw3-technology/falcyon-action@<commit sha>`, pinned to a full commit. How it's published is in OPERATIONS.md.

`scan.sh` reads all its settings from environment variables (see the top of the file), so other CI systems can run the same script; `cli/README.md` has GitLab CI and CircleCI versions that use `curl` directly.

## Tests

`action.test.ts` checks the YAML (composite, documented inputs and outputs, every input passed through `env` and never pasted into the script) and runs `scan.sh` against a stand-in server: polling, SARIF, outputs, summary, the minimum score, the API key header, and the private-repository message.
