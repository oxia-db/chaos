ARG BASE=oxia/oxia:chaos-main
FROM ${BASE}
ARG IMPL_DEFAULT=rust
ENV IMPL_DEFAULT=${IMPL_DEFAULT}
USER root
RUN mv /oxia/bin/oxia /oxia/bin/oxia-go
COPY --chmod=0755 oxia /oxia/bin/oxia
COPY tls/ /etc/oxia/tls/
RUN chmod 0755 /etc/oxia/tls && chmod 0644 /etc/oxia/tls/*
