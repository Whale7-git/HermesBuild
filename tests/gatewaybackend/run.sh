#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/../.."
build=$(mktemp -d /tmp/hermes-gateway-tests-XXXXXXXX)
trap 'rm -rf "$build"' EXIT
s=Sources/HermesShell
swiftc -warnings-as-errors -swift-version 6 -parse-as-library \
  "$s/AttachmentHistory.swift" "$s/AttachmentModels.swift" "$s/ChatCore.swift" "$s/FastJSONObject.swift" "$s/Models.swift" \
  "$s/NativeChatService.swift" "$s/HistoryLoadFailure.swift" "$s/GatewayError.swift" "$s/BackendCapabilities.swift" "$s/SessionListService.swift" "$s/SessionSearch.swift" \
  "$s/GatewayRequests.swift" "$s/ReasoningEffortPolicy.swift" "$s/GatewayDecode.swift" "$s/GatewayEventMap.swift" \
  "$s/GatewayAttachmentPaths.swift" "$s/GatewaySessionFilter.swift" "$s/GatewayModelCatalog.swift" \
  "$s/SSEFrameBudget.swift" "$s/GatewayTransport.swift" "$s/StorageScope.swift" "$s/LocalDataStorage.swift" "$s/GatewayRunStore.swift" "$s/GatewayHistoryReader.swift" \
  "$s/GatewaySessionReader.swift" "$s/GatewayBackend.swift" \
  tests/gatewaybackend/Shims.swift tests/gatewaybackend/main.swift -o "$build/test"
"$build/test"
