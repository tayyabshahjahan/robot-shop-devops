#
# Build
#
# The original used debian:10 + apt-get maven (Debian 10 repos are gone) and an
# openjdk:8-jdk runtime (the openjdk image was removed from Docker Hub).
# Eclipse Temurin is the maintained successor. Java 21 (current LTS) because the
# app is on Spring Boot 4, which needs Java 17+; Spring Boot 2.3 on Java 8 was
# past end of support and its libraries carried critical CVEs.
#
FROM maven:3.9-eclipse-temurin-21 AS build

WORKDIR /opt/shipping

# Retry transient Maven Central failures (seen in practice: a dropped download
# failed dependency:go-offline once and passed unchanged on the next run).
ENV MAVEN_OPTS="-Daether.connector.http.retryHandler.count=5"

# Resolve dependencies in their own layer so source-only changes reuse it.
COPY pom.xml ./
RUN mvn -B -q dependency:go-offline

COPY src ./src/
# Tests run in the build (including the IAM token test), so a broken build
# never produces an image.
RUN mvn -B -q package

#
# Run
#
FROM eclipse-temurin:21-jre

# Apply Ubuntu security fixes published since the base image was built.
# pebble is Ubuntu's service manager, built with its own Go toolchain; the
# container runs java directly and never uses it.
RUN apt-get update \
 && apt-get upgrade -y --no-install-recommends \
 && rm -rf /var/lib/apt/lists/* \
 && rm -f /usr/bin/pebble

WORKDIR /opt/shipping

ENV CART_ENDPOINT=cart:8080

# Trust the Amazon RDS certificate authorities. RDS IAM authentication requires
# TLS, and DB_AUTH=iam defaults to sslMode=VERIFY_IDENTITY, which checks the
# server certificate against the JVM trust store. The bundle holds many certs
# and keytool imports only one per call, so it is split first.
ADD https://truststore.pki.rds.amazonaws.com/global/global-bundle.pem /tmp/rds-bundle.pem
WORKDIR /tmp/rds-ca
RUN awk 'BEGIN{n=0} /BEGIN CERTIFICATE/{n++} {print > ("rds-ca-" n ".pem")}' /tmp/rds-bundle.pem \
 && for f in rds-ca-*.pem; do \
      keytool -importcert -noprompt -storepass changeit \
        -keystore "$JAVA_HOME/lib/security/cacerts" -alias "$f" -file "$f" >/dev/null; \
    done \
 && set -- rds-ca-*.pem && echo "imported $# RDS CA certificates" \
 && rm -rf /tmp/rds-bundle.pem /tmp/rds-ca

WORKDIR /opt/shipping

# Size the heap from the container memory limit instead of a fixed -Xmx768m,
# which would OOMKill under any Kubernetes limit below ~900Mi.
ENV JAVA_TOOL_OPTIONS="-XX:MaxRAMPercentage=75.0 -XX:+ExitOnOutOfMemoryError"

RUN groupadd --system --gid 10001 app \
 && useradd --system --uid 10001 --gid app --no-create-home app

COPY --from=build --chown=app:app /opt/shipping/target/shipping-1.0.jar shipping.jar

USER 10001

EXPOSE 8080

CMD ["java", "-jar", "shipping.jar"]
