# syntax=docker/dockerfile:1
ARG CUDA_VERSION=13.4.3

FROM nvidia/cuda:${CUDA_VERSION}-devel-ubuntu24.04 AS build

ARG BASALT_REF=main
# Empty = every CPU: the build resolves it with nproc, like upstream's -j"$(nproc)".
ARG BUILD_JOBS=
# Required by the new build (cmake/models.cmake): "all", or a semicolon list of
# architecture ids from: qwen4exp deepseek41 qwen35 hy4flash inkling2 ernie55 gemma4
ARG BASALT_MODELS=all
ARG APP_UID=1000
ARG APP_GID=1000

ENV DEBIAN_FRONTEND=noninteractive

RUN apt-get update && apt-get install -y --no-install-recommends \
        build-essential \
        ca-certificates \
        cmake \
        git \
        python3 \
    && rm -rf /var/lib/apt/lists/*

WORKDIR /src
RUN git clone --depth 1 --branch "${BASALT_REF}" \
        https://github.com/jesdga95/basalt.git /src

# 0.8.0: requirements.txt is gone (pyproject.toml + uv.lock). The build's
# python_env target runs `uv sync --locked` and makes /src/.venv itself,
# fetching a pinned uv into build/ when PATH has none. The UV_* vars keep uv
# on the image's /usr/bin/python3 (the runtime stage has it at the same path);
# never a downloaded Python, which the final stage would not copy.
RUN cmake -S . -B build -DCMAKE_BUILD_TYPE=Release -DBASALT_MODELS="${BASALT_MODELS}" \
    && UV_PYTHON=/usr/bin/python3 UV_PYTHON_PREFERENCE=only-system UV_PYTHON_DOWNLOADS=never \
       cmake --build build --parallel "${BUILD_JOBS:-$(nproc)}" \
    && rm -rf build .git

FROM nvidia/cuda:${CUDA_VERSION}-runtime-ubuntu24.04 AS runtime

# No DEBIAN_FRONTEND here: it is only needed by the apt-get below, set inline.
# PYTHONUNBUFFERED: the server's log lines reach `docker compose logs` at once.
ENV HOME=/home/basalt \
    PYTHONUNBUFFERED=1 \
    PATH=/src/.venv/bin:/src/bin:$PATH

ARG APP_UID=1000
ARG APP_GID=1000

# python3: the venv's python points at /usr/bin/python3; the CUDA base carries
# libstdc++ and needs no libgomp (no shipped binary links OpenMP).
RUN apt-get update \
    && env DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
        ca-certificates libavcodec60 libavformat60 libavutil58 libswscale7 python3 \
    && rm -rf /var/lib/apt/lists/* \
    && mkdir -p /home/basalt \
    && chown "${APP_UID}:${APP_GID}" /home/basalt

# The runtime tree only: the engine resolves its install root as the directory
# above bin/, and reads serve/, tools/, data/ (expert profiles) and assets/
# from there, and execs the python of <install root>/.venv for `basalt serve`.
# pyproject.toml + uv.lock stay so `basalt doctor` can check the pinned packages.
COPY --from=build /src/.venv /src/.venv
COPY --from=build /src/bin /src/bin
COPY --from=build /src/serve /src/serve
COPY --from=build /src/tools /src/tools
COPY --from=build /src/data /src/data
COPY --from=build /src/assets /src/assets
COPY --from=build /src/pyproject.toml /src/uv.lock /src/
COPY --from=build /src/LICENSE /src/THIRD_PARTY_LICENSES /src/

WORKDIR /src
EXPOSE 8080
USER ${APP_UID}:${APP_GID}

ENTRYPOINT ["bin/basalt", "serve", "--config", "/config/basalt_config.json"]
