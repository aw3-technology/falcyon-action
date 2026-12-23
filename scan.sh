#!/usr/bin/env bash
# Falcyon scan for CI: asks falcyon.com to scan a public GitHub repository at one
# commit, waits for the report, writes a summary and SARIF, and fails below a score.
# Nothing from the repository is run here; the scan happens on falcyon.com.
#
# Settings come from the environment, never from interpolated text:
#   FALCYON_REPO       owner/name (required)
#   FALCYON_REF        commit, branch or tag (optional; default branch otherwise)
#   FALCYON_MIN_SCORE  fail below this (default 40)
#   FALCYON_BASE_URL   default https://falcyon.com
#   FALCYON_API_KEY    optional API key, sent as "Authorization: Bearer <key>"
#   FALCYON_SARIF      where to write the SARIF file (default falcyon.sarif)
#   FALCYON_SUMMARY    a Markdown file to append the summary to (optional)
#   FALCYON_OUTPUT     a key=value file for outputs, like $GITHUB_OUTPUT (optional)
# Exits 1 only when the score is below the minimum. Anything else that goes wrong exits 2.
#   FALCYON_POLL_SECONDS, FALCYON_TIMEOUT_SECONDS  polling (default 5 and 900)
set -euo pipefail

repo="${FALCYON_REPO:?FALCYON_REPO must be owner/name}"
ref="${FALCYON_REF:-}"
min="${FALCYON_MIN_SCORE:-40}"
base="${FALCYON_BASE_URL:-https://falcyon.com}"
base="${base%/}"
sarif="${FALCYON_SARIF:-falcyon.sarif}"
poll="${FALCYON_POLL_SECONDS:-5}"
timeout="${FALCYON_TIMEOUT_SECONDS:-900}"

if ! [[ "$min" =~ ^[0-9]+$ ]] || (( min > 100 )); then
  echo "::error::min-score must be a whole number from 0 to 100."
  exit 2
fi
if ! [[ "$repo" =~ ^[A-Za-z0-9-]+/[A-Za-z0-9._-]+$ ]]; then
  echo "::error::Expected owner/name, got something else."
  exit 2
fi

headers=(-H "content-type: application/json" -H "user-agent: falcyon-ci")
if [[ -n "${FALCYON_API_KEY:-}" ]]; then
  echo "::add-mask::${FALCYON_API_KEY}"
  headers+=(-H "authorization: Bearer ${FALCYON_API_KEY}")
fi

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

# checkout mode: the CLI scans the code on this runner; nothing is uploaded.
if [[ "${FALCYON_MODE:-remote}" == "checkout" ]]; then
  cli="${FALCYON_CLI_VERSION:-0.9.0}"
  if ! [[ "$cli" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    echo "::error::cli-version must be a version number like 0.9.0."
    exit 2
  fi
  set +e
  npx --yes "falcyon@${cli}" scan "${FALCYON_PATH:-.}" --min 0 --json --sarif "$sarif" > "$work/report.json"
  code=$?
  set -e
  if (( code != 0 )) || ! jq -e '.score' "$work/report.json" > /dev/null 2>&1; then
    echo "::error::The Falcyon CLI couldn't scan the checkout."
    exit 2
  fi
  jq '{data: {report: .}}' "$work/report.json" > "$work/scan.json"
  scan="$work/scan.json"
  report_url=""
  repo="${repo} (checkout)"
fi

# Calls the API, writing the body to the file named first. On an error it prints
# Falcyon's message and fails. Bodies never go through a pipe, so CI shows the message.
api() {
  local out="$1" status
  shift
  status="$(curl -sS --connect-timeout 10 --max-time 60 --retry 4 --retry-connrefused -o "$out" -w '%{http_code}' "${headers[@]}" "$@")" || { echo "::error::Couldn't reach ${base}."; return 1; }
  if [[ "$status" != 2* ]]; then
    local message
    message="$(jq -r '.error.message // empty' "$out" 2>/dev/null || true)"
    echo "::error::Falcyon answered ${status}: ${message:-no message}"
    if [[ "$status" == 404 ]]; then
      echo "Only public repositories can be scanned this way. For private ones, install the Falcyon GitHub App: ${base}/github"
    fi
    return 1
  fi
}

if [[ "${FALCYON_MODE:-remote}" != "checkout" ]]; then
request="$(jq -cn --arg repo "$repo" --arg ref "$ref" '{repo: $repo} + (if $ref == "" then {} else {ref: $ref} end)')"
api "$work/start.json" -X POST --data "$request" "${base}/api/scan" || exit 2
id="$(jq -r '.data.id // empty' "$work/start.json")"
if ! [[ "$id" =~ ^[A-Za-z0-9_-]+$ ]]; then
  echo "::error::Falcyon didn't return a scan id."
  exit 2
fi
report_url="${base}/r/${id}"
echo "Scanning ${repo}${ref:+ at ${ref}}: ${report_url}"

scan="$work/scan.json"
deadline=$(( $(date +%s) + timeout ))
while :; do
  api "$scan" "${base}/api/scan/${id}" || exit 2
  status="$(jq -r '.data.status' "$scan")"
  [[ "$status" == "done" ]] && break
  if [[ "$status" == "failed" ]]; then
    echo "::error::The scan failed: $(jq -r '.data.error.message // "no reason given"' "$scan")"
    exit 2
  fi
  if (( $(date +%s) > deadline )); then
    echo "::error::The scan is still running. See ${report_url}"
    exit 2
  fi
  sleep "$poll"
done

score="$(jq -r '.data.report.score' "$scan")"
verdict="$(jq -r '.data.report.verdict' "$scan")"
if ! [[ "$score" =~ ^[0-9]+$ ]]; then
  echo "::error::The report has no score."
  exit 2
fi
# Both go into $GITHUB_OUTPUT, so only known values: a newline can't add outputs of its own.
if ! [[ "$verdict" =~ ^(clear|review|risky|dangerous)$ ]]; then
  echo "::error::The report has an unknown verdict."
  exit 2
fi

# The SARIF is built by falcyon.com, the same file as the report's download link.
api "$sarif" "${base}/r/${id}/report.sarif" || exit 2
fi

if [[ -n "${FALCYON_OUTPUT:-}" ]]; then
  {
    echo "score=${score}"
    echo "verdict=${verdict}"
    echo "report-url=${report_url}"
    echo "sarif-file=${sarif}"
  } >> "$FALCYON_OUTPUT"
fi

if [[ -n "${FALCYON_SUMMARY:-}" ]]; then
  # Titles are Falcyon's own wording; nothing from the scanned files goes in.
  {
    echo "## Falcyon: ${score}/100 (${verdict})"
    echo
    echo "Scanned \`${repo}\`${ref:+ at \`${ref:0:12}\`}.${report_url:+ [Full report](${report_url})}"
    echo
    jq -r '
      .data.report.findings as $f
      | if ($f | length) == 0 then "No findings. That is not proof the code is safe."
        else "| Severity | Finding | Count |\n|---|---|---|\n" + ($f | map("| \(.severity) | \(.title | gsub("[|<>]"; " ")) | \(.count) |") | join("\n"))
        end' "$scan"
    echo
    if (( score < min )); then echo "**Below the minimum score of ${min}.**"; else echo "Minimum score: ${min}."; fi
  } >> "$FALCYON_SUMMARY"
fi

echo "Falcyon score: ${score}/100 (${verdict}). SARIF written to ${sarif}."
if (( score < min )); then
  echo "::error::Falcyon scored ${repo} ${score}, below the minimum of ${min}. ${report_url}"
  exit 1
fi
