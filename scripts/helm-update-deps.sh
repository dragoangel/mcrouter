#!/usr/bin/env bash
# Update the chart's external dependencies to the latest stable registry tags.
set -euo pipefail

chart=charts/mcrouter/Chart.yaml
values=charts/mcrouter/values.yaml
semver='^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$'
tmp="$(mktemp -d)"
trap 'rm -f "$tmp/headers" "$tmp/body"; rmdir "$tmp"' EXIT

chart_tags() {
  local url='https://hub.docker.com/v2/namespaces/cloudpirates/repositories/memcached/tags?page_size=100'
  local response
  while [[ -n "$url" ]]; do
    response="$(curl -fsSL "$url")" || return 1
    jq -er '.results | .[].name' <<< "$response" || return 1
    url="$(jq -er '.next // ""' <<< "$response")" || return 1
    if [[ -n "$url" && "$url" != https://hub.docker.com/v2/namespaces/cloudpirates/repositories/memcached/tags\?* ]]; then
      echo "Unexpected Docker Hub pagination URL: $url" >&2
      return 1
    fi
  done
}

exporter_tags() {
  local url='https://ghcr.io/v2/dev25/mcrouter_exporter/tags/list?n=100'
  local token next
  token="$(curl -fsSL 'https://ghcr.io/token?scope=repository%3Adev25%2Fmcrouter_exporter%3Apull' | jq -er '.token')" || return 1
  while [[ -n "$url" ]]; do
    curl -fsSL -H "Authorization: Bearer $token" -D "$tmp/headers" -o "$tmp/body" "$url" || return 1
    jq -er '.tags[]' "$tmp/body" || return 1
    next="$(sed -nE 's/^[Ll]ink: *<([^>]*)>; *rel="next".*/\1/p' "$tmp/headers" | tr -d '\r')"
    if [[ -n "$next" && "$next" != /v2/dev25/mcrouter_exporter/tags/list\?* ]]; then
      echo "Unexpected GHCR pagination URL: $next" >&2
      return 1
    fi
    url="${next:+https://ghcr.io$next}"
  done
}

latest_stable() {
  local current="$1" tags="$2"
  [[ "$current" =~ $semver ]] || { echo "Invalid current version: $current" >&2; return 1; }
  local latest
  latest="$(printf '%s\n' "$tags" | grep -E "$semver" | sort -V | tail -n 1)"
  [[ -n "$latest" ]] || { echo "No stable versions found" >&2; return 1; }
  printf '%s\n%s\n' "$current" "$latest" | sort -V | tail -n 1
}

current_chart="$(yq -r '.dependencies[] | select(.name == "memcached") | .version' "$chart")"
current_exporter="$(yq -r '.metrics.image.tag' "$values")"
available_chart="$(chart_tags)"
available_exporter="$(exporter_tags)"
latest_chart="$(latest_stable "$current_chart" "$available_chart")"
latest_exporter="$(latest_stable "$current_exporter" "$available_exporter")"
echo "memcached chart: $current_chart -> $latest_chart"
echo "mcrouter exporter: $current_exporter -> $latest_exporter"

if [[ "$latest_chart" == "$current_chart" && "$latest_exporter" == "$current_exporter" ]]; then
  {
    echo "changed=false"
    echo "chart=$latest_chart"
    echo "exporter=$latest_exporter"
  } >> "$GITHUB_OUTPUT"
  exit 0
fi

if [[ "$latest_chart" != "$current_chart" ]]; then
  sed -i "/^  - name: memcached$/,/^    condition:/ s/^    version:.*/    version: $latest_chart/" "$chart"
  [[ "$(yq -r '.dependencies[] | select(.name == "memcached") | .version' "$chart")" == "$latest_chart" ]]
  helm dependency update charts/mcrouter
fi

if [[ "$latest_exporter" != "$current_exporter" ]]; then
  sed -i "/^metrics:/,/^memcached:/ s/^    tag: .*/    tag: \"$latest_exporter\"/" "$values"
  [[ "$(yq -r '.metrics.image.tag' "$values")" == "$latest_exporter" ]]
  sed -i "s#\\(image: ghcr.io/dev25/mcrouter_exporter:\\).*#\\1$latest_exporter#" "$chart"
  grep -Fx "      image: ghcr.io/dev25/mcrouter_exporter:$latest_exporter" "$chart" >/dev/null
fi

version="$(sed -n 's/^version: *//p' "$chart")"
[[ "$version" =~ $semver ]] || { echo "Invalid chart version: $version" >&2; exit 1; }
IFS=. read -r major minor patch <<< "$version"
sed -i "s/^version:.*/version: ${major}.${minor}.$((patch + 1))/" "$chart"

{
  echo "changed=true"
  echo "chart=$latest_chart"
  echo "exporter=$latest_exporter"
} >> "$GITHUB_OUTPUT"
