#!/usr/bin/env bash
# Warn when an Ingress host in the rendered manifest has no matching zone in
# ClusterIssuer default (spec.acme.solvers[*].selector.dnsZones).
# Requires: kubectl against the target cluster, manifest_items (apply-manifests.sh).

warn_missing_issuer_zones() {
  local manifest="$1" zones host zone ok missing=()
  [ -f "$manifest" ] || return 0
  zones="$(kubectl get clusterissuer default -o json 2>/dev/null |
    jq -r '.spec.acme.solvers[]?.selector.dnsZones[]?')" || return 0
  [ -n "$zones" ] || return 0
  while read -r host; do
    [[ "$host" == *nip.io ]] && continue
    ok=0
    for zone in $zones; do
      [[ "$host" == "$zone" || "$host" == *".$zone" ]] && ok=1
    done
    [ "$ok" = 1 ] || missing+=("$host")
  done < <(manifest_items "$manifest" | jq -r 'select(.kind == "Ingress") | .spec.rules[]?.host // empty' | sort -u)
  [ "${#missing[@]}" -gt 0 ] || return 0
  echo "WARNING: ClusterIssuer default has no dnsZones entry for: ${missing[*]}" >&2
  echo "  cert-manager Orders will fail with 'no configured challenge solvers'." >&2
  echo "  Add the root domain to dnsZones in nix-configs/kubenix/services/cluster-issuer.nix and reload the issuer." >&2
  echo "  New Cloudflare zone: SSL mode Flexible; proxied CNAMEs to flyio.wsosnowski.pl for the apex and every extraDomain." >&2
}
