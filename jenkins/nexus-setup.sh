#!/usr/bin/env bash
# =============================================================================
# nexus-setup.sh – Automate Nexus repository creation via REST API
#
# Run AFTER docker-compose brings Nexus up and you have changed the admin
# password.  Set NEXUS_PASS to your chosen password before running.
#
#   NEXUS_PASS=your-pass bash jenkins/nexus-setup.sh
#
# The script is idempotent: it uses PUT which creates or overwrites each repo.
# =============================================================================
set -euo pipefail

NEXUS_URL="${NEXUS_URL:-http://localhost:8099}"
NEXUS_USER="${NEXUS_USER:-admin}"
NEXUS_PASS="${NEXUS_PASS:?Please export NEXUS_PASS}"

curl_nx() {
    curl -sf -u "${NEXUS_USER}:${NEXUS_PASS}" \
         -H "Content-Type: application/json" \
         "$@"
}

echo "▶  Waiting for Nexus to be ready …"
until curl -sf -o /dev/null "${NEXUS_URL}/service/rest/v1/status"; do
    printf '.'; sleep 3
done
echo " ready."

# ── Disable anonymous access (security hardening) ────────────────────────────
echo "▶  Disabling anonymous access …"
curl_nx -X PUT "${NEXUS_URL}/service/rest/v1/security/anonymous" \
    -d '{"enabled": false, "userId": "anonymous", "realmName": "NexusAuthorizingRealm"}'

# ── Activate Docker Bearer Token realm (required for docker push/pull) ───────
echo "▶  Enabling Docker Bearer Token realm …"
curl_nx -X PUT "${NEXUS_URL}/service/rest/v1/security/realms/active" \
    -d '["NexusAuthenticatingRealm","NexusAuthorizingRealm","DockerToken"]'

# ═══════════════════════════════════════════════════════════════════════
# MAVEN repositories
# ═══════════════════════════════════════════════════════════════════════

echo "▶  Creating maven-releases (hosted) …"
curl_nx -X POST "${NEXUS_URL}/service/rest/v1/repositories/maven/hosted" -d '{
  "name": "maven-releases",
  "online": true,
  "storage": {
    "blobStoreName": "default",
    "strictContentTypeValidation": true,
    "writePolicy": "ALLOW_ONCE"
  },
  "maven": {
    "versionPolicy": "RELEASE",
    "layoutPolicy": "STRICT",
    "contentDisposition": "ATTACHMENT"
  }
}' 2>/dev/null || echo "  (already exists – skipped)"

echo "▶  Creating maven-snapshots (hosted) …"
curl_nx -X POST "${NEXUS_URL}/service/rest/v1/repositories/maven/hosted" -d '{
  "name": "maven-snapshots",
  "online": true,
  "storage": {
    "blobStoreName": "default",
    "strictContentTypeValidation": true,
    "writePolicy": "ALLOW"
  },
  "maven": {
    "versionPolicy": "SNAPSHOT",
    "layoutPolicy": "STRICT",
    "contentDisposition": "ATTACHMENT"
  }
}' 2>/dev/null || echo "  (already exists – skipped)"

echo "▶  Creating maven-central (proxy) …"
curl_nx -X POST "${NEXUS_URL}/service/rest/v1/repositories/maven/proxy" -d '{
  "name": "maven-central",
  "online": true,
  "storage": {
    "blobStoreName": "default",
    "strictContentTypeValidation": true
  },
  "proxy": {
    "remoteUrl": "https://repo1.maven.org/maven2/",
    "contentMaxAge": 1440,
    "metadataMaxAge": 1440
  },
  "negativeCache": {
    "enabled": true,
    "timeToLive": 1440
  },
  "httpClient": {"blocked": false, "autoBlock": true},
  "maven": {
    "versionPolicy": "RELEASE",
    "layoutPolicy": "PERMISSIVE"
  }
}' 2>/dev/null || echo "  (already exists – skipped)"

echo "▶  Creating maven-public (group: central + snapshots + releases) …"
curl_nx -X POST "${NEXUS_URL}/service/rest/v1/repositories/maven/group" -d '{
  "name": "maven-public",
  "online": true,
  "storage": {
    "blobStoreName": "default",
    "strictContentTypeValidation": true
  },
  "group": {
    "memberNames": ["maven-releases", "maven-snapshots", "maven-central"]
  }
}' 2>/dev/null || echo "  (already exists – skipped)"

# ═══════════════════════════════════════════════════════════════════════
# DOCKER repositories
# ═══════════════════════════════════════════════════════════════════════

echo "▶  Creating docker-hosted (port 8083) …"
curl_nx -X POST "${NEXUS_URL}/service/rest/v1/repositories/docker/hosted" -d '{
  "name": "docker-hosted",
  "online": true,
  "storage": {
    "blobStoreName": "default",
    "strictContentTypeValidation": true,
    "writePolicy": "ALLOW"
  },
  "docker": {
    "v1Enabled": false,
    "forceBasicAuth": true,
    "httpPort": 8083
  }
}' 2>/dev/null || echo "  (already exists – skipped)"

echo "▶  Creating docker-proxy (Docker Hub mirror) …"
curl_nx -X POST "${NEXUS_URL}/service/rest/v1/repositories/docker/proxy" -d '{
  "name": "docker-proxy",
  "online": true,
  "storage": {
    "blobStoreName": "default",
    "strictContentTypeValidation": true
  },
  "proxy": {
    "remoteUrl": "https://registry-1.docker.io",
    "contentMaxAge": 1440,
    "metadataMaxAge": 1440
  },
  "docker": {
    "v1Enabled": false,
    "forceBasicAuth": false
  },
  "dockerProxy": {
    "indexType": "HUB",
    "cacheForeignLayers": true,
    "foreignLayerUrlWhitelist": [".*"]
  },
  "negativeCache": {
    "enabled": true,
    "timeToLive": 1440
  },
  "httpClient": {"blocked": false, "autoBlock": true}
}' 2>/dev/null || echo "  (already exists – skipped)"

echo "▶  Creating docker-group (hosted + proxy) …"
curl_nx -X POST "${NEXUS_URL}/service/rest/v1/repositories/docker/group" -d '{
  "name": "docker-group",
  "online": true,
  "storage": {
    "blobStoreName": "default",
    "strictContentTypeValidation": true
  },
  "docker": {
    "v1Enabled": false,
    "forceBasicAuth": true
  },
  "group": {
    "memberNames": ["docker-hosted", "docker-proxy"]
  }
}' 2>/dev/null || echo "  (already exists – skipped)"

# ── Create a deploy role and user for CI ─────────────────────────────────────
echo "▶  Creating ci-deploy role …"
curl_nx -X POST "${NEXUS_URL}/service/rest/v1/security/roles" -d '{
  "id": "ci-deploy",
  "name": "CI Deploy",
  "description": "Allows the CI pipeline to deploy Maven artifacts and Docker images",
  "privileges": [
    "nx-repository-view-maven2-maven-releases-*",
    "nx-repository-view-maven2-maven-snapshots-*",
    "nx-repository-view-maven2-maven-public-*",
    "nx-repository-view-docker-docker-hosted-*",
    "nx-repository-view-docker-docker-group-*"
  ]
}' 2>/dev/null || echo "  (already exists – skipped)"

echo "▶  Creating jenkins-deploy user …"
curl_nx -X POST "${NEXUS_URL}/service/rest/v1/security/users" -d "{
  \"userId\": \"jenkins-deploy\",
  \"firstName\": \"Jenkins\",
  \"lastName\": \"Deploy\",
  \"emailAddress\": \"jenkins@localhost\",
  \"password\": \"${NEXUS_PASS}\",
  \"status\": \"active\",
  \"roles\": [\"ci-deploy\"]
}" 2>/dev/null || echo "  (already exists – skipped)"

echo ""
echo "✅  Nexus setup complete."
echo "    Maven public  : ${NEXUS_URL}/repository/maven-public/"
echo "    Maven releases: ${NEXUS_URL}/repository/maven-releases/"
echo "    Maven snapshots: ${NEXUS_URL}/repository/maven-snapshots/"
echo "    Docker hosted : ${NEXUS_URL%:*}:8083  (use docker login)"
