#!/usr/bin/env bash

set -euo pipefail

action_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
runner="${action_root}/scripts/run-directories.sh"
fake_cli="${action_root}/tests/fake-ast-metrics.sh"
test_root="$(mktemp -d)"
trap 'rm -rf "${test_root}"' EXIT

fail() {
    echo "FAIL: $*" >&2
    exit 1
}

assert_file_contains() {
    local file="$1"
    local expected="$2"
    grep -Fq -- "${expected}" "${file}" || fail "${file} does not contain '${expected}'"
}

repository="${test_root}/repository"
mkdir -p "${repository}/projects/api" "${repository}/projects/web" "${repository}/bin"
git -C "${repository}" init --quiet --initial-branch=main
git -C "${repository}" config user.name "Test"
git -C "${repository}" config user.email "test@example.com"
printf 'threshold: root\nfail: true\n' > "${repository}/.ast-metrics.yaml"
printf 'threshold: api\n' > "${repository}/projects/api/.ast-metrics.yaml"
printf 'threshold: web\nfail: true\n' > "${repository}/projects/web/.ast-metrics.yaml"
printf 'source\n' > "${repository}/projects/api/source.php"
printf 'source\n' > "${repository}/projects/web/source.php"
git -C "${repository}" add .
git -C "${repository}" commit --quiet -m "initial"
ln -s "${fake_cli}" "${repository}/bin/ast-metrics"

directories_file="${test_root}/directories"
printf 'projects/api\nprojects/web\n' > "${directories_file}"
runner_temp="${test_root}/isolated"
mkdir -p "${runner_temp}"
github_output="${runner_temp}/output"
test_log="${runner_temp}/calls"
: > "${github_output}"
: > "${test_log}"

(
    cd "${repository}"
    PATH="${repository}/bin:${PATH}" \
    AST_METRICS_TEST_LOG="${test_log}" \
    MODE=review \
    ISOLATED=true \
    DIRECTORIES_FILE="${directories_file}" \
    BASE_REF=origin/main \
    FAIL_ON=high \
    MAX_FINDINGS=5 \
    WITH_SARIF=true \
    WITH_PR_ARTIFACT=true \
    RUNNER_TEMP="${runner_temp}" \
    GITHUB_OUTPUT="${github_output}" \
    bash "${runner}"
)

assert_file_contains "${test_log}" "${repository}/projects/api|review|.|threshold: api,"
assert_file_contains "${test_log}" "${repository}/projects/web|review|.|threshold: web,fail: true,"
assert_file_contains "${github_output}" "exit-code=1"
assert_file_contains "${runner_temp}/ast-metrics-review.md" '## Project `projects/api`'
assert_file_contains "${runner_temp}/ast-metrics-review.md" '## Project `projects/web`'
jq -e '
    .gate == "failed"
    and (.projects | length == 2)
    and (.summary.filesChanged == 2)
    and (.regressions | length == 1)
' "${runner_temp}/ast-metrics-review.json" > /dev/null || fail "combined review JSON is invalid"
# Repository wide values stay scalars as long as the projects agree on them.
jq -e '
    .baseRef == "origin/main" and .baseSha == "base" and .headSha == "head"
    and .methodologyVersion == "test"
' "${runner_temp}/ast-metrics-review.json" > /dev/null \
    || fail "combined review JSON did not keep the shared repository values"
# The annotation step feeds on these paths, so they must stay relative to the
# repository root and not to the project the finding comes from.
jq -e '[.regressions[].file] == ["projects/web/source.php"]' \
    "${runner_temp}/ast-metrics-review.json" > /dev/null \
    || fail "combined regressions are not relative to the repository root"
# One review page per project, named after its directory.
printf 'AST Metrics projects-api\t%s/ast-metrics-project-reports/001/review.html\nAST Metrics projects-web\t%s/ast-metrics-project-reports/002/review.html\n' \
    "${runner_temp}" "${runner_temp}" | diff - "${runner_temp}/ast-metrics-pr-artifacts.tsv" \
    || fail "pull request artifacts are not listed per project"
assert_file_contains "${runner_temp}/ast-metrics-project-reports/001/review.html" 'threshold: api,'
jq -e '.runs | length == 2' "${runner_temp}/ast-metrics-review.sarif" > /dev/null \
    || fail "combined SARIF does not contain both projects"
jq -e '
    [.runs[].automationDetails.id]
    == ["ast-metrics/projects/api", "ast-metrics/projects/web"]
' "${runner_temp}/ast-metrics-review.sarif" > /dev/null \
    || fail "combined SARIF runs do not have stable project identities"
jq -e '
    [.runs[].results[].locations[].physicalLocation.artifactLocation.uri]
    == ["projects/api/source.php", "projects/web/source.php"]
' "${runner_temp}/ast-metrics-review.sarif" > /dev/null \
    || fail "combined SARIF locations are not relative to the repository root"

(
    cd "${repository}"
    PATH="${repository}/bin:${PATH}" \
    AST_METRICS_TEST_LOG="${test_log}" \
    MODE=analyze \
    ISOLATED=true \
    DIRECTORIES_FILE="${directories_file}" \
    RUNNER_TEMP="${runner_temp}" \
    bash "${runner}"
)
assert_file_contains "${runner_temp}/ast-metrics-report.md" 'Configuration: threshold: api,'
assert_file_contains "${runner_temp}/ast-metrics-report.md" 'Configuration: threshold: web,fail: true,'
test -f "${runner_temp}/ast-metrics-html-report/projects/api/index.html" \
    || fail "first isolated HTML report is missing"
test -f "${runner_temp}/ast-metrics-html-report/projects/web/index.html" \
    || fail "second isolated HTML report is missing"

html_temp="${test_root}/html"
mkdir -p "${html_temp}"
(
    cd "${repository}"
    PATH="${repository}/bin:${PATH}" \
    AST_METRICS_TEST_LOG="${test_log}" \
    MODE=html \
    ISOLATED=true \
    DIRECTORIES_FILE="${directories_file}" \
    RUNNER_TEMP="${html_temp}" \
    bash "${runner}"
)
test -f "${html_temp}/ast-metrics-html-report/projects/api/index.html" \
    || fail "pull request HTML report is missing"
test -f "${html_temp}/ast-metrics-html-report/projects/web/index.html" \
    || fail "second pull request HTML report is missing"

legacy_directories_file="${test_root}/legacy-directory"
printf 'projects/api\n' > "${legacy_directories_file}"
legacy_temp="${test_root}/legacy"
mkdir -p "${legacy_temp}"
legacy_output="${legacy_temp}/output"
legacy_log="${legacy_temp}/calls"
: > "${legacy_output}"
: > "${legacy_log}"

(
    cd "${repository}"
    PATH="${repository}/bin:${PATH}" \
    AST_METRICS_TEST_LOG="${legacy_log}" \
    MODE=review \
    ISOLATED=false \
    DIRECTORIES_FILE="${legacy_directories_file}" \
    BASE_REF=origin/main \
    WITH_SARIF=false \
    WITH_PR_ARTIFACT=true \
    RUNNER_TEMP="${legacy_temp}" \
    GITHUB_OUTPUT="${legacy_output}" \
    bash "${runner}"
)

assert_file_contains "${legacy_log}" "${repository}|review|projects/api|threshold: root,fail: true,"
jq -e 'has("projects") | not' "${legacy_temp}/ast-metrics-review.json" > /dev/null \
    || fail "legacy JSON report shape changed"
jq -e '[.regressions[].file] == ["projects/api/source.php"]' \
    "${legacy_temp}/ast-metrics-review.json" > /dev/null \
    || fail "legacy regressions are not relative to the repository root"

test "$(cut -f1 "${legacy_temp}/ast-metrics-pr-artifacts.tsv")" = "AST Metrics" \
    || fail "a single project artifact is not named AST Metrics"

# A release older than the review page still reviews, without the artifact.
old_temp="${test_root}/old"
mkdir -p "${old_temp}"
: > "${old_temp}/output"
(
    cd "${repository}"
    PATH="${repository}/bin:${PATH}" \
    AST_METRICS_TEST_LOG="${old_temp}/calls" \
    AST_METRICS_TEST_OLD_CLI=true \
    MODE=review \
    ISOLATED=true \
    DIRECTORIES_FILE="${directories_file}" \
    BASE_REF=origin/main \
    WITH_PR_ARTIFACT=true \
    RUNNER_TEMP="${old_temp}" \
    GITHUB_OUTPUT="${old_temp}/output" \
    bash "${runner}"
) > "${old_temp}/log"
test -f "${old_temp}/ast-metrics-review.json" || fail "an older release no longer reviews"
test ! -s "${old_temp}/ast-metrics-pr-artifacts.tsv" || fail "an older release listed an artifact"
assert_file_contains "${old_temp}/log" "cannot write the review page"

# A directory name carrying a backtick must not break out of the Markdown code
# span of its project heading.
awkward="pack\`age"
mkdir -p "${repository}/${awkward}"
printf 'threshold: awkward\n' > "${repository}/${awkward}/.ast-metrics.yaml"
printf 'source\n' > "${repository}/${awkward}/source.php"
awkward_directories_file="${test_root}/awkward-directories"
printf '%s\n' "${awkward}" > "${awkward_directories_file}"
awkward_temp="${test_root}/awkward"
mkdir -p "${awkward_temp}"
(
    cd "${repository}"
    PATH="${repository}/bin:${PATH}" \
    AST_METRICS_TEST_LOG="${awkward_temp}/calls" \
    MODE=analyze \
    ISOLATED=true \
    DIRECTORIES_FILE="${awkward_directories_file}" \
    RUNNER_TEMP="${awkward_temp}" \
    bash "${runner}"
)
assert_file_contains "${awkward_temp}/ast-metrics-report.md" '## Project `` pack`age ``'

# Artifact names keep letters, digits, periods, hyphens and underscores, and
# two directories that reduce to the same name stay apart.
mkdir -p "${repository}/pack-age"
printf 'threshold: dash\n' > "${repository}/pack-age/.ast-metrics.yaml"
printf '%s\npack-age\n' "${awkward}" > "${awkward_directories_file}"
: > "${awkward_temp}/output"
(
    cd "${repository}"
    PATH="${repository}/bin:${PATH}" \
    AST_METRICS_TEST_LOG="${awkward_temp}/calls" \
    MODE=review \
    ISOLATED=true \
    DIRECTORIES_FILE="${awkward_directories_file}" \
    BASE_REF=origin/main \
    WITH_PR_ARTIFACT=true \
    RUNNER_TEMP="${awkward_temp}" \
    GITHUB_OUTPUT="${awkward_temp}/output" \
    bash "${runner}"
)
printf 'AST Metrics pack-age\nAST Metrics pack-age 2\n' | diff - <(cut -f1 "${awkward_temp}/ast-metrics-pr-artifacts.tsv") \
    || fail "artifact names are not sanitized or not unique"

echo "Directory execution tests passed"
