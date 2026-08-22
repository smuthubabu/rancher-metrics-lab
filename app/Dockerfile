# Multi-stage: build with Maven, ship a slim JRE.
# Both stages pull multi-arch images, so this works natively on Apple Silicon.
FROM maven:3.9-eclipse-temurin-21 AS build
WORKDIR /src
# Copy the pom first so dependency resolution is cached across source edits.
COPY pom.xml .
RUN mvn -q -B dependency:go-offline
COPY src ./src
RUN mvn -q -B clean package -DskipTests

FROM eclipse-temurin:21-jre-jammy
WORKDIR /app
COPY --from=build /src/target/metrics-lab-1.0.0.jar app.jar

# Heap sized against the CONTAINER limit, not the host. Leaves ~30% for
# metaspace, thread stacks and direct buffers - see guide Step 2.
ENV JAVA_TOOL_OPTIONS="-XX:MaxRAMPercentage=70 -XX:InitialRAMPercentage=50 -XX:+UseG1GC -XX:+HeapDumpOnOutOfMemoryError -XX:HeapDumpPath=/tmp"

EXPOSE 8080 8081
ENTRYPOINT ["java", "-jar", "/app/app.jar"]
