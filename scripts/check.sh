#!/bin/bash
set -euo pipefail

select_command() {
    arguments=
    min_args=0
    max_args=1
    case "$1" in
        ci)
            arguments='[git-ref]'
            delegate=(scripts/ci.sh pr)
            ;;
        ci-foundation)
            arguments='[git-ref]'
            delegate=(scripts/ci.sh pr-foundation)
            ;;
        ci-release)
            arguments='git-ref'
            min_args=1
            delegate=(scripts/ci.sh release)
            ;;
        inspector)
            arguments='[git-ref]'
            delegate=(scripts/inspector-ci.sh)
            ;;
        inspector-release)
            arguments='git-ref report.json'
            min_args=2
            max_args=2
            delegate=(scripts/inspector-ci.sh --release)
            ;;
        conformance-matrix)
            arguments='receipt.json new-directory'
            min_args=2
            max_args=2
            delegate=(Tests/MCPConformance/required-matrix.mjs)
            ;;
        conformance-report)
            arguments='manifest.json report.json'
            min_args=2
            max_args=2
            delegate=(Tests/MCPConformance/release-report.mjs)
            ;;
        conformance-compare)
            arguments='baseline.json first.json output.json [retry.json ...]'
            min_args=3
            max_args=-1
            delegate=(Tests/MCPConformance/compare-reports.mjs)
            ;;
        conformance-http-server)
            arguments='[--include-headers] runner default-fixture foundation-fixture new-directory'
            min_args=4
            max_args=4
            delegate=(Tests/MCPConformance/http-server-profiles.mjs)
            ;;
        conformance-sse-polling)
            arguments='runner default-fixture foundation-fixture new-directory'
            min_args=4
            max_args=4
            delegate=(Tests/MCPConformance/http-sse-polling.mjs)
            ;;
        conformance-oauth)
            arguments='runner default-client foundation-client'
            min_args=3
            max_args=3
            delegate=(Tests/MCPConformance/auth-pre-registration.mjs)
            ;;
        conformance-oauth-routing)
            arguments='default-client foundation-client'
            min_args=2
            max_args=2
            delegate=(Tests/MCPConformance/auth-pre-registration-routing.mjs)
            ;;
        *) return 1 ;;
    esac
}

command_usage() {
    printf '  scripts/check.sh %s %s\n' "$1" "$arguments"
}

usage() {
    local name
    printf 'Usage:\n  scripts/check.sh [-h|--help]\n'
    for name in ci ci-foundation ci-release inspector inspector-release \
        conformance-matrix conformance-report conformance-compare \
        conformance-http-server conformance-sse-polling conformance-oauth conformance-oauth-routing
    do
        select_command "$name"
        command_usage "$name"
    done
    printf '\nUse scripts/check.sh <command> --help for command usage.\n'
    printf 'Use ./-h or an absolute path for a file named -h.\n'
}

if [[ $# -eq 0 ]]; then
    usage
    exit 0
fi

command_name=$1
shift
if [[ "$command_name" == -h || "$command_name" == --help ]]; then
    if [[ $# -eq 0 ]]; then
        usage
        exit 0
    fi
    usage >&2
    exit 2
fi

if ! select_command "$command_name"; then
    usage >&2
    exit 2
fi

selected_usage() {
    printf 'Usage:\n'
    command_usage "$command_name"
}

if [[ "${1:-}" == -h || "${1:-}" == --help ]]; then
    if [[ $# -eq 1 ]]; then
        selected_usage
        exit 0
    fi
    selected_usage >&2
    exit 2
fi

if [[ "$command_name" == conformance-http-server && "${1:-}" == --include-headers ]]; then
    min_args=5
    max_args=5
fi

if [[ $# -lt $min_args || ( $max_args -ge 0 && $# -gt $max_args ) ]]; then
    selected_usage >&2
    exit 2
fi
for argument in "$@"; do
    if [[ -z "$argument" ]]; then
        selected_usage >&2
        exit 2
    fi
done

script_dir=.
if [[ "${BASH_SOURCE[0]}" == */* ]]; then
    script_dir=${BASH_SOURCE[0]%/*}
fi
root=$(CDPATH= cd -- "$script_dir/.." && pwd -P)
delegate[0]=$root/${delegate[0]}
if [[ "${delegate[0]}" == *.mjs ]]; then
    exec node "${delegate[@]}" "$@"
fi
exec "${delegate[@]}" "$@"
