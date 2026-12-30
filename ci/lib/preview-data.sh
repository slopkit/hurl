# shellcheck shell=bash
# A preview's copy of the live data (`app.previewData = "copy"`). The provisioner
# makes it; this asks for it and tells the server how old it is.

# push_copy_preview_data <app> <preview>
# Before the manifests are applied: the app must not start on an empty database.
push_copy_preview_data() {
  local app="${1:?app required}" preview="${2:?preview required}" url token fresh=false body tmp code at
  if [ -n "${PUSH_PREVIEW_KUBECONFIG:-}" ]; then
    echo "ERROR: app.previewData = \"copy\" needs the provisioner, and this preview is made with a kubeconfig of the project's own." >&2
    echo "  Set provision_url and leave kubeconfig empty: docs/guide.md#deploying-from-pile" >&2
    return 1
  fi
  if ci_fresh_data; then fresh=true; fi
  url="$(push_provision_url)" || return 1
  token="$(push_provision_token "$app")" || return 1
  body="$(jq -n --arg app "$app" --arg preview "$preview" --argjson fresh "$fresh" '{app: $app, preview: $preview, fresh: $fresh}')"

  echo ""
  if [ "$fresh" = true ]; then
    echo "--- Copying the live data of $app again: what $preview had is deleted ---"
  else
    echo "--- Live data of $app for $preview ---"
  fi
  tmp="$(mktemp)"
  if ! code="$(curl -sS -o "$tmp" -w '%{http_code}' -X POST \
    -H "Authorization: Bearer ${token}" -H 'Content-Type: application/json' \
    --data "$body" "${url}/v1/preview/data")"; then
    rm -f "$tmp"
    echo "ERROR: provisioner request /v1/preview/data failed" >&2
    return 1
  fi
  if [ "$code" = 409 ]; then
    # The branch that turns copies on is not deployed yet, so its own preview
    # cannot have one. That is no reason to have no preview.
    echo "No copy, so the preview has data of its own: $(jq -r '.error // empty' "$tmp" | tail -n 1)" >&2
    rm -f "$tmp"
    return 0
  fi
  if [ "$code" != 200 ]; then
    echo "ERROR: provisioner /v1/preview/data returned HTTP ${code}: $(cat "$tmp")" >&2
    rm -f "$tmp"
    return 1
  fi
  jq -r '
    if .kept and .copied_at then "The preview keeps its copy from \(.copied_at)."
    elif .kept then "The preview keeps the data it has from before copies were on. Ask for a fresh copy to replace it."
    else "Copied: \([(.postgres // empty | "Postgres \(.bytes / 1048576 | floor) MB"), (.volumes[] | "\(.claim) \(.bytes / 1048576 | floor) MB")] | join(", ")), as of \(.copied_at)."
    end' "$tmp"
  at="$(jq -r '.copied_at // "never"' "$tmp")"
  rm -f "$tmp"
  ci_report_data "$at"
}
