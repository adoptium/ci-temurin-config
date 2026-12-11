#!/bin/bash
################################################################################
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#      https://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.
################################################################################
# detect-ga-tag-aarch32.sh
#
# Vendor trigger script for aarch32-jdk8u GA tag detection.
# Detects the latest GA tag on monitorRepo matching gaTagPattern (e.g.
# "jdk8u514-ga-aarch32-20261119"), resolves the commit SHA, finds the upstream
# build tag on the same commit (e.g. "jdk8u514-b01-aarch32-20261119"), expands
# buildTagPattern with it to get the exact mirror build tag (e.g.
# "{gaBuildTag}_adopt" -> "jdk8u514-b01-aarch32-20261119_adopt"), maps it to publishName via
# publishNameMap (e.g. "s/-aarch32.*//" -> "jdk8u514-b01"), and writes
# the result to $TARGET_DIR/trigger-result.json.
#
# Required env:
#   WORKSPACE                    — working directory
#   TARGET_DIR                   — directory to write trigger-result.json
#   TRIGGER_VERSION_CONFIG_FILE  — path to trigger-version-config.json
#                                  (written by TriggerScriptRunner)
#
# Optional env:
#   GITHUB_TOKEN   — PAT for authenticated git requests (rate-limit avoidance)
#   PIPELINE_ROOT  — root of ci-adoptium-pipelines checkout;
#                    falls back to WORKSPACE
#
# trigger-version-config.json fields:
#   monitorRepo      (required) — git repo to watch for GA tags (e.g. https://github.com/adoptium/aarch32-jdk8u.git)
#   version          (required) — JDK version string, e.g. "jdk8"
#   gaTagPattern     (optional) — ERE regex to match GA tags (e.g. "^jdk8u[0-9]+-ga-aarch32-[0-9]+$")
#   buildTagPattern  (optional) — exact mirror build tag name template containing "{gaBuildTag}",
#                                  replaced by the upstream build tag; not a regex.
#                                  default: "{gaBuildTag}_adopt"
#   publishNameMap   (optional) — sed expression to map tag to publish name (e.g. "s/-aarch32.*//")
#
# Outputs $TARGET_DIR/trigger-result.json:
#   {
#     "detected":       true|false,
#     "shouldTrigger":  true|false,
#     "scmRef":         "<build tag at GA commit SHA, or empty>",
#     "publishName":    "<optional publish name override>",
#     "releaseType":    "RELEASE",
#     "dedupBuildType": "NOT_ALREADY_BUILT"
#   }

set -euo pipefail

PIPELINE_LIB="${PIPELINE_ROOT:-${WORKSPACE}}/scripts/lib"
# shellcheck disable=SC1091
source "${PIPELINE_LIB}/logging-utils.sh"
# shellcheck disable=SC1091
source "${PIPELINE_LIB}/config-utils.sh"

TRIGGER_UTILS="${PIPELINE_LIB}/python-runner.sh ${PIPELINE_LIB}/trigger-utils.py"

# ---------------------------------------------------------------------------
# main
# ---------------------------------------------------------------------------
main() {
	log_section "detect-ga-tag-aarch32 — Start"

	require_env "WORKSPACE"
	require_env "TARGET_DIR"
	require_env "TRIGGER_VERSION_CONFIG_FILE"
	require_file "${TRIGGER_VERSION_CONFIG_FILE}"

	mkdir -p "${TARGET_DIR}"

	local cfg="${TRIGGER_VERSION_CONFIG_FILE}"

	local monitor_repo version
	monitor_repo=$(get_config_value "${cfg}" ".monitorRepo")
	version=$(get_config_value "${cfg}" ".version")

	local ga_tag_pattern
	if ga_tag_pattern=$(get_config_value "${cfg}" ".gaTagPattern" 2>/dev/null) &&
		[ -n "${ga_tag_pattern}" ]; then
		log_info "Using configured gaTagPattern: ${ga_tag_pattern}"
	else
		ga_tag_pattern="^jdk8u[0-9]+-ga-aarch32-[0-9]+$"
		log_info "Using default gaTagPattern: ${ga_tag_pattern}"
	fi

	local tag_placeholder='{gaBuildTag}'
	local build_tag_pattern
	if build_tag_pattern=$(get_config_value "${cfg}" ".buildTagPattern" 2>/dev/null) &&
		[ -n "${build_tag_pattern}" ]; then
		log_info "Using configured buildTagPattern: ${build_tag_pattern}"
	else
		build_tag_pattern="${tag_placeholder}_adopt"
		log_info "Using default buildTagPattern: ${build_tag_pattern}"
	fi

	if [[ "${build_tag_pattern}" != *"${tag_placeholder}"* ]]; then
		log_error "buildTagPattern '${build_tag_pattern}' must contain the '${tag_placeholder}' placeholder"
		return 1
	fi

	local publish_name_map
	publish_name_map=$(get_config_value "${cfg}" ".publishNameMap" 2>/dev/null || true)

	log_info "monitorRepo      : ${monitor_repo}"
	log_info "version          : ${version}"
	log_info "gaTagPattern     : ${ga_tag_pattern}"
	log_info "buildTagPattern  : ${build_tag_pattern}"
	[ -n "${publish_name_map}" ] && log_info "publishNameMap   : ${publish_name_map}"

	# Step 1 — find the latest GA tag on monitorRepo matching gaTagPattern
	log_info "Querying ${monitor_repo} for latest GA tag..."
	local latest_ga_tag
	latest_ga_tag=$(git ls-remote --sort=-v:refname --tags "${monitor_repo}" |
		grep -v '\^{}' |
		tr -s '\t ' ' ' | cut -d' ' -f2 | sed 's|refs/tags/||' |
		grep -E "${ga_tag_pattern}" |
		sort -V -r | head -1 | tr -d '\n') || true

	if [ -z "${latest_ga_tag}" ]; then
		log_warn "No GA tag found matching '${ga_tag_pattern}' on ${monitor_repo}"
		${TRIGGER_UTILS} write-trigger-result "${TARGET_DIR}" \
			"detected=false" "shouldTrigger=false" "scmRef=" \
			"releaseType=RELEASE" "dedupBuildType=NOT_ALREADY_BUILT"
		log_section "detect-ga-tag-aarch32 — Complete (no GA tag found)"
		return 0
	fi
	log_info "Latest GA tag: ${latest_ga_tag}"

	# Step 2 — resolve the commit SHA that the GA tag points at
	local ga_commit_sha
	ga_commit_sha=$(git ls-remote --tags "${monitor_repo}" "${latest_ga_tag}^{}" |
		tr -s '\t ' ' ' | cut -d' ' -f1 | tr -d '\n') || true

	if [ -z "${ga_commit_sha}" ]; then
		# Lightweight tag — try without the ^{} dereference
		ga_commit_sha=$(git ls-remote --tags "${monitor_repo}" "${latest_ga_tag}" |
			tr -s '\t ' ' ' | cut -d' ' -f1 | tr -d '\n') || true
	fi

	if [ -z "${ga_commit_sha}" ]; then
		log_error "Cannot resolve commit SHA for GA tag ${latest_ga_tag}"
		${TRIGGER_UTILS} write-trigger-result "${TARGET_DIR}" \
			"detected=false" "shouldTrigger=false" "scmRef=" \
			"releaseType=RELEASE" "dedupBuildType=NOT_ALREADY_BUILT"
		return 1
	fi
	log_info "GA tag commit SHA: ${ga_commit_sha}"

	# Fetch all remote tags once
	log_info "Fetching all tags from ${monitor_repo}..."
	local all_remote_tags
	all_remote_tags=$(git ls-remote --tags "${monitor_repo}") || true

	# Step 3 — find the upstream build tag sitting on the same commit as the GA tag
	# (e.g. GA "jdk8u514-ga-aarch32-20261119" and "jdk8u514-b01-aarch32-20261119"
	# are on the same commit), then expand buildTagPattern with it to get the
	# exact mirror tag (e.g. "jdk8u514-b01-aarch32-20261119_adopt"), which must
	# exist on monitorRepo.
	# Collect all tags at the GA commit: both lightweight tags (which point
	# directly at the commit) and annotated tags (whose peeled ^{} entry points
	# at the commit). The GA tag and build tag may be of different kinds.
	local tags_at_commit
	tags_at_commit=$(echo "${all_remote_tags}" |
		grep "^${ga_commit_sha}" |
		tr -s '\t ' ' ' | cut -d' ' -f2 | sed 's|refs/tags/||' | sed 's|\^{}$||' |
		sort -u) || true

	# Upstream build tag = GA tag with "-ga-" replaced by "-b<N>-"
	# e.g. jdk8u514-ga-aarch32-20261119 -> ^jdk8u514-b[0-9]+-aarch32-20261119$
	local upstream_tag_pattern
	upstream_tag_pattern="^${latest_ga_tag%%-ga-*}-b[0-9]+-${latest_ga_tag#*-ga-}\$"

	local upstream_build_tag
	upstream_build_tag=$(printf '%s\n' "${tags_at_commit}" | grep -E "${upstream_tag_pattern}" | sort -V -r | head -1 | tr -d '\n') || true

	local scm_ref=""
	if [ -z "${upstream_build_tag}" ]; then
		log_warn "No upstream build tag matching '${upstream_tag_pattern}' found at GA commit ${ga_commit_sha}"
	else
		log_info "Upstream build tag at GA commit: ${upstream_build_tag}"
		local candidate="${build_tag_pattern//"${tag_placeholder}"/${upstream_build_tag}}"
		if printf '%s\n' "${all_remote_tags}" |
			grep -v '\^{}' |
			tr -s '\t ' ' ' | cut -d' ' -f2 | sed 's|refs/tags/||' |
			grep -xF -- "${candidate}" >/dev/null; then
			scm_ref="${candidate}"
		else
			log_warn "Mirror tag ${candidate} does not exist on ${monitor_repo}"
		fi
	fi

	if [ -z "${scm_ref}" ]; then
		log_warn "No mirror build tag found for GA tag ${latest_ga_tag}"
		${TRIGGER_UTILS} write-trigger-result "${TARGET_DIR}" \
			"detected=false" "shouldTrigger=false" "scmRef=" \
			"releaseType=RELEASE" "dedupBuildType=NOT_ALREADY_BUILT"
		log_section "detect-ga-tag-aarch32 — Complete (no mirror build tag found)"
		return 0
	fi
	log_info "Resolved scmRef: ${scm_ref}"

	local publish_name=""
	if [ -n "${publish_name_map}" ]; then
		publish_name=$(echo "${scm_ref}" | sed "${publish_name_map}")
		log_info "publishName      : ${publish_name}"
	fi

	local result_args=(
		"detected=true"
		"shouldTrigger=true"
		"scmRef=${scm_ref}"
		"releaseType=RELEASE"
		"dedupBuildType=NOT_ALREADY_BUILT"
	)
	if [ -n "${publish_name}" ]; then
		result_args+=("publishName=${publish_name}")
	fi

	${TRIGGER_UTILS} write-trigger-result "${TARGET_DIR}" "${result_args[@]}"

	log_info "trigger-result.json written to ${TARGET_DIR}"
	log_section "detect-ga-tag-aarch32 — Complete"
}

main "$@"
