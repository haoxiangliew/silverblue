#!/usr/bin/bash

set -euo pipefail
shopt -s inherit_errexit

: "${IMAGE:?}"
: "${PLATFORM_MANIFESTS:?}"
: "${SYFT:?}"
: "${RUNNER_TEMP:?}"
: "${GITHUB_OUTPUT:?}"

scripts="$(dirname "${BASH_SOURCE[0]}")"
# BuildKit's Syft scanner also enables the SBOM cataloger.
catalogers=+sbom-cataloger
artifact_type=application/spdx+json
annotation=io.github.haoxiangliew.silverblue.sbom.generator
generator="syft $("${SYFT}" version -o json | jq -er .version) ${catalogers}"

find_sbom() {
  local subject="$1" referrers matches candidates candidate manifest belongs status
  referrers="$(oras discover --format json --depth 1 \
    --artifact-type "${artifact_type}" "${IMAGE}@${subject}")"
  matches="$(jq -r --arg key "${annotation}" --arg generator "${generator}" '
    [.referrers[] | select(.annotations[$key] == $generator) | .digest] | join(" ")
  ' <<< "${referrers}")"
  read -ra candidates <<< "${matches}"
  for candidate in "${candidates[@]}"; do
    # The referrers index is mutable, so check the manifest it points to.
    manifest="$(oras manifest fetch "${IMAGE}@${candidate}")"
    belongs="$(jq -r --arg subject "${subject}" --arg type "${artifact_type}" \
      --arg key "${annotation}" --arg generator "${generator}" '
      .subject.digest == $subject and .artifactType == $type
        and .annotations[$key] == $generator
    ' <<< "${manifest}")"
    if [[ "${belongs}" != true ]]; then
      echo "Skipping ${candidate} because it is not the SBOM for ${subject}" >&2
      continue
    fi
    status=0
    bash "${scripts}/verify-signatures.sh" "${candidate}" || status=$?
    case "${status}" in
      0)
        echo "${candidate}"
        return
        ;;
      3) ;;
      *) return "${status}" ;;
    esac
  done
}

platform_lines="$(jq -r '.[] | "\(.digest) \(.arch)"' <<< "${PLATFORM_MANIFESTS}")"
mapfile -t platforms <<< "${platform_lines}"
sboms=()
sign_refs=()
for platform in "${platforms[@]}"; do
  read -r subject arch <<< "${platform}"
  sbom_digest="$(find_sbom "${subject}")"
  if [[ -z "${sbom_digest}" ]]; then
    sbom="${RUNNER_TEMP}/sbom-${arch}.spdx.json"
    "${SYFT}" scan "registry:${IMAGE}@${subject}" \
      --select-catalogers "${catalogers}" \
      -o "spdx-json=${sbom}"
    attached="$(
      cd "${RUNNER_TEMP}"
      oras attach --format json \
        --artifact-type "${artifact_type}" \
        --annotation "${annotation}=${generator}" \
        "${IMAGE}@${subject}" \
        "$(basename "${sbom}"):${artifact_type}"
    )"
    sbom_digest="$(jq -er .digest <<< "${attached}")"
    rm -f "${sbom}"
    sign_refs+=("${IMAGE}@${sbom_digest}")
  fi
  sboms+=("$(jq -nc --arg arch "${arch}" --arg digest "${sbom_digest}" '{$arch, $digest}')")
done
echo "sign_refs=${sign_refs[*]}" >> "${GITHUB_OUTPUT}"
echo "sboms=$(printf '%s\n' "${sboms[@]}" | jq -sc .)" >> "${GITHUB_OUTPUT}"
