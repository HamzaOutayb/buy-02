# Nexus Repository Manager

This document describes the Nexus setup used by the Buy-02 Jenkins pipeline,
how to publish and retrieve Maven and Docker artifacts, and the planned
pull-based deployment flow. The screenshots below are from this Nexus
installation.

## Nexus setup

Nexus runs as a service in [`jenkins/docker-compose.yaml`](./jenkins/docker-compose.yaml)
with persistent data in the `nexus-data` volume. Start Nexus from the
repository root:

```bash
docker compose -f jenkins/docker-compose.yaml up -d nexus
```

On the first start, get the initial administrator password, then sign in to
Nexus at <http://localhost:8099> and change it:

```bash
docker exec -it nexus cat /nexus-data/admin.password
```

The host port `8099` maps to Nexus web and Maven port `8081`. Jenkins uses the
Compose-network address `http://nexus:8081`; use that internal URL for
repository URLs in Jenkins configuration.

![Nexus dashboard](dashboard.png)

### Repositories

The configured repositories include:

| Repository | Format and type | Purpose |
|---|---|---|
| `maven-central` | Maven proxy | Caches dependencies from Maven Central |
| `maven-hosted` | Maven hosted | Stores hosted Maven artifacts |
| `maven-releases` | Maven hosted | Receives release versions from the service POMs |
| `maven-snapshots` | Maven hosted | Receives snapshot versions from the service POMs |
| `maven-public` | Maven group | Maven dependency endpoint used by Jenkins |
| `docker-proxy` | Docker proxy | Proxies and caches Docker Hub images |
| `docker-hosted` | Docker hosted | Receives images published by Jenkins |
| `docker-group` | Docker group | Pull endpoint combining hosted and proxy repositories |

Configure `maven-public` to include the Maven hosted repositories and
`maven-central`. Configure `docker-group` to include `docker-hosted` and
`docker-proxy`. The Docker proxy should target Docker Hub. Select a
deployment policy for hosted Maven repositories that prevents accidental
redeployment of release versions.

![Nexus repository list](repository.png)

### Jenkins user and role

The Nexus local user `jenkins` is assigned the user-managed deployment role
(shown as **Deployment Role**, ID `nx-deployment`). Grant this role the
required read privileges and the add/edit/delete privileges for the Maven and
Docker repositories Jenkins publishes to. For pulls, grant read access to the
relevant group or proxy repositories as well. Keep the Nexus administrator
account out of Jenkins credentials.

![Nexus deployment role](roles.png)

![Nexus Jenkins user](users.png)

The local authentication realm is enabled for local Nexus users:

![Nexus active realms](realms.png)

## Maven integration

Each backend service POM declares hosted deployment targets:

```xml
<distributionManagement>
    <repository>
        <id>nexus-releases</id>
        <url>http://nexus:8081/repository/maven-releases/</url>
    </repository>
    <snapshotRepository>
        <id>nexus-snapshots</id>
        <url>http://nexus:8081/repository/maven-snapshots/</url>
    </snapshotRepository>
</distributionManagement>
```

All current service versions end in `-SNAPSHOT`, so Maven deploys them to
`maven-snapshots`. A non-snapshot version deploys to `maven-releases`.

[`jenkins/settings.xml`](./jenkins/settings.xml) mirrors dependency requests
through `maven-public` and supplies credentials for the server IDs
`nexus`, `nexus-releases`, and `nexus-snapshots` from the
`NEXUS_USERNAME` and `NEXUS_PASSWORD` environment variables. Jenkins provides
these variables through its `nexus-credentials` credential. Do not put
passwords in the POM or commit them to source control.

Run the following from the Jenkins agent or another shell on the Compose
network, where `nexus` resolves to the Nexus container. The example uses
`userService`; apply the same command to another backend service as needed.

### Deploy a Maven artifact

```bash
cd backend/userService
./mvnw -B -ntp \
  -s ../../jenkins/settings.xml \
  clean deploy -DskipTests
```

This publishes the service JAR and Maven metadata to the snapshot repository.
For routine CI builds, leave tests enabled in the earlier test stage; the
pipeline uses `-DskipTests` on its deploy step after tests have already run.

### Retrieve a Maven artifact

Use Maven's dependency plugin to resolve the snapshot through the configured
`maven-public` mirror:

```bash
cd backend/userService
./mvnw -B -ntp \
  -s ../../jenkins/settings.xml \
  org.apache.maven.plugins:maven-dependency-plugin:3.8.1:get \
  -Dartifact=com.user:userService:0.0.1-SNAPSHOT \
  -Dtransitive=false
```

The artifact is downloaded into the local Maven repository (`~/.m2/repository`)
and can also be browsed in Nexus under `maven-snapshots`. These commands use
the internal `nexus:8081` hostname; from a machine outside the Compose network,
use a local Maven settings file with a Nexus URL reachable from that machine.

## Docker integration

The Jenkins pipeline pushes images directly to the `docker-hosted` repository
through its connector on port `8012`. The registry address used by the
pipeline is `nexus:8012`. The Docker-in-Docker daemon is configured to trust
this HTTP registry as an insecure registry. The hosted repository can reject
overwrites; therefore, CI publishes immutable build-number tags rather than
overwriting `latest`.

### Publish a Docker image

The following example builds and pushes the `userService` image. The pipeline
uses the Jenkins build number as its tag.

```bash
export NEXUS_USERNAME=jenkins
# Provide NEXUS_PASSWORD from a secret store or Jenkins credential.

printf '%s' "$NEXUS_PASSWORD" |
  docker login nexus:8012 \
    --username "$NEXUS_USERNAME" \
    --password-stdin

docker build \
  --file backend/userService/Dockerfile \
  --tag nexus:8012/buy-02/userservice:manual \
  backend/userService

docker push nexus:8012/buy-02/userservice:manual
docker logout nexus:8012
```

Use the unique build-number tag for deployments. Jenkins does not publish
`latest`; if you need that mutable alias, enable redeployment in the
`docker-hosted` repository and add a separate `latest` push.

### Retrieve an image from Nexus

Authenticate to the hosted registry and pull a tag previously published by
Jenkins:

```bash
printf '%s' "$NEXUS_PASSWORD" |
  docker login nexus:8012 \
    --username "$NEXUS_USERNAME" \
    --password-stdin

docker pull nexus:8012/buy-02/userservice:10
```

The `10` tag is an example build number; use a tag that exists in
`docker-hosted`. The Nexus components view shows the images and tags stored in
the repository.

![Docker components in Nexus](components.png)

### Docker Hub proxy and pull-through behavior

For base images or other upstream images, use the connector for `docker-group`
and configure that group with both `docker-hosted` and `docker-proxy`. The
proxy repository must point to Docker Hub. Use a separate connector port for
the group; `8012` is reserved for the hosted push endpoint in this setup.

For example, after configuring the group connector, a pull can use its
connector port:

```bash
docker pull nexus:<DOCKER_GROUP_PORT>/library/maven:3.9-eclipse-temurin-17
```

When the requested image is not in the hosted repository or proxy cache,
Nexus's Docker proxy fetches it from Docker Hub and caches it. The fallback is
performed by the Nexus proxy/group, not by Docker automatically retrying
Docker Hub after a failed request to the hosted-only `nexus:8012` endpoint.

The current service Dockerfiles still name their build images directly (for
example, `maven:3.9-eclipse-temurin-17`). Updating each Dockerfile to use the
Nexus Docker-group endpoint is a follow-up; until then, their base-image pulls
do not go through the Nexus proxy. Use the actual connector port and image
path configured for `docker-group` when making that change.

## Jenkins CI/CD publishing workflow

The multibranch job runs [`jenkins/Jenkinsfile`](./jenkins/Jenkinsfile). Its
pipeline:

1. Checks out the source and runs frontend and backend tests.
2. Runs SonarQube analysis for each backend service and checks its quality
   gate.
3. Runs Maven `clean deploy` for each backend service using
   `jenkins/settings.xml`. Snapshot artifacts go to `maven-snapshots`;
   release versions go to `maven-releases`.
4. Logs in to `nexus:8012`, builds the six backend images, and pushes each to
   `docker-hosted` with its Jenkins build-number tag. Image names use the
   lowercase service directory, for example
   `nexus:8012/buy-02/userservice:10`.
5. Runs `jenkins/deploy.sh`.

At present, `deploy.sh` builds backend and frontend images locally and starts
those locally built images; it does not deploy the just-pushed Nexus tags.
The planned CD change is to make the Compose image references match the
pipeline's Nexus paths, pull the selected build-number tags, and start the
services without rebuilding, for example:

```bash
docker compose -f backend/docker-compose.yml pull
docker compose -f backend/docker-compose.yml up -d --no-build
```

Before switching to this approach, align each Compose image name with the
published image name and pass the same immutable build tag to both operations.
The current pipeline publishes six backend images but does not publish the
frontend image; the frontend must also be published to Nexus or remain a
separate local build in the deployment flow.