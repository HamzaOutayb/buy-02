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
pipeline is `nexus:8012`. The Docker-in-Docker daemon trusts this HTTP registry
as an insecure registry. The current numeric image version is stored in
`/var/jenkins_home/image-version.txt` in Jenkins' persistent `jenkins_home`
volume. If that file does not exist, the pipeline initializes it from
[`jenkins/image-version.txt`](../jenkins/image-version.txt) in the checkout.
It increments the persistent value for each publish and uses the same tag for
all six images; `latest` remains a local deployment alias and is not pushed to
Nexus. The seed file starts at `0` for a new registry; before switching an
existing registry, set it to the highest numeric tag already published. The
counter survives Jenkins container restarts as long as its named volume is
preserved.

### Publish a Docker image

The following example builds and pushes the `userService` image. The pipeline
reads and increments the version file (starting at `1`) while holding a Jenkins
lock that serializes publishing across branches.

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

Use the numeric tag printed in the Jenkins build log to retrieve a published
image. Jenkins does not push `latest`; deployment creates that alias locally.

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

The `10` tag is an example version; use a tag that exists in
`docker-hosted`. The Nexus components view shows the images and tags stored in
the repository.

![Docker components in Nexus](components.png)

### Docker Hub proxy and pull-through behavior

The Docker-in-Docker daemon used by Jenkins is configured with
`nexus:8011` as its Docker registry mirror. Configure this connector for the
`docker-proxy` repository, and configure that proxy to target Docker Hub.
Docker Hub image references in Dockerfiles and Compose files can remain
unqualified (for example, `maven:3.9-eclipse-temurin-17`): their pulls go
through Nexus, which fetches and caches a missing image from Docker Hub.
Port `8012` remains the hosted push endpoint.

The `docker-group` repository should include both `docker-hosted` and
`docker-proxy`. Its connector on port `8013` is available for explicitly
addressed pulls, for example:

```bash
docker pull nexus:8013/library/maven:3.9-eclipse-temurin-17
```

The mirror only applies to pulls made by the Jenkins Docker-in-Docker daemon.
It does not configure the separate Docker daemon used to start the Jenkins
Compose stack itself.

## Jenkins CI/CD publishing workflow

The multibranch job runs [`jenkins/Jenkinsfile`](./jenkins/Jenkinsfile). Its
pipeline:

1. Checks out the source and runs frontend and backend tests.
2. Runs SonarQube analysis for each backend service and checks its quality
   gate.
3. Runs Maven `clean deploy` for each backend service using
   `jenkins/settings.xml`. Snapshot artifacts go to `maven-snapshots`;
   release versions go to `maven-releases`.
4. Builds the six backend images, pulling their base images through the Nexus
   Docker proxy, then logs in to `nexus:8012` and pushes each to
   `docker-hosted` with the next shared numeric tag. Image names use the
   lowercase service directory, for example
   `nexus:8012/buy-02/userservice:10`.
5. Runs `jenkins/deploy.sh`; Docker Hub images used by its Compose deployment
   are also pulled through the Nexus proxy.

At present, `deploy.sh` builds backend and frontend images locally and starts
those locally built images; it does not deploy the just-pushed Nexus tags.
The deployment uses the same `DOCKER_IMAGE_VERSION` for its local build and
tags those images `latest` locally, without pushing that mutable tag.
The planned CD change is to make the Compose image references match the
pipeline's Nexus paths, pull the selected numeric tags, and start the
services without rebuilding, for example:

```bash
docker compose -f backend/docker-compose.yml pull
docker compose -f backend/docker-compose.yml up -d --no-build
```

Before switching to this approach, align each Compose image name with the
published image name and pass the same immutable numeric tag to both operations.
The current pipeline publishes six backend images but does not publish the
frontend image; the frontend must also be published to Nexus or remain a
separate local build in the deployment flow.