#!/usr/bin/env bash

set -euo pipefail

: "${RUNNER_TEMP:?RUNNER_TEMP is required}"
: "${DIRECTORIES_FILE:?DIRECTORIES_FILE is required}"

MODE="${MODE:-}"
ISOLATED="${ISOLATED:-false}"
BASE_REF="${BASE_REF:-}"
FAIL_ON="${FAIL_ON:-never}"
MAX_FINDINGS="${MAX_FINDINGS:-5}"
WITH_SARIF="${WITH_SARIF:-false}"
SARIF_MAX_LEVEL="${SARIF_MAX_LEVEL:-}"
WITH_PR_ARTIFACT="${WITH_PR_ARTIFACT:-false}"

case "${MODE}" in
    review|analyze|html) ;;
    *)
        echo "::error::MODE must be 'review', 'analyze', or 'html'"
        exit 1
        ;;
esac

case "${ISOLATED}" in
    true|false) ;;
    *)
        echo "::error::ISOLATED must be either 'true' or 'false'"
        exit 1
        ;;
esac

repository_root="$(git rev-parse --show-toplevel)"
projects_root="${RUNNER_TEMP}/ast-metrics-project-reports"
mkdir -p "${projects_root}"

declare -a directories=()
mapfile -t directories < "${DIRECTORIES_FILE}"
if [ "${#directories[@]}" -eq 0 ]; then
    echo "::error::No directory was selected for analysis"
    exit 1
fi

project_context() {
    local directory="$1"
    if [ "${ISOLATED}" = "true" ]; then
        working_directory="${repository_root}/${directory}"
        analysis_target="."
    else
        working_directory="${repository_root}"
        analysis_target="${directory}"
    fi
}

html_report_path() {
    local html_root="$1"
    local directory="$2"
    if [ "${ISOLATED}" = "true" ]; then
        if [ "${directory}" = "." ]; then
            html_report="${html_root}/root"
        else
            html_report="${html_root}/${directory}"
        fi
    else
        html_report="${html_root}"
    fi
}

project_heading() {
    local directory="$1"
    local fence='`'
    # A code span cannot contain a backtick run as long as its own delimiter,
    # and a backslash does not escape anything inside one. Widen the fence past
    # the longest run in the name instead, then pad so the span keeps its edges.
    while [[ "${directory}" == *"${fence}"* ]]; do
        fence="${fence}"'`'
    done
    [[ "${directory}" == *'`'* ]] && directory=" ${directory} "
    printf '## Project %s%s%s\n\n' "${fence}" "${directory}" "${fence}"
}

append_project_report() {
    local combined_report="$1"
    local directory="$2"
    local project_report="$3"

    if [ "${ISOLATED}" = "false" ]; then
        cp "${project_report}" "${combined_report}"
        return
    fi

    project_heading "${directory}" >> "${combined_report}"
    # Nest the CLI headings below the project heading.
    sed 's/^#/##/' "${project_report}" >> "${combined_report}"
    printf '\n' >> "${combined_report}"
}

initialize_combined_report() {
    local combined_report="$1"
    : > "${combined_report}"
    if [ "${ISOLATED}" = "true" ]; then
        cat >> "${combined_report}" <<'EOF'
# AST Metrics monorepo report

Each project was analyzed independently with its local configuration.

EOF
    fi
}

# artifact_name names the pull request artifact of a project. GitHub accepts
# letters, digits, spaces, periods, hyphens and underscores, and wants a letter
# or a digit at both ends.
artifact_name() {
    local directory="$1"
    local index="$2"
    if [ "${ISOLATED}" = "false" ] || [ "${directory}" = "." ]; then
        printf 'AST Metrics'
        return
    fi
    local slug
    slug="$(printf '%s' "${directory}" | LC_ALL=C sed 's/[^A-Za-z0-9._-]/-/g; s/^[^A-Za-z0-9]*//; s/[^A-Za-z0-9]*$//')"
    if [ -z "${slug}" ]; then
        slug="${index}"
    fi
    printf 'AST Metrics %s' "${slug:0:200}"
}

run_review() {
    : "${GITHUB_OUTPUT:?GITHUB_OUTPUT is required in review mode}"
    : "${BASE_REF:?BASE_REF is required in review mode}"

    local combined_markdown="${RUNNER_TEMP}/ast-metrics-review.md"
    local combined_json="${RUNNER_TEMP}/ast-metrics-review.json"
    local projects_json="${projects_root}/review-projects.jsonl"
    local sarif_projects_json="${projects_root}/sarif-projects.jsonl"
    initialize_combined_report "${combined_markdown}"
    : > "${projects_json}"
    : > "${sarif_projects_json}"

    # The review page can be published as a pull request artifact. Releases
    # older than the page do not know --output .html: skip it rather than fail.
    local artifacts="${RUNNER_TEMP}/ast-metrics-pr-artifacts.tsv"
    : > "${artifacts}"
    local review_page="${WITH_PR_ARTIFACT}"
    # Read the help whole: grep -q would close the pipe early, and pipefail
    # would take the broken pipe for a missing feature.
    if [ "${review_page}" = "true" ] && [[ "$(ast-metrics review --help 2>/dev/null || true)" != *.html* ]]; then
        echo "::notice::This AST Metrics version cannot write the review page. Use a newer release to publish it as a pull request artifact."
        review_page=false
    fi

    local gate_code=0
    local index=0

    for directory in "${directories[@]}"; do
        index=$((index + 1))
        project_context "${directory}"

        local project_root="${projects_root}/$(printf '%03d' "${index}")"
        local markdown_report="${project_root}/review.md"
        local json_report="${project_root}/review.json"
        local sarif_report="${project_root}/review.sarif"
        local html_report="${project_root}/review.html"
        mkdir -p "${project_root}"

        local -a html_args=()
        if [ "${review_page}" = "true" ]; then
            html_args+=(--output "${html_report}")
        fi

        local -a sarif_args=()
        if [ "${WITH_SARIF}" = "true" ]; then
            sarif_args+=("--report-sarif=${sarif_report}")
            if [ -n "${SARIF_MAX_LEVEL}" ]; then
                sarif_args+=("--sarif-max-level=${SARIF_MAX_LEVEL}")
            fi
        fi

        echo "::group::AST Metrics review: ${directory}"
        set +e
        (
            cd "${working_directory}"
            ast-metrics review \
                --base "${BASE_REF}" \
                --fail-on "${FAIL_ON}" \
                --max-findings "${MAX_FINDINGS}" \
                --report-markdown "${markdown_report}" \
                --report-json "${json_report}" \
                "${sarif_args[@]}" \
                "${html_args[@]}" \
                "${analysis_target}"
        )
        local code=$?
        set -e
        echo "::endgroup::"

        if [ ! -f "${markdown_report}" ] || [ ! -f "${json_report}" ]; then
            echo "::error::AST Metrics review failed for '${directory}' before producing its reports"
            if [ "${code}" -eq 0 ]; then
                exit 1
            fi
            exit "${code}"
        fi
        if ! jq empty "${json_report}" > /dev/null 2>&1; then
            echo "::error::AST Metrics produced invalid JSON for '${directory}'"
            exit 1
        fi
        if [ "${WITH_SARIF}" = "true" ]; then
            if [ ! -f "${sarif_report}" ] || ! jq empty "${sarif_report}" > /dev/null 2>&1; then
                echo "::error::AST Metrics did not produce valid SARIF for '${directory}'"
                exit 1
            fi
            jq -cn \
                --arg directory "${directory}" \
                --slurpfile report "${sarif_report}" \
                '{directory: $directory, report: $report[0]}' >> "${sarif_projects_json}"
        fi

        if [ "${review_page}" = "true" ] && [ -s "${html_report}" ]; then
            local name
            name="$(artifact_name "${directory}" "${index}")"
            # Two directories can reduce to the same name.
            if cut -f1 "${artifacts}" | grep -Fxq -- "${name}"; then
                name="${name} ${index}"
            fi
            printf '%s\t%s\n' "${name}" "${html_report}" >> "${artifacts}"
        fi

        append_project_report "${combined_markdown}" "${directory}" "${markdown_report}"
        jq -cn \
            --arg directory "${directory}" \
            --slurpfile report "${json_report}" \
            '{directory: $directory, report: $report[0]}' >> "${projects_json}"

        if [ "${code}" -ne 0 ]; then
            gate_code=1
        fi
    done

    if [ "${ISOLATED}" = "false" ]; then
        cp "${projects_root}/001/review.json" "${combined_json}"
    else
        jq -s '
            def total($field): map(.report.summary[$field] // 0) | add // 0;
            # Repository wide values: every project reports the same one. Keep
            # it as a scalar so consumers can still read it, and fall back to
            # null rather than to an unparsable concatenation if they diverge.
            def shared($field):
                ([.[].report[$field]] | unique) as $values
                | if ($values | length) == 1 then $values[0] else null end;
            {
                methodologyVersion: shared("methodologyVersion"),
                baseRef: shared("baseRef"),
                baseSha: shared("baseSha"),
                headSha: shared("headSha"),
                summary: {
                    filesChanged: total("filesChanged"),
                    filesAdded: total("filesAdded"),
                    filesDeleted: total("filesDeleted"),
                    high: total("high"),
                    medium: total("medium"),
                    low: total("low"),
                    improvements: total("improvements")
                },
                regressions: [.[].report.regressions[]?],
                improvements: [.[].report.improvements[]?],
                gate: (if any(.[]; .report.gate == "failed") then "failed" else "passed" end),
                projects: .
            }
        ' "${projects_json}" > "${combined_json}"
    fi

    if [ "${WITH_SARIF}" = "true" ]; then
        jq -s '
            {
                "$schema": "https://json.schemastore.org/sarif-2.1.0.json",
                version: "2.1.0",
                runs: [
                    .[] as $project
                    | ($project.report.runs // [])[]
                    | .automationDetails.id = ("ast-metrics/" + $project.directory)
                ]
            }
        ' "${sarif_projects_json}" > "${RUNNER_TEMP}/ast-metrics-review.sarif"
    fi

    printf 'exit-code=%s\n' "${gate_code}" >> "${GITHUB_OUTPUT}"
}

run_analyze() {
    local combined_markdown="${RUNNER_TEMP}/ast-metrics-report.md"
    local html_root="${RUNNER_TEMP}/ast-metrics-html-report"
    initialize_combined_report "${combined_markdown}"
    mkdir -p "${html_root}"

    local index=0
    for directory in "${directories[@]}"; do
        index=$((index + 1))
        project_context "${directory}"

        local project_root="${projects_root}/$(printf '%03d' "${index}")"
        local markdown_report="${project_root}/report.md"
        html_report_path "${html_root}" "${directory}"
        mkdir -p "${project_root}"

        echo "::group::AST Metrics analysis: ${directory}"
        (
            cd "${working_directory}"
            ast-metrics analyze \
                --non-interactive \
                --report-html="${html_report}" \
                --report-markdown="${markdown_report}" \
                "${analysis_target}"
        )
        echo "::endgroup::"

        # A non zero exit already aborted the script; this catches the analysis
        # that reported success without writing anything.
        if [ ! -f "${markdown_report}" ]; then
            echo "::error::AST Metrics did not produce a report for '${directory}'"
            exit 1
        fi
        append_project_report "${combined_markdown}" "${directory}" "${markdown_report}"
    done
}

run_html() {
    local html_root="${RUNNER_TEMP}/ast-metrics-html-report"
    mkdir -p "${html_root}"

    for directory in "${directories[@]}"; do
        project_context "${directory}"
        html_report_path "${html_root}" "${directory}"

        echo "::group::AST Metrics HTML report: ${directory}"
        (
            cd "${working_directory}"
            ast-metrics analyze \
                --non-interactive \
                --report-html="${html_report}" \
                "${analysis_target}"
        )
        echo "::endgroup::"
    done
}

case "${MODE}" in
    review) run_review ;;
    analyze) run_analyze ;;
    html) run_html ;;
esac
