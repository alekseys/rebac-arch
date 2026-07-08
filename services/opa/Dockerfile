# Minimal OPA server image. No policy or data baked in; the API uploads
# the policy via REST at startup and refreshes `data.graph` from Fuseki.
FROM openpolicyagent/opa:1.18.1

EXPOSE 8181

ENTRYPOINT ["/opa"]
CMD ["run", "--server", "--addr=0.0.0.0:8181", "--log-level=info"]
