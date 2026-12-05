#!/bin/sh
set -eu

repo_root=$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)
cd "$repo_root"

namespace=mr-jenk
release="build-${BUILD_NUMBER:-$(date +%Y%m%d%H%M%S)}"
services='server user order product media gateway frontend'

rollback() {
    echo 'Deployment failed. Restoring previous images.'
    # Clear digest overrides so Compose selects the saved :previous tags.
    unset SERVER_IMAGE USER_IMAGE PRODUCT_IMAGE MEDIA_IMAGE ORDER_IMAGE GATEWAY_IMAGE FRONTEND_IMAGE
    export IMAGE_TAG=previous
    docker compose -p backend -f backend/docker-compose.yml up -d --no-build || true
    docker compose -p frontend -f frontend/docker-compose.yaml up -d --no-build || true
}

for service in $services; do
    if docker image inspect "$namespace/$service:latest" >/dev/null 2>&1; then
        docker tag "$namespace/$service:latest" "$namespace/$service:previous"
    fi
done

# These repository@sha256 references are the exact images recorded by the push stage.
set -a
. "$repo_root/image-digests.env"
set +a

: "${SERVER_IMAGE:?Missing SERVER_IMAGE digest}"
: "${USER_IMAGE:?Missing USER_IMAGE digest}"
: "${PRODUCT_IMAGE:?Missing PRODUCT_IMAGE digest}"
: "${MEDIA_IMAGE:?Missing MEDIA_IMAGE digest}"
: "${ORDER_IMAGE:?Missing ORDER_IMAGE digest}"
: "${GATEWAY_IMAGE:?Missing GATEWAY_IMAGE digest}"
: "${FRONTEND_IMAGE:?Missing FRONTEND_IMAGE digest}"

pull_and_tag_digest() {
    service=$1
    digest_image=$2
    # Fetch before stopping the current deployment, then keep a local rollback-friendly tag.
    docker pull "$digest_image"
    docker tag "$digest_image" "$namespace/$service:$release"
}

pull_and_tag_digest server "$SERVER_IMAGE"
pull_and_tag_digest user "$USER_IMAGE"
pull_and_tag_digest product "$PRODUCT_IMAGE"
pull_and_tag_digest media "$MEDIA_IMAGE"
pull_and_tag_digest order "$ORDER_IMAGE"
pull_and_tag_digest gateway "$GATEWAY_IMAGE"
pull_and_tag_digest frontend "$FRONTEND_IMAGE"

docker compose -p backend -f backend/docker-compose.yml down --remove-orphans
docker compose -p frontend -f frontend/docker-compose.yaml down --remove-orphans

set +e
(
    set -eu
    export IMAGE_NAMESPACE="$namespace"
    export COMPOSE_PARALLEL_LIMIT=1

    for service in $services; do
        docker tag "$namespace/$service:$release" "$namespace/$service:latest"
    done

    echo 'Starting backend containers...'
    docker compose -p backend -f backend/docker-compose.yml up -d --no-build
    echo 'Starting frontend container...'
    docker compose -p frontend -f frontend/docker-compose.yaml up -d --no-build
)
deployment_status=$?
set -e

if [ "$deployment_status" -ne 0 ]; then
    rollback
    exit "$deployment_status"
fi

echo "Deployment completed: $release"