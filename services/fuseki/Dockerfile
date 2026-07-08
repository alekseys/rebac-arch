# Apache Jena Fuseki with the demonstrator TTL baked in.
#
# Runs an in-memory dataset at /ds/. The TTL is the source of truth — restart
# == fresh load. No persistent volume needed for the POC.
FROM stain/jena-fuseki:5.1.0

COPY data/relationships.ttl /staging/relationships.ttl

ENV ADMIN_PASSWORD=change-me-poc \
    FUSEKI_DATASET_1=ds

EXPOSE 3030

# `--file` loads a TTL into the named in-memory dataset on startup.
CMD ["./fuseki-server", "--file=/staging/relationships.ttl", "--update", "/ds"]
