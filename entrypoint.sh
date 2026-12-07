#!/bin/bash
set -euo pipefail
# Unmatched globs expand to nothing instead of the literal pattern, so the
# artifact_*.jq / resource_*.jq loops below simply skip when no files match.
shopt -s nullglob

# Define colors
RED='\033[0;31m'
YELLOW='\033[0;33m'
GREEN='\033[0;32m'
NC='\033[0m' # No Color (reset)

entrypoint_dir="/massdriver"

params_path="$entrypoint_dir/params.json"
connections_path="$entrypoint_dir/connections.json"
config_path="$entrypoint_dir/config.json"
envs_path="$entrypoint_dir/envs.json"
secrets_path="$entrypoint_dir/secrets.json"

# Utility function for extracting JSON booleans with default values (since jq "//" doesn't work for properly for booleans)
jq_bool_default() {
  local query="${1:-}"
  local default="${2:-}"
  local data="${3:-}"

  if [ -z "$query" ] || [ -z "$default" ] || [ -z "$data" ]; then
    echo -e "${RED}jq_bool_default: missing argument(s)${NC}"
    exit 1
  fi
  
  jq -r "if $query == null then $default else $query end" "$data"
}
# Utility function for creating an attestation. An attestation that can't be
# created never fails the deployment.
attest() {
    if ! xo attestation "$@"; then
        echo -e "${YELLOW}Warning: could not create the $1 attestation. Continuing.${NC}"
    fi
}

# Utility function for evaluating Checkov policies
evaluate_checkov() {
    if [ "$checkov_enabled" = "true" ]; then
        echo "Evaluating Checkov policies..."

        # The compliance attestation reads a full JSON report, which --quiet would
        # cut down to failed checks, so it gets a run of its own.
        if checkov -d . --framework helm --var-file params_values.yaml --var-file connections_values.yaml --var-file envs_values.yaml --var-file secrets_values.yaml --soft-fail -o json > checkov.json; then
            attest compliance --format checkov --input checkov.json
        else
            echo -e "${YELLOW}Warning: could not run Checkov for the compliance attestation. Continuing.${NC}"
        fi

        checkov_flags=()

        if [ "$checkov_quiet" = "true" ]; then
            checkov_flags+=(--quiet)
        fi
        if [ "$checkov_halt_on_failure" = "false" ]; then
            checkov_flags+=(--soft-fail)
        fi

        checkov -d . --framework helm --var-file params_values.yaml --var-file connections_values.yaml --var-file envs_values.yaml --var-file secrets_values.yaml "${checkov_flags[@]}"
    fi
}

# Extract provisioner configuration
name_prefix=$(jq -r '.md_metadata.name_prefix' "$params_path")
release_name=$(jq -r --arg name_prefix "$name_prefix" '.release_name // $name_prefix' "$config_path")
namespace=$(jq -r '.namespace // "default"' "$config_path")
debug=$(jq_bool_default '.debug' false "$config_path")
timeout=$(jq -r '.timeout // empty' "$config_path")
wait=$(jq_bool_default '.wait' true "$config_path")
wait_for_jobs=$(jq_bool_default '.wait_for_jobs' true "$config_path")
skip_crds=$(jq_bool_default '.skip_crds' false "$config_path")

# Extract Checkov configuration
checkov_enabled=$(jq_bool_default '.checkov.enable' true "$config_path")
checkov_quiet=$(jq_bool_default '.checkov.quiet' true "$config_path")
checkov_halt_on_failure=$(jq_bool_default '.checkov.halt_on_failure' false "$config_path")

# Extract remote chart configuration
chart_repo=$(jq -r '.chart.repo // empty' "$config_path")
chart_name=$(jq -r '.chart.name // empty' "$config_path")
chart_version=$(jq -r '.chart.version // empty' "$config_path")
chart_oci=$(jq -r '.chart.oci // empty' "$config_path")

# ---------------------------------------------------------------------------
# Kubernetes authentication
#
# Token auth is resolved from the kubernetes_cluster connection's
# `authentication` block, with config.kubernetes_cluster overlaid on top per
# field. This gives a "connection default, config override" model: provide the
# whole credential through the connection, override a single field, or remap a
# differently-shaped resource type entirely through config.
#
# Field resolution (config overlays the connection per-field via deep merge):
#   1. config.kubernetes_cluster.authentication            (override, top-level)
#   2. connections.kubernetes_cluster.authentication       (connection, top-level) } first
#   3. connections.kubernetes_cluster.data.authentication  (legacy conn, .data)    } found
#
# The `.data` sub-block fallback is only honored on the connection side for
# backwards compatibility; config overrides use the canonical top-level shape.
# ---------------------------------------------------------------------------

auth=$(jq -s '
    (.[1].kubernetes_cluster.authentication // .[1].kubernetes_cluster.data.authentication // {}) as $conn
  | (.[0].kubernetes_cluster.authentication // {})                                            as $cfg
  | $conn * $cfg
' "$config_path" "$connections_path")

k8s_apiserver=$(echo "$auth" | jq -r '.cluster.server // empty')
k8s_token=$(echo "$auth" | jq -r '.user.token // empty')
k8s_cacert_file="${entrypoint_dir}/ca_cert.pem"
echo "$auth" | jq -r '.cluster."certificate-authority-data" // empty' | base64 -d > "$k8s_cacert_file"

if [ -z "$k8s_apiserver" ]; then
  echo -e "${RED}Error: Missing required field \"server\" in kubernetes credentials. Please refer to the provisioner documentation for specifying kubernetes credentials.${NC}"
  exit 1
fi
if [ -z "$k8s_token" ]; then
  echo -e "${RED}Error: Missing required field \"token\" in kubernetes credentials. Please refer to the provisioner documentation for specifying kubernetes credentials.${NC}"
  exit 1
fi
if [ ! -s "$k8s_cacert_file" ]; then
    echo -e "${RED}Error: Missing required field \"certificate-authority-data\" in kubernetes credentials. Please refer to the provisioner documentation for specifying kubernetes credentials.${NC}"
    exit 1
fi

cd "bundle/$MASSDRIVER_STEP_PATH"

# Determine chart type and set up chart reference
chart_type="local"
chart_reference="."

# OCI-based chart
if [ -n "$chart_oci" ]; then
    chart_type="oci"
    
    # Ensure OCI prefix
    if [[ "$chart_oci" == oci://* ]]; then
        chart_reference="$chart_oci"
    else
        chart_reference="oci://$chart_oci"
    fi
    
    if [ -n "$chart_version" ]; then
        echo "Using OCI Helm chart: $chart_reference (version $chart_version)"
    else
        echo "Using OCI Helm chart: $chart_reference (latest version)"
    fi

# Traditional HTTP(S) repository chart
elif [ -n "$chart_repo" ] && [ -n "$chart_name" ]; then
    chart_type="remote"
    
    if [ -n "$chart_version" ]; then
        echo "Using remote Helm chart: $chart_name from $chart_repo (version $chart_version)"
    else
        echo "Using remote Helm chart: $chart_name from $chart_repo (latest version)"
    fi
    
    # Add the Helm repository
    helm repo add temp-repo "$chart_repo"
    helm repo update
    
    chart_reference="temp-repo/$chart_name"

# Incomplete remote chart configuration
elif [ -n "$chart_repo" ] || [ -n "$chart_name" ]; then
    echo -e "${RED}Error: Remote chart configuration is incomplete. If specifying a remote chart, both chart.repo and chart.name must be provided. chart.version is optional.${NC}"
    echo -e "${RED}Currently specified:${NC}"
    [ -n "$chart_repo" ] && echo -e "${RED}  - chart.repo: $chart_repo${NC}" || echo -e "${RED}  - chart.repo: <missing>${NC}"
    [ -n "$chart_name" ] && echo -e "${RED}  - chart.name: $chart_name${NC}" || echo -e "${RED}  - chart.name: <missing>${NC}"
    [ -n "$chart_version" ] && echo -e "${RED}  - chart.version: $chart_version (optional)${NC}" || echo -e "${RED}  - chart.version: <not specified, will use latest>${NC}"
    exit 1

# Local chart
else
    chart_type="local"
    chart_reference="."
    echo "Using local Helm chart from current directory"
fi

# Generate connection values YAML from connections.jq or default to full JSON
if [ -f connections.jq ]; then
    jq -f connections.jq "$connections_path" | yq -p=json > connections_values.yaml
else
    yq -p=json -o=yaml < "$connections_path" > connections_values.yaml
fi

# Generate parameter values YAML from params.jq or default to full JSON
if [ -f params.jq ]; then
    jq -f params.jq "$params_path" | yq -p=json > params_values.yaml
else
    yq -p=json -o=yaml < "$params_path" > params_values.yaml
fi

# Generate envs values YAML from envs.jq or default to full JSON nested under "envs"
if [ -f envs.jq ]; then
    jq -f envs.jq "$envs_path" | yq -p=json > envs_values.yaml
else
    yq -p=json -o=yaml '{"envs": .}' < "$envs_path" > envs_values.yaml
fi

# Generate secrets values YAML from secrets.jq or default to full JSON nested under "secrets"
if [ -f secrets.jq ]; then
    jq -f secrets.jq "$secrets_path" | yq -p=json > secrets_values.yaml
else
    yq -p=json -o=yaml '{"secrets": .}' < "$secrets_path" > secrets_values.yaml
fi

# Build values files list
values_files=()

# Add static values.yaml if it exists (not for local charts which use their own)
if [ -f values.yaml ] && [ "$chart_type" != "local" ]; then
    values_files+=(-f values.yaml)
fi

values_files+=(-f connections_values.yaml -f params_values.yaml -f envs_values.yaml -f secrets_values.yaml)

# Extract helm args from config
helm_args=()

if [ "$debug" = "true" ]; then
    helm_args+=(--debug)
fi

if [ "$wait" = "true" ]; then
    helm_args+=(--wait)
fi

if [ "$wait_for_jobs" = "true" ] && [ "$MASSDRIVER_DEPLOYMENT_ACTION" != "decommission" ]; then
    helm_args+=(--wait-for-jobs)
fi

if [ -n "$timeout" ]; then
    helm_args+=(--timeout "$timeout")
fi

if [ "$skip_crds" = "true" ] && [ "$MASSDRIVER_DEPLOYMENT_ACTION" != "decommission" ]; then
    helm_args+=(--skip-crds)
fi

# Add version specification for remote and OCI charts
chart_args=()
if [ "$chart_type" != "local" ] && [ -n "$chart_version" ]; then
    chart_args+=(--version "$chart_version")
fi

# Determine Helm command based on deployment action
helm_command=()

case "$MASSDRIVER_DEPLOYMENT_ACTION" in

  plan)
    evaluate_checkov
    helm_command=(upgrade "$release_name" "$chart_reference" --dry-run --install --namespace "$namespace" --create-namespace "${values_files[@]}" "${chart_args[@]}")
    ;;

  provision)
    evaluate_checkov
    helm_command=(upgrade "$release_name" "$chart_reference" --install --namespace "$namespace" --create-namespace "${values_files[@]}" "${chart_args[@]}")
    ;;

  decommission)
    # --ignore-not-found so a missing release doesn't abort the run before the
    # resource-cleanup loop below gets a chance to delete published resources.
    helm_command=(uninstall "$release_name" --namespace "$namespace" --ignore-not-found)
    ;;

  *)
    echo -e "${RED}Error: Unsupported deployment action '$MASSDRIVER_DEPLOYMENT_ACTION'. Expected 'plan', 'provision', or 'decommission'.${NC}"
    exit 1
    ;;

esac

helm "${helm_command[@]}" "${helm_args[@]}" --kube-apiserver "$k8s_apiserver" --kube-token "$k8s_token" --kube-ca-file "$k8s_cacert_file"

# Clean up temporary repository if we added one (only for remote charts)
if [ "$chart_type" = "remote" ]; then
    helm repo remove temp-repo 2>/dev/null || true
fi

# Attest to the objects in the release. The cluster's copy of each object
# tells xo which objects are cluster-scoped, which a manifest doesn't say.
helm_version=$(helm version --template '{{.Version}}' || true)
case "$MASSDRIVER_DEPLOYMENT_ACTION" in
  provision)
    if helm --kube-apiserver "$k8s_apiserver" --kube-token "$k8s_token" --kube-ca-file "$k8s_cacert_file" get manifest "$release_name" --namespace "$namespace" > manifest.yaml; then
      objects_args=()
      if helm --kube-apiserver "$k8s_apiserver" --kube-token "$k8s_token" --kube-ca-file "$k8s_cacert_file" status "$release_name" --namespace "$namespace" -o json | jq '{kind: "List", items: [.info.resources[]?[]]}' > objects.json; then
        objects_args=(--objects objects.json)
      fi
      attest inventory --tool helm --tool-version "$helm_version" --input manifest.yaml --namespace "$namespace" "${objects_args[@]}"
    else
      echo -e "${YELLOW}Warning: could not read the release manifest for the inventory attestation. Continuing.${NC}"
    fi
    ;;

  decommission)
    # The release is gone, so the inventory is empty.
    : > manifest.yaml
    attest inventory --tool helm --tool-version "$helm_version" --input manifest.yaml --namespace "$namespace"
    ;;
esac

# Publish or delete resources based on deployment action
case "$MASSDRIVER_DEPLOYMENT_ACTION" in
  provision)
    helm --kube-apiserver "$k8s_apiserver" --kube-token "$k8s_token" --kube-ca-file "$k8s_cacert_file" get manifest "$release_name" --namespace "$namespace" | yq ea -o=json '[.]' > outputs.json
    xo resource provision -o outputs.json
    ;;

  decommission)
    xo resource decommission
    ;;
esac
