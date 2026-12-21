/*
 * Licensed under the Apache License, Version 2.0 (the "License");
 * you may not use this file except in compliance with the License.
 * You may obtain a copy of the License at
 *
 *      https://www.apache.org/licenses/LICENSE-2.0
 *
 * Unless required by applicable law or agreed to in writing, software
 * distributed under the License is distributed on an "AS IS" BASIS,
 * WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
 * See the License for the specific language governing permissions and
 * limitations under the License.
 */
/**
 * Temurin Vendor Implementation: 190-publish
 *
 * Triggers the downstream Temurin publish job
 * (build-scripts/release/refactor_openjdk_release_tool) with the
 * parameters derived from the current build context.
 *
 * Gate conditions (enforced in 190-publish.params.json stageCondition, but also
 * checked here for defence-in-depth):
 *   - RELEASE_TYPE must be "RELEASE" or "WEEKLY"
 *
 * Called by StageScriptRunner with the pipeline config Map as the sole argument.
 * Returns 0 on success, 1 on failure.
 */

/**
 * Entry point called by StageScriptRunner._dispatch():
 *   def script = load(found.path)
 *   exitCode = script(config) ?: EXIT_SUCCESS
 */
@SuppressWarnings('UnusedMethodParameter')
int call(Map config) {
    // ── Gate check ────────────────────────────────────────────────────────────
    String publishArtifacts = env.PUBLISH_ARTIFACTS ?: ''
    String releaseType      = env.RELEASE_TYPE      ?: ''
    String scmRef           = env.SCM_REF            ?: ''

    if (publishArtifacts.toLowerCase() != 'true') {
        echo "ℹ️  190-publish: PUBLISH_ARTIFACTS='${publishArtifacts}' is not true — skipping"
        return 0
    }
    if (!(releaseType in ['RELEASE', 'WEEKLY'])) {
        echo "ℹ️  190-publish: RELEASE_TYPE='${releaseType}' is not RELEASE or WEEKLY — skipping"
        return 0
    }

    // ── Derive publish parameters ─────────────────────────────────────────────

    // RELEASE: true only for RELEASE builds
    boolean release = (releaseType == 'RELEASE')

    boolean dryRun = (releaseType == 'RELEASE')

    // TIMESTAMP: current UTC date in the format expected by the publish job
    String timestamp = new Date().format('yyyy-MM-dd-HH-mm', TimeZone.getTimeZone('UTC'))

    // TAG: use OVERRIDE_PUBLISH_NAME when set by the trigger pipeline (it already
    // has the correct form, e.g. "jdk-21.0.5+11-ea").
    // If OVERRIDE_PUBLISH_NAME is not supplied:
    // - Fall back to deriving from SCM_REF when non-blank
    // - If SCM_REF is blank, generate the tag name as per legacy syntax: "${javaToBuild}-${timestamp}"
    //   where javaToBuild is the openjdkVersion configuration property (e.g. "jdk21u").
    String overridePublishName = env.OVERRIDE_PUBLISH_NAME?.trim() ?: ''
    String tag
    if (overridePublishName) {
        tag = overridePublishName
        echo "  Using OVERRIDE_PUBLISH_NAME: ${tag}"
    } else if (scmRef) {
        tag = scmRef.replace('_adopt', '')
        if (releaseType == 'WEEKLY') {
            tag = "${tag}-ea"
        }
        echo "  Derived TAG from SCM_REF: ${tag}"
    } else {
        String javaToBuild = config?.openjdkVersion ?: ''
        tag = "${javaToBuild}-${timestamp}"
        echo "  Derived TAG from javaToBuild: ${tag}"
    }

    // UPSTREAM job identity — standard Jenkins env vars
    String upstreamJobName   = env.JOB_NAME    ?: ''
    String upstreamJobNumber = env.BUILD_NUMBER ?: ''

    // VERSION: the release-tool repo version string (e.g. "jdk21"), matching
    // the format produced by determineReleaseToolRepoVersion() in the legacy pipeline.
    String version = env.JDK_VERSION ? "jdk${env.JDK_VERSION}" : ''

    // TARGET_OS: resolved from the pipeline config by ConfigHelper
    String targetOs = env.CONFIG_TARGET_OS ?: ''

    // ARTIFACTS_TO_COPY: comma-separated list of matching artifact basenames
    String artifactsToCopy = resolveArtifactsToCopy(targetOs)

    // ── Log resolved parameters ───────────────────────────────────────────────
    echo '=== Temurin Publish Stage ==='
    echo "  RELEASE_TYPE       : ${releaseType}"
    echo "  RELEASE            : ${release}"
    echo "  DRY_RUN            : ${dryRun}"
    echo "  TAG                : ${tag}"
    echo "  TIMESTAMP          : ${timestamp}"
    echo "  UPSTREAM_JOB_NAME  : ${upstreamJobName}"
    echo "  UPSTREAM_JOB_NUMBER: ${upstreamJobNumber}"
    echo "  VERSION            : ${version}"
    echo "  TARGET_OS          : ${targetOs}"
    echo "  ARTIFACTS_TO_COPY  : ${artifactsToCopy}"

    // ── Trigger downstream publish job ────────────────────────────────────────
    Object result = build(
        job: 'build-scripts/release/refactor_openjdk_release_tool',
        parameters: [
            booleanParam(name: 'RELEASE',              value: release),
            booleanParam(name: 'DRY_RUN',              value: dryRun),
            string(name:      'TAG',                   value: tag),
            string(name:      'TIMESTAMP',             value: timestamp),
            string(name:      'UPSTREAM_JOB_NAME',     value: upstreamJobName),
            string(name:      'UPSTREAM_JOB_NUMBER',   value: upstreamJobNumber),
            string(name:      'VERSION',               value: version),
            string(name:      'ARTIFACTS_TO_COPY',     value: artifactsToCopy),
        ],
        wait:      true,
        propagate: false
    )

    echo "Publish job result: ${result.result}"

    if (result.result != 'SUCCESS') {
        echo "❌ Publish job failed with result: ${result.result}"
        return 1
    }

    echo '✅ Publish job completed successfully'

    if (release) {
        String jenkinsUrl = env.JENKINS_URL ? "${env.JENKINS_URL.replaceAll('/+$', '')}/" : ''
        String encodedTag = URLEncoder.encode(tag, 'UTF-8')
        String encodedJobName = URLEncoder.encode(upstreamJobName, 'UTF-8')
        // Use compact glob patterns (not the full file list) in the link: an explicit
        // list makes the URL several KB long, which results in HTTP 504 from the proxy.
        String linkArtifactsToCopy = resolveArtifactsToCopyPatterns(targetOs)
        String encodedArtifactsToCopy = URLEncoder.encode(linkArtifactsToCopy, 'UTF-8')
        String releaseToolUrl = "${jenkinsUrl}job/build-scripts/job/release/job/refactor_openjdk_release_tool/parambuild?" +
            "DRY_RUN=false" +
            "&RELEASE=${release}" +
            "&VERSION=${version}" +
            "&UPSTREAM_JOB_NAME=${encodedJobName}" +
            "&UPSTREAM_JOB_NUMBER=${upstreamJobNumber}" +
            "&TAG=${encodedTag}" +
            "&ARTIFACTS_TO_COPY=${encodedArtifactsToCopy}"

        String link = "<a href='${releaseToolUrl}'>RELEASE Publish ${tag}</a>"
        currentBuild.description = (currentBuild.description ?: '') + "<br>${link}"
    }

    return 0
}

/**
 * Artifact file extensions to publish for the given target OS.
 */
List artifactExtensions(String targetOs) {
    switch (targetOs) {
        case 'windows':
            return ['.zip', '.msi', '.sha256.txt', '.json', '.sig']
        case 'mac':
            return ['.tar.gz', '.pkg', '.sha256.txt', '.json', '.sig']
        default: // linux and everything else
            return ['.tar.gz', '.sha256.txt', '.json', '.sig']
    }
}

/**
 * Build a compact ARTIFACTS_TO_COPY value using Ant glob patterns
 * (e.g. "build_output/linux/x64/temurin/OpenJDK*.tar.gz,...") rather than
 * an explicit file list. Suitable for use in a URL.
 */
String resolveArtifactsToCopyPatterns(String targetOs) {
    String buildOutputDir = env.BUILD_OUTPUT_DIR
    if (!buildOutputDir) {
        error('BUILD_OUTPUT_DIR is not set — ensure stage-constants.properties is present and loaded')
    }
    return artifactExtensions(targetOs).collect { String ext -> "${buildOutputDir}/OpenJDK*${ext}" }.join(',')
}

/**
 * Build the ARTIFACTS_TO_COPY value by listing artifact files in
 * INPUT_ARTIFACTS_DIR that match the OS-specific extensions.
 *
 * @param targetOs  The CONFIG_TARGET_OS value: "linux", "windows", or "mac"
 * @return Comma-separated list of matching artifact paths under ${BUILD_OUTPUT_DIR}
 *         beginning with "OpenJDK" (e.g. "${BUILD_OUTPUT_DIR}/OpenJDK..."), suitable
 *         for consumption as an Ant pattern filter over the upstream artifact archive.
 */
String resolveArtifactsToCopy(String targetOs) {
    List extensions = artifactExtensions(targetOs)

    String inputDir = env.INPUT_ARTIFACTS_DIR ?: env.WORKSPACE
    String buildOutputDir = env.BUILD_OUTPUT_DIR
    if (!buildOutputDir) {
        error('BUILD_OUTPUT_DIR is not set — ensure stage-constants.properties is present and loaded')
    }
    String artifactsDir = "${inputDir}/${buildOutputDir}"
    List artifacts = []
    extensions.each { String ext ->
        // Use a shell glob rather than 'find': -printf is GNU-only and -maxdepth is missing
        // from AIX find. The glob only matches direct children and works on every platform.
        String found = sh(
            script: "ls -1 '${artifactsDir}'/OpenJDK*${ext} 2>/dev/null || true",
            returnStdout: true
        ).trim()
        if (found) {
            found.split('\n').each { String path ->
                String name = path.substring(path.lastIndexOf('/') + 1)
                if (name) {
                    artifacts << "${buildOutputDir}/${name}"
                }
            }
        }
    }

    return artifacts.unique().join(',')
}

return this
