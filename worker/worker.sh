#!/bin/bash
set -euo pipefail

readonly SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly PROJECT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
readonly AWK_PARSER="${SCRIPT_DIR}/parse-template.awk"

# shellcheck source=lib/version-compare.sh
source "${SCRIPT_DIR}/lib/version-compare.sh"
# shellcheck source=lib/upstream.sh
source "${SCRIPT_DIR}/lib/upstream.sh"

REPO_DIR="${VOIDSCOUT_REPO:-${PROJECT_DIR}/./void-packages}"
CHECK_SLEEP="${VOIDSCOUT_CHECK_SLEEP:-0.1}"

usage() {
	cat <<EOF
Usage: $(basename "$0") <command> [options]

Voidscout worker for Void Linux srcpkgs.

Environment:
  VOIDSCOUT_REPO           Path to void-packages checkout (default: ./void-packages)
  PGHOST, PGPORT, PGDATABASE, PGUSER
                           PostgreSQL connection settings (libpq)
  VOIDSCOUT_GITHUB_TOKEN   GitHub token for higher API rate limits
  VOIDSCOUT_CHECK_SLEEP    Delay between upstream HTTP requests (default: 0.1)

Commands:
  scan                     Scan templates and update package metadata
  check [--limit N]        Check upstream versions for supported packages
                           (GitHub, GitLab, Codeberg, GNU, Non-GNU, Kernel,
                            SourceForge, FTP/HTTP)
  help                     Show this help
EOF
}

require_command() {
	local command_name="$1"
	if ! command -v "${command_name}" >/dev/null 2>&1; then
		echo "error: required command '${command_name}' not found" >&2
		exit 1
	fi
}

db_query() {
	psql --no-psqlrc --quiet --no-align --tuples-only --field-separator='|' \
		--set=ON_ERROR_STOP=1 "$@"
}

sql_literal() {
	local value="$1"
	value="${value//\\/\\\\}"
	value="${value//\'/\'\'}"
	printf "E'%s'" "${value}"
}

sql_nullable_text() {
	if [[ -n "$1" ]]; then
		sql_literal "$1"
	else
		printf 'NULL'
	fi
}

scan_repo() (
	local srcpkgs="${REPO_DIR}/srcpkgs"
	local template parsed pkgname version description template_path homepage distfile
	local upstream upstream_type upstream_id
	local parsed_count=0 skipped_count=0
	local sql_file

	if [[ ! -d "${srcpkgs}" ]]; then
		echo "error: srcpkgs directory not found at ${srcpkgs}" >&2
		exit 1
	fi

	if [[ ! -f "${AWK_PARSER}" ]]; then
		echo "error: parser not found at ${AWK_PARSER}" >&2
		exit 1
	fi

	echo "Scanning ${srcpkgs}..."

	sql_file="$(mktemp)"
	trap 'rm -f -- "${sql_file}"' EXIT
	{
		echo "BEGIN;"
		while IFS= read -r -d '' template; do
			if ! parsed="$(awk -v template_path="${template}" -f "${AWK_PARSER}" "${template}" 2>/dev/null)"; then
				skipped_count=$((skipped_count + 1))
				echo "warning: skipped ${template}" >&2
				continue
			fi

			IFS=$'\t' read -r pkgname version description template_path homepage distfile <<<"${parsed}"

			upstream_type=""
			upstream_id=""
			if upstream="$(detect_upstream "${homepage}" "${distfile}" "${version}")"; then
				IFS=$'\t' read -r upstream_type upstream_id <<<"${upstream}"
			fi

			cat <<SQL
INSERT INTO packages (
	pkgname, description, version, new_version, template_path,
	homepage, distfile, upstream_type, upstream_id, scanned_at
)
VALUES (
	$(sql_literal "${pkgname}"),
	$(sql_literal "${description}"),
	$(sql_literal "${version}"),
	NULL,
	$(sql_literal "${template_path}"),
	$(sql_literal "${homepage}"),
	$(sql_literal "${distfile}"),
	$(sql_nullable_text "${upstream_type}"),
	$(sql_nullable_text "${upstream_id}"),
	CURRENT_TIMESTAMP
)
ON CONFLICT(pkgname) DO UPDATE SET
	description = excluded.description,
	version = excluded.version,
	template_path = excluded.template_path,
	homepage = excluded.homepage,
	distfile = excluded.distfile,
	upstream_type = excluded.upstream_type,
	upstream_id = excluded.upstream_id,
	scanned_at = excluded.scanned_at,
	new_version = CASE
		WHEN packages.version != excluded.version THEN NULL
		ELSE packages.new_version
	END,
	checked_at = CASE
		WHEN packages.version != excluded.version
			OR packages.upstream_type IS DISTINCT FROM excluded.upstream_type
			OR packages.upstream_id IS DISTINCT FROM excluded.upstream_id
		THEN NULL
		ELSE packages.checked_at
	END,
	check_error = CASE
		WHEN packages.version != excluded.version
			OR packages.upstream_type IS DISTINCT FROM excluded.upstream_type
			OR packages.upstream_id IS DISTINCT FROM excluded.upstream_id
		THEN NULL
		ELSE packages.check_error
	END;
SQL
			parsed_count=$((parsed_count + 1))
		done < <(find "${srcpkgs}" -mindepth 2 -maxdepth 2 -name template -type f -print0)
		echo "COMMIT;"
	} >"${sql_file}"

	db_query --file="${sql_file}"

	echo "Done. Parsed ${parsed_count} packages, skipped ${skipped_count}."
)

get_upstream_cache() {
	local upstream_key="$1"
	db_query --command="SELECT latest_version, check_error FROM upstreams WHERE upstream_key = $(sql_literal "${upstream_key}");"
}

save_upstream_cache() {
	local upstream_key="$1"
	local upstream_type="$2"
	local upstream_id="$3"
	local latest_version="$4"
	local check_error="$5"

	db_query <<SQL
INSERT INTO upstreams (upstream_key, upstream_type, upstream_id, latest_version, checked_at, check_error)
VALUES (
	$(sql_literal "${upstream_key}"),
	$(sql_literal "${upstream_type}"),
	$(sql_literal "${upstream_id}"),
	$(sql_nullable_text "${latest_version}"),
	CURRENT_TIMESTAMP,
	$(sql_nullable_text "${check_error}")
)
ON CONFLICT(upstream_key) DO UPDATE SET
	upstream_type = excluded.upstream_type,
	upstream_id = excluded.upstream_id,
	latest_version = excluded.latest_version,
	checked_at = excluded.checked_at,
	check_error = excluded.check_error;
SQL
}

update_package_check() {
	local pkgname="$1"
	local new_version="$2"
	local check_error="$3"

	db_query <<SQL
UPDATE packages
SET
	new_version = $(sql_nullable_text "${new_version}"),
	checked_at = CURRENT_TIMESTAMP,
	check_error = $(sql_nullable_text "${check_error}")
WHERE pkgname = $(sql_literal "${pkgname}");
SQL
}

resolve_upstream_latest() {
	local upstream_type="$1"
	local upstream_id="$2"
	local upstream_key="${upstream_type}:${upstream_id}"
	local cache_line latest_version check_error fetch_error

	cache_line="$(get_upstream_cache "${upstream_key}")" || return 2
	if [[ -n "${cache_line}" ]]; then
		IFS='|' read -r latest_version check_error <<<"${cache_line}"
		if [[ -n "${check_error}" ]]; then
			return 1
		fi
		printf '%s' "${latest_version}"
		return 0
	fi

	if ! latest_version="$(fetch_latest_version "${upstream_type}" "${upstream_id}")"; then
		fetch_error="failed to fetch upstream version"
		save_upstream_cache "${upstream_key}" "${upstream_type}" "${upstream_id}" "" "${fetch_error}" || return 2
		return 1
	fi

	save_upstream_cache "${upstream_key}" "${upstream_type}" "${upstream_id}" "${latest_version}" "" || return 2
	sleep "${CHECK_SLEEP}"
	printf '%s' "${latest_version}"
}

check_versions() {
	local limit=""
	local pkgname version upstream_type upstream_id latest_version
	local checked_count=0 updated_count=0 failed_count=0 skipped_count=0
	local query packages status

	require_command curl
	require_command jq

	while [[ $# -gt 0 ]]; do
		case "$1" in
		--limit)
			if [[ ! "${2:-}" =~ ^[0-9]+$ ]]; then
				echo "error: --limit requires a non-negative integer" >&2
				exit 1
			fi
			limit="$2"
			shift 2
			;;
		*)
			echo "error: unknown option '$1'" >&2
			exit 1
			;;
		esac
	done

	query="SELECT pkgname, version, upstream_type, upstream_id
		FROM packages
		WHERE upstream_type IS NOT NULL
		  AND upstream_id IS NOT NULL
		ORDER BY pkgname"

	if [[ -n "${limit}" ]]; then
		query="${query} LIMIT ${limit}"
	fi

	echo "Checking upstream versions..."

	packages="$(db_query --command="${query}")"
	while IFS='|' read -r pkgname version upstream_type upstream_id; do
		[[ -n "${pkgname}" ]] || continue
		if latest_version="$(resolve_upstream_latest "${upstream_type}" "${upstream_id}")"; then
			checked_count=$((checked_count + 1))
		else
			status=$?
			if [[ "${status}" -ne 1 ]]; then
				return "${status}"
			fi
			update_package_check "${pkgname}" "" "failed to fetch upstream version"
			failed_count=$((failed_count + 1))
			continue
		fi

		if version_gt "${latest_version}" "${version}"; then
			update_package_check "${pkgname}" "${latest_version}" ""
			echo "${pkgname}: ${version} -> ${latest_version}"
			updated_count=$((updated_count + 1))
		else
			update_package_check "${pkgname}" "" ""
			skipped_count=$((skipped_count + 1))
		fi
	done <<<"${packages}"

	echo "Done. Checked ${checked_count}, updates found ${updated_count}, up to date ${skipped_count}, failed ${failed_count}."
}

main() {
	local command="${1:-}"

	case "${command}" in
	scan)
		require_command psql
		scan_repo
		;;
	check)
		require_command psql
		shift
		check_versions "$@"
		;;
	"" | -h | --help | help)
		usage
		;;
	*)
		echo "error: unknown command '${command}'" >&2
		usage >&2
		exit 1
		;;
	esac
}

main "$@"
