#!/usr/bin/bash

set -euo pipefail
# Exit 3 means a subject has no signature. Every other failure exits 1.
trap 'exit 1' ERR

: "${IMAGE:?}"
: "${RUNNER_TEMP:?}"

(($# > 0))

repository="${IMAGE#ghcr.io/}"
token="$(curl -fsSL \
  "https://ghcr.io/token?scope=repository:${repository}:pull" | jq -er .token)"
for subject in "$@"; do
  signature_file="${RUNNER_TEMP}/cosign-signature-${subject#sha256:}.json"
  status="$(curl -sSL -o "${signature_file}" -w '%{http_code}' \
    -H "Authorization: Bearer ${token}" \
    -H "Accept: application/vnd.oci.image.manifest.v1+json" \
    -H "Accept: application/vnd.docker.distribution.manifest.v2+json" \
    "https://ghcr.io/v2/${repository}/manifests/sha256-${subject#sha256:}.sig")"
  if [[ "${status}" == 404 ]]; then
    echo "${IMAGE}@${subject} has no signature" >&2
    exit 3
  fi
  if [[ "${status}" != 200 ]]; then
    echo "Fetching the signature of ${IMAGE}@${subject} returned HTTP ${status}" >&2
    exit 1
  fi
  layer="$(jq -ce '
    first(.layers[] | select(
      .mediaType == "application/vnd.dev.cosign.simplesigning.v1+json" and
      ((.annotations["dev.cosignproject.cosign/signature"] // "") | length > 0)
    ))
  ' "${signature_file}")"
  rm -f "${signature_file}"
  payload_digest="$(jq -er .digest <<< "${layer}")"
  payload="$(curl -fsSL -H "Authorization: Bearer ${token}" \
    "https://ghcr.io/v2/${repository}/blobs/${payload_digest}")"
  jq -e --arg image "${IMAGE}" --arg subject "${subject}" '
    .critical.identity["docker-reference"] == $image and
    .critical.image["docker-manifest-digest"] == $subject and
    .critical.type == "cosign container image signature"
  ' <<< "${payload}" > /dev/null
  # Copy only these fields. A cert from the registry would replace cosign.pub.
  bundle_file="${RUNNER_TEMP}/cosign-bundle-${subject#sha256:}.json"
  jq -e '{
    base64Signature: .annotations["dev.cosignproject.cosign/signature"],
    rekorBundle: (.annotations["dev.sigstore.cosign/bundle"] | fromjson | {
      SignedEntryTimestamp,
      Payload: (.Payload | {body, integratedTime, logIndex, logID})
    })
  }' <<< "${layer}" > "${bundle_file}"
  printf '%s' "${payload}" | cosign verify-blob \
    --bundle "${bundle_file}" \
    --key cosign.pub \
    - > /dev/null
  rm -f "${bundle_file}"
done
