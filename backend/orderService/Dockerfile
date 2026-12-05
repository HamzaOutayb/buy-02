ARG NEXUS_DOCKER_PROXY=localhost:8084
FROM ${NEXUS_DOCKER_PROXY}/library/maven:3.9-eclipse-temurin-17 AS build

WORKDIR /app
COPY pom.xml .
COPY src ./src

RUN mvn clean package -DskipTests

FROM ${NEXUS_DOCKER_PROXY}/library/eclipse-temurin:17-jre

WORKDIR /app
COPY --from=build /app/target/*.jar app.jar

ENTRYPOINT ["java", "-jar", "app.jar"]
