# Apache Jena Fuseki 6.1.0, built from the official Apache release.
#
# There is no maintained 6.x image on Docker Hub (stain/jena-fuseki and
# secoresearch/fuseki top out at 5.x), so we build our own from the ASF tarball.
# Jena 6 requires Java 21.
#
# Both docker-compose and ACA override the command to load the baked, combined
# TTL (ReBAC graph + Itron EKG org graph) into an in-memory dataset at /ds, so a
# restart re-loads a fresh copy from the image.
FROM eclipse-temurin:21-jre-noble

ARG FUSEKI_VERSION=6.1.0
ENV FUSEKI_HOME=/opt/fuseki \
    FUSEKI_BASE=/fuseki

RUN set -eux; \
    apt-get update; \
    apt-get install -y --no-install-recommends curl ca-certificates; \
    rm -rf /var/lib/apt/lists/*; \
    curl -fsSL "https://archive.apache.org/dist/jena/binaries/apache-jena-fuseki-${FUSEKI_VERSION}.tar.gz" -o /tmp/fuseki.tgz; \
    mkdir -p "${FUSEKI_HOME}"; \
    tar -xzf /tmp/fuseki.tgz -C /opt; \
    cp -r "/opt/apache-jena-fuseki-${FUSEKI_VERSION}/." "${FUSEKI_HOME}/"; \
    rm -rf /tmp/fuseki.tgz "/opt/apache-jena-fuseki-${FUSEKI_VERSION}"; \
    mkdir -p "${FUSEKI_BASE}"

# Bake the ReBAC graph and the Itron EKG org graph, combined into one file so a
# single --file load covers the whole dataset (in-memory demo / ACA).
COPY data/relationships.ttl data/itron-ekg.ttl /staging/
RUN { cat /staging/relationships.ttl; echo ''; cat /staging/itron-ekg.ttl; } > /staging/graph.ttl

WORKDIR /opt/fuseki
EXPOSE 3030

# Default: persistent mode. Loads datasets from $FUSEKI_BASE/configuration/*.ttl.
CMD ["./fuseki-server"]
