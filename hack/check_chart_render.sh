#!/usr/bin/env bash
# Copyright 2026 Nscale.
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#     http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.

# Each Deployment's replica count is set by <component>.replicas, the key
# deployment wrappers override. Every Deployment spreads across nodes and has
# a PodDisruptionBudget, named after it, over the same pods.
# `make lint` runs this script.
set -euo pipefail

die() { echo "FAIL: $*" >&2; exit 1; }

# Value key and Deployment name, as rendered with release name "test".
replicas=(
	server=test-server
	clusterController=test-cluster-controller
	clusterManagerController=test-cluster-manager-controller
	virtualClusterController=test-virtualcluster-controller
	monitor=test-monitor
)

out=$(helm template test charts/kubernetes)

# Concurrent API requests race over implicit cluster managers and quota, so
# the server default stays at one.
[[ "$(yq -N 'select(.kind == "Deployment" and .metadata.name == "test-server") | .spec.replicas' <<<"$out")" == 1 ]] ||
	die "expected one API server replica by default"

sets=()
for pair in "${replicas[@]}"; do
	sets+=(--set "${pair%%=*}.replicas=3")
done
scaled=$(helm template test charts/kubernetes "${sets[@]}")

[[ "$(yq -N -r 'select(.kind == "Deployment") | .metadata.name' <<<"$scaled" | wc -l)" -eq ${#replicas[@]} ]] ||
	die "expected ${#replicas[@]} Deployments; give any new one a replica value and add it here"

for pair in "${replicas[@]}"; do
	name="${pair#*=}"
	deployment=$(name="$name" yq 'select(.kind == "Deployment" and .metadata.name == strenv(name))' <<<"$scaled")
	[[ "$(yq '.spec.replicas' <<<"$deployment")" == 3 ]] || die "expected ${pair%%=*}.replicas to set $name replicas"
	app=$(yq -r '.spec.template.metadata.labels.app' <<<"$deployment")
	[[ "$(yq -o=json -I=0 '.spec.template.spec.topologySpreadConstraints[0] | [.maxSkew, .topologyKey, .whenUnsatisfiable, .labelSelector.matchLabels.app]' <<<"$deployment")" == \
		"[1,\"kubernetes.io/hostname\",\"ScheduleAnyway\",\"$app\"]" ]] ||
		die "expected $name to spread its own pods across nodes, one at a time, without blocking scheduling"
	# PDBs share the Deployment's release-scoped name, so two releases can
	# share a namespace.
	[[ "$(app="$app" yq -N -r '
		select(.kind == "PodDisruptionBudget" and .spec.selector.matchLabels.app == strenv(app)) |
		.metadata.name + " " + (.spec.maxUnavailable | tostring)
	' <<<"$scaled")" == "$name 1" ]] || die "expected a PodDisruptionBudget named $name for $name"
done

# The monitor takes its own resource settings, not the server's.
[[ "$(helm template test charts/kubernetes --set monitor.resources.limits.cpu=7 |
	yq -N 'select(.kind == "Deployment" and .metadata.name == "test-monitor") | .spec.template.spec.containers[0].resources.limits.cpu')" == 7 ]] ||
	die "expected monitor.resources to set the monitor's resources"

echo "chart render checks OK"
