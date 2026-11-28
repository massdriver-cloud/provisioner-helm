ARG HELM_VERSION=4.2.0
ARG CHECKOV_VERSION=3.2.530
ARG RUN_IMG=debian:13.5-slim
ARG USER=massdriver
ARG UID=10001

FROM ${RUN_IMG} AS build
ARG HELM_VERSION
ARG CHECKOV_VERSION
# set automatically by buildx to the platform being built (amd64, arm64)
ARG TARGETARCH

# checkov names its amd64 release X86_64 rather than amd64
ENV DEBIAN_FRONTEND=noninteractive
RUN apt-get update && apt-get install -y --no-install-recommends ca-certificates curl unzip jq && \
    rm -rf /var/lib/apt/lists/* && \
    curl -s https://api.github.com/repos/massdriver-cloud/xo/releases/latest | jq -r --arg arch "linux-${TARGETARCH}" '.assets[] | select(.name | contains($arch)) | .browser_download_url' | xargs curl -sSL -o xo.tar.gz && tar -xvf xo.tar.gz -C /tmp && mv /tmp/xo /usr/local/bin/ && rm *.tar.gz && \
    curl -s https://api.github.com/repos/massdriver-cloud/mass/releases/latest | jq -r --arg arch "linux-${TARGETARCH}" '.assets[] | select(.name | contains($arch)) | .browser_download_url' | xargs curl -sSL -o mass.tar.gz && tar -xzf mass.tar.gz -C /usr/local/bin mass && rm mass.tar.gz && \
    curl -sSL https://get.helm.sh/helm-v${HELM_VERSION}-linux-${TARGETARCH}.tar.gz > helm.tar.gz && tar -xzf helm.tar.gz -C /usr/local/bin --strip-components=1 linux-${TARGETARCH}/helm && \
    CHECKOV_ARCH=$([ "$TARGETARCH" = "amd64" ] && echo X86_64 || echo "$TARGETARCH") && \
    curl -sSL https://github.com/bridgecrewio/checkov/releases/download/${CHECKOV_VERSION}/checkov_linux_${CHECKOV_ARCH}.zip > checkov.zip && unzip checkov.zip && mv dist/checkov /usr/local/bin/ && rm *.zip && \
    curl -sSL https://github.com/mikefarah/yq/releases/download/v4.40.5/yq_linux_${TARGETARCH} > /usr/local/bin/yq && chmod a+x /usr/local/bin/yq

FROM ${RUN_IMG}
ARG USER
ARG UID

ENV DEBIAN_FRONTEND=noninteractive

RUN apt-get update && apt-get install -y --no-install-recommends ca-certificates jq && \
    rm -rf /var/lib/apt/lists/*

RUN mkdir -p -m 777 /massdriver

RUN useradd \
    --create-home \
    --shell /bin/bash \
    --uid ${UID} \
    ${USER} && \
    chown -R ${USER}:${USER} /massdriver

COPY --from=build /usr/local/bin/xo /usr/local/bin/xo
COPY --from=build /usr/local/bin/mass /usr/local/bin/mass
COPY --from=build /usr/local/bin/helm /usr/local/bin/helm
COPY --from=build /usr/local/bin/checkov /usr/local/bin/checkov
COPY --from=build /usr/local/bin/yq /usr/local/bin/yq
COPY entrypoint.sh /usr/local/bin/entrypoint.sh
COPY stash.sh /usr/local/bin/stash.sh

USER ${USER}

ENV MASSDRIVER_PROVISIONER=helm

WORKDIR /massdriver

ENTRYPOINT ["entrypoint.sh"]