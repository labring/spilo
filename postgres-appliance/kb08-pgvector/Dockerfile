# pgvector 0.8.7 on top of the KubeBlocks 0.8 PostgreSQL 14.8.0 ClusterVersion image.
#
# The KubeBlocks 0.8 addon CV postgresql-14.8.0 runs apecloud/spilo:14.8.0-pgvector-v0.5.0.
# Despite the tag, that image ships postgresql-14 14.10-1.pgdg22.04+1 on Ubuntu 22.04.
# This image keeps every byte of the base image and only replaces the pgvector files,
# so the PostgreSQL binaries, Patroni, Spilo scripts and the image command stay the same.
#
# pgvector 0.8.x no longer supports PostgreSQL 12, so the KubeBlocks 0.8 PG12 CVs
# (12.14.0, 12.14.1, 12.15.0) cannot use this image.

ARG BASE_IMAGE=docker.io/apecloud/spilo:14.8.0-pgvector-v0.5.0@sha256:f79b43e418e8d505aa3a9c073c19de7a2ae75cd101b8fb1ffd8d1ebe44273868

FROM ${BASE_IMAGE} AS pgvector-builder

ARG PG_MAJOR=14
ARG POSTGRES_PACKAGE_VERSION=14.10-1.pgdg22.04+1
ARG LIBPQ_PACKAGE_VERSION=16.1-1.pgdg22.04+1
ARG PGVECTOR_VERSION=0.8.7
ARG PGVECTOR_COMMIT=f37c13f68b57d2c3472b2214fbcff699d6d34876
ARG PGVECTOR_SHA256=83d673c3b287cddbf3879f86215f043f2c2b56c69d37b2a77504910db1ed6e56
ARG BUILD_JOBS=2

USER root

# Build against the exact server headers of the PostgreSQL package in the base image.
# The packages come from the PGDG archive because the live PGDG repository no longer
# carries 14.10. Nothing installed here reaches the final image.
RUN actual="$(dpkg-query -W -f='${Version}' "postgresql-${PG_MAJOR}")" \
    && if [ "$actual" != "${POSTGRES_PACKAGE_VERSION}" ]; then \
        echo "base image has postgresql-${PG_MAJOR} ${actual}, expected ${POSTGRES_PACKAGE_VERSION}" >&2; \
        exit 1; \
    fi \
    && echo "deb https://apt-archive.postgresql.org/pub/repos/apt jammy-pgdg-archive main" \
        > /etc/apt/sources.list.d/pgdg-archive.list \
    && apt-get update \
    && DEBIAN_FRONTEND=noninteractive apt-get install --no-install-recommends --allow-downgrades -y \
        build-essential \
        "libpq-dev=${LIBPQ_PACKAGE_VERSION}" \
        "libpq5=${LIBPQ_PACKAGE_VERSION}" \
        "postgresql-server-dev-${PG_MAJOR}=${POSTGRES_PACKAGE_VERSION}" \
    && rm -rf /var/lib/apt/lists/*

# OPTFLAGS="" drops pgvector's default -march=native so the library runs on any CPU
# of the target architecture, not only on the build host.
# COPT=-fno-lto: the PGDG 14.10 pg_config injects -flto=auto, whose link step spawns a
# make jobserver that fails under emulated (cross-arch) builds. PGXS appends COPT to
# both CFLAGS and LDFLAGS, so the extension is built without LTO on every builder.
WORKDIR /build/pgvector
RUN curl --retry 5 --retry-all-errors -fsSL \
        "https://codeload.github.com/pgvector/pgvector/tar.gz/${PGVECTOR_COMMIT}" -o /tmp/source.tar.gz \
    && echo "${PGVECTOR_SHA256}  /tmp/source.tar.gz" | sha256sum -c - \
    && tar -xzf /tmp/source.tar.gz --strip-components=1 \
    && rm /tmp/source.tar.gz \
    && grep -qx "default_version = '${PGVECTOR_VERSION}'" vector.control \
    && make -j"${BUILD_JOBS}" PG_CONFIG="/usr/lib/postgresql/${PG_MAJOR}/bin/pg_config" OPTFLAGS="" COPT="-fno-lto" \
    && make PG_CONFIG="/usr/lib/postgresql/${PG_MAJOR}/bin/pg_config" OPTFLAGS="" COPT="-fno-lto" \
        install DESTDIR=/opt/extensions \
    && install -D -m 0644 LICENSE /opt/extensions/usr/share/doc/postgresql-${PG_MAJOR}-pgvector/LICENSE \
    && printf '%s\n' "${PGVECTOR_COMMIT}" \
        > /opt/extensions/usr/share/doc/postgresql-${PG_MAJOR}-pgvector/SOURCE_COMMIT


FROM ${BASE_IMAGE}

ARG BASE_IMAGE
ARG PG_MAJOR=14
ARG POSTGRES_PACKAGE_VERSION=14.10-1.pgdg22.04+1
ARG PGVECTOR_VERSION=0.8.7
ARG PGVECTOR_COMMIT=f37c13f68b57d2c3472b2214fbcff699d6d34876
ARG IMAGE_VERSION=14.8.0-pgvector-v0.8.7

COPY --from=pgvector-builder /opt/extensions/ /

# Fail the build if the copy did not take, or if the new library cannot be loaded
# with the runtime libraries of the base image.
RUN grep -qx "default_version = '${PGVECTOR_VERSION}'" \
        "/usr/share/postgresql/${PG_MAJOR}/extension/vector.control" \
    && test -r "/usr/share/postgresql/${PG_MAJOR}/extension/vector--0.5.0--0.5.1.sql" \
    && test -r "/usr/share/postgresql/${PG_MAJOR}/extension/vector--0.8.6--${PGVECTOR_VERSION}.sql" \
    && ! ldd "/usr/lib/postgresql/${PG_MAJOR}/lib/vector.so" | grep -q 'not found' \
    && test "$(dpkg-query -W -f='${Version}' "postgresql-${PG_MAJOR}")" = "${POSTGRES_PACKAGE_VERSION}"

LABEL org.opencontainers.image.base.name="${BASE_IMAGE}" \
      org.opencontainers.image.source="https://github.com/labring/spilo" \
      org.opencontainers.image.version="${IMAGE_VERSION}" \
      io.labring.spilo.kubeblocks.version="0.8" \
      io.labring.spilo.postgresql.version="14.10" \
      io.labring.spilo.postgresql.package-version="${POSTGRES_PACKAGE_VERSION}" \
      io.labring.spilo.postgresql.cv-lineage="postgresql-14.8.0" \
      io.labring.spilo.extension.vector.version="${PGVECTOR_VERSION}" \
      io.labring.spilo.extension.vector.source="https://github.com/pgvector/pgvector/tree/${PGVECTOR_COMMIT}" \
      io.labring.spilo.extensions="vector=${PGVECTOR_VERSION}"

CMD ["/bin/sh", "/launch.sh", "init"]
