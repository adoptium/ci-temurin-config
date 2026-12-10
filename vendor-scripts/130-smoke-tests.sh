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
# Temurin Smoke Tests - AQA functional/buildAndPackage tests
#
# Runs the Adoptium aqa-tests extended.functional suite using the
# temurin-build functional tests against the freshly built JDK.
#
# Required Environment Variables (set by initializeStage):
#   WORKSPACE             - Stage workspace directory
#   CONFIG_FILE           - Path to pipeline-config.json
#   INPUT_ARTIFACTS_DIR   - Directory containing the built JDK artifact(s)
#   BUILD_NUMBER          - Build number
#
# Stage-specific Environment Variables:
#   TARGET_DIR            - Directory for test results output

set -euo pipefail

# ---------------------------------------------------------------------------
# Resolve script directory to find shared lib utilities from ci-adoptium-pipelines
# PIPELINE_ROOT: set by CI pipelines where WORKSPACE is not the location of
#   the ci-adoptium-pipelines repo. Falls back to WORKSPACE if not set.
# ---------------------------------------------------------------------------
PIPELINE_LIB="${PIPELINE_ROOT:-${WORKSPACE}}/scripts/lib"
# shellcheck disable=SC1091
source "${PIPELINE_LIB}/logging-utils.sh"
# shellcheck disable=SC1091
source "${PIPELINE_LIB}/config-utils.sh"

# ---------------------------------------------------------------------------
# Configuration
# ---------------------------------------------------------------------------
STAGE_NAME="smoke-tests"
BUILD_NUMBER="${BUILD_NUMBER:-local}"
TEMURIN_FUNCTIONAL_DIR="/test/functional"
BUILD_LIST="functional/buildAndPackage"
TARGET_SUITE="extended.functional"

main() {
	log_section "Temurin Smoke Tests (AQA ${TARGET_SUITE}) - Start"

	# -----------------------------------------------------------------------
	# Read build config
	# -----------------------------------------------------------------------
	local java_version
	local target_os
	local architecture
	local aqa_ref
	local aqa_repo_url
	local build_ref
	local build_repo_url
	java_version=$(get_config_value "${CONFIG_FILE}" ".buildConfig.JAVA_TO_BUILD")
	target_os=$(get_config_value "${CONFIG_FILE}" ".buildConfig.TARGET_OS")
	architecture=$(get_config_value "${CONFIG_FILE}" ".buildConfig.ARCHITECTURE")
	aqa_ref=$(get_config_value "${CONFIG_FILE}" ".repoDefaults.aqaRef")
	aqa_repo_url=$(get_config_value "${CONFIG_FILE}" ".repoDefaults.aqaRepoUrl")
	build_ref=$(get_config_value "${CONFIG_FILE}" ".repoDefaults.buildRef")
	build_repo_url=$(get_config_value "${CONFIG_FILE}" ".repoDefaults.buildRepoUrl")

	# Stage params take precedence; fall back to the repo defaults from
	# pipeline-config.json, then hard-coded 'master'.
	local aqa_tests_repo="${aqa_repo_url}"
	local aqa_tests_branch
	aqa_tests_branch="${AQA_REF:-${aqa_ref:-master}}"
	local aqa_ref_source="default"
	[[ -n "${AQA_REF:-}" ]] && aqa_ref_source="param"
	local temurin_build_repo="${build_repo_url}"
	local temurin_build_branch
	temurin_build_branch="${BUILD_REF:-${build_ref:-master}}"
	local build_ref_source="default"
	[[ -n "${BUILD_REF:-}" ]] && build_ref_source="param"

	# -----------------------------------------------------------------------
	# Override build repo/ref from build-metadata.json when available.
	# The 020-build stage records the *actual* ref used after any SBOM-driven
	# override, which may differ from what was supplied as a stage parameter.
	# This ensures we test against the exact source that produced the artifact.
	# -----------------------------------------------------------------------
	local build_metadata_file="${INPUT_ARTIFACTS_DIR}/build-metadata.json"
	if [[ -f "${build_metadata_file}" ]]; then
		local meta_build_ref
		local meta_build_repo_url
		meta_build_ref=$(get_config_value "${build_metadata_file}" ".buildRef" "")
		meta_build_repo_url=$(get_config_value "${build_metadata_file}" ".buildRepoUrl" "")
		if [[ -n "${meta_build_ref}" ]]; then
			temurin_build_branch="${meta_build_ref}"
			build_ref_source="build-metadata"
		fi
		if [[ -n "${meta_build_repo_url}" ]]; then
			temurin_build_repo="${meta_build_repo_url}"
		fi
	fi

	log_info "Test Configuration:"
	log_info "  Java Version     : ${java_version}"
	log_info "  Target OS        : ${target_os}"
	log_info "  Architecture     : ${architecture}"
	log_info "  AQA Suite        : ${BUILD_LIST} / ${TARGET_SUITE}"
	log_info "  AQA Repo         : ${aqa_tests_repo} (default)"
	log_info "  AQA Ref          : ${aqa_tests_branch} (${aqa_ref_source})"
	log_info "  Temurin Build    : ${temurin_build_repo} (default)"
	log_info "  Temurin Build Ref: ${temurin_build_branch} (${build_ref_source})"

	# -----------------------------------------------------------------------
	# Locate and extract the JDK artifact
	# -----------------------------------------------------------------------
	local jdk_artifact
	jdk_artifact=$(find_jdk_artifact)
	log_info "JDK artifact : ${jdk_artifact}"

	local jdk_extract_dir="${WORKSPACE}/jdk-smoke-extract"
	local test_jdk_home
	test_jdk_home=$(extract_jdk "${jdk_artifact}" "${jdk_extract_dir}" "${target_os}")
	log_info "TEST_JDK_HOME : ${test_jdk_home}"

	# -----------------------------------------------------------------------
	# Clone aqa-tests
	# -----------------------------------------------------------------------
	local aqa_dir="${WORKSPACE}/aqa-tests"
	if [[ -d "${aqa_dir}" ]]; then
		log_error "aqa-tests directory already exists: ${aqa_dir}"
		log_error "Cannot guarantee its contents — aborting. Remove it and retry."
		exit 1
	fi
	log_info "Cloning aqa-tests from ${aqa_tests_repo} @ ${aqa_tests_branch} ..."
	git clone --depth 1 --branch "${aqa_tests_branch}" "${aqa_tests_repo}" "${aqa_dir}"

	# -----------------------------------------------------------------------
	# Run get.sh to pull in temurin-build functional tests
	# -----------------------------------------------------------------------
	# get.sh --vendor_branches passes the value as `-b <branch>` to git clone, which
	# only accepts branch/tag names — not bare commit SHAs.  When the resolved ref is
	# a full 40-hex SHA (e.g. recorded by build-metadata.json after an SBOM override),
	# pass it via --vendor_shas instead so get.sh clones HEAD then checks out the SHA.
	local vendor_branch_arg=()
	local vendor_sha_arg=()
	if [[ "${temurin_build_branch}" =~ ^[0-9a-f]{40}$ ]]; then
		vendor_sha_arg=(--vendor_shas "${temurin_build_branch}")
	else
		vendor_branch_arg=(--vendor_branches "${temurin_build_branch}")
	fi

	log_section "Running aqa-tests get.sh"
	cd "${aqa_dir}"
	bash get.sh \
		--vendor_repos "${temurin_build_repo}" \
		"${vendor_branch_arg[@]+"${vendor_branch_arg[@]}"}" \
		"${vendor_sha_arg[@]+"${vendor_sha_arg[@]}"}" \
		--vendor_dirs "${TEMURIN_FUNCTIONAL_DIR}" \
		--clone_openj9 true

	# -----------------------------------------------------------------------
	# Compile and run the test suite
	# -----------------------------------------------------------------------
	log_section "Compiling TKG test suite"
	cd "${aqa_dir}/TKG"

	export BUILD_LIST="${BUILD_LIST}"
	export TEST_JDK_HOME="${test_jdk_home}"

	# Diagnostics: TKG sets JAVA_HOME=TEST_JDK_HOME and runs ant, which launches
	# ${JAVA_HOME}/bin/java.  A NoSuchFieldError (e.g. isStaticMain) here means a
	# launcher/libjli from a different JDK is being picked up.
	log_info "Diagnostics before 'make compile':"
	log_info "  PATH            : ${PATH}"
	log_info "  JAVA_HOME       : ${JAVA_HOME:-<unset>}"
	log_info "  LD_LIBRARY_PATH : ${LD_LIBRARY_PATH:-<unset>}"
	log_info "  ANT_HOME        : ${ANT_HOME:-<unset>}"
	log_info "  ant             : $(command -v ant || echo '<not found>')"
	log_info "  java on PATH    : $(command -v java || echo '<not found>')"
	"${test_jdk_home}/bin/java" -version 2>&1 || log_warn "TEST_JDK_HOME java -version failed"
	ls -la "${HOME}/.antrc" "${HOME}/.ant/ant.conf" /etc/ant.conf /etc/antrc 2>&1 || true

	make compile

	log_section "Running ${TARGET_SUITE}"
	local test_exit_code=0
	make "_${TARGET_SUITE}" || test_exit_code=$?

	# -----------------------------------------------------------------------
	# Collect results
	# -----------------------------------------------------------------------
	log_section "Collecting test results"
	collect_results "${aqa_dir}" "${test_exit_code}"

	if [[ ${test_exit_code} -eq 0 ]]; then
		log_section "Temurin Smoke Tests - PASSED"
	else
		log_section "Temurin Smoke Tests - FAILED (exit code: ${test_exit_code})"
	fi

	exit ${test_exit_code}
}

# ---------------------------------------------------------------------------
# Find the main JDK image tarball/zip in INPUT_ARTIFACTS_DIR/BUILD_OUTPUT_DIR
# ---------------------------------------------------------------------------
find_jdk_artifact() {
	# Prefer the JDK image (pattern: *jdk_*.tar.gz or *jdk_*.zip)
	# Exclude jre/testimage/debugimage/static-libs variants
	# BUILD_OUTPUT_DIR is injected by the pipeline from stage-constants.properties.
	local artifacts_dir="${INPUT_ARTIFACTS_DIR}/${BUILD_OUTPUT_DIR}"
	local artifact
	artifact=$(find "${artifacts_dir}" \
		\( -name "*jdk_*.tar.gz" -o -name "*jdk_*.zip" \) \
		! -name "*jre_*" \
		! -name "*testimage*" \
		! -name "*debugimage*" \
		! -name "*static-libs*" |
		sort | head -n 1)

	if [[ -z "${artifact}" ]]; then
		log_error "No JDK image artifact found in ${artifacts_dir}"
		log_error "Expected pattern: *jdk_*.tar.gz or *jdk_*.zip"
		log_error "Available files:"
		find "${artifacts_dir}" \( -name "*.tar.gz" -o -name "*.zip" \) \
			-exec basename {} \; 2>/dev/null || true
		exit 1
	fi

	echo "${artifact}"
}

# ---------------------------------------------------------------------------
# Extract the JDK artifact and return the JAVA_HOME path
# ---------------------------------------------------------------------------
extract_jdk() {
	local artifact="$1"
	local extract_dir="$2"
	local target_os="$3"

	log_info "Extracting $(basename "${artifact}") to ${extract_dir}"
	rm -rf "${extract_dir}"
	mkdir -p "${extract_dir}"

	if [[ "${artifact}" == *.tar.gz ]]; then
		tar -xzf "${artifact}" -C "${extract_dir}"
	elif [[ "${artifact}" == *.zip ]]; then
		unzip -q "${artifact}" -d "${extract_dir}"
	else
		log_error "Unsupported archive format: ${artifact}"
		exit 1
	fi

	# The tarball expands to a single top-level directory
	# (avoid find -maxdepth/-mindepth: not supported by AIX find)
	local top_dir="" entry
	for entry in "${extract_dir}"/*; do
		if [[ -d "${entry}" ]]; then
			top_dir="${entry}"
			break
		fi
	done

	if [[ -z "${top_dir}" ]]; then
		log_error "Could not find extracted JDK directory under ${extract_dir}"
		exit 1
	fi

	# macOS JDKs nest the home under Contents/Home
	if [[ "${target_os}" == "mac" && -d "${top_dir}/Contents/Home" ]]; then
		echo "${top_dir}/Contents/Home"
	else
		echo "${top_dir}"
	fi
}

# ---------------------------------------------------------------------------
# Copy TKG output and any XML/HTML reports to TARGET_DIR
# ---------------------------------------------------------------------------
collect_results() {
	local aqa_dir="$1"
	local test_exit_code="$2"

	mkdir -p "${TARGET_DIR}"

	# TKG writes results under TKG/output/
	local tkg_output="${aqa_dir}/TKG/output"
	if [[ -d "${tkg_output}" ]]; then
		cp -r "${tkg_output}/." "${TARGET_DIR}/"
		log_info "TKG results copied to ${TARGET_DIR}"
	else
		log_warn "TKG output directory not found: ${tkg_output}"
	fi

	# Write a simple summary JSON
	cat >"${TARGET_DIR}/smoke-test-summary.json" <<EOF
{
  "stage": "${STAGE_NAME}",
  "buildList": "${BUILD_LIST}",
  "targetSuite": "${TARGET_SUITE}",
  "status": $([ "${test_exit_code}" -eq 0 ] && echo '"passed"' || echo '"failed"'),
  "exitCode": ${test_exit_code},
  "timestamp": $(date +%s),
  "timestampISO": "$(date -u +%Y-%m-%dT%H:%M:%SZ)",
  "buildNumber": "${BUILD_NUMBER}"
}
EOF

	log_info "Summary written to ${TARGET_DIR}/smoke-test-summary.json"
}

# ---------------------------------------------------------------------------
# Error trap
# ---------------------------------------------------------------------------
# shellcheck disable=SC2317  # error_handler is invoked indirectly via trap
error_handler() {
	log_error "Smoke test stage failed at line $1"
	exit 1
}
trap 'error_handler ${LINENO}' ERR

main "$@"
