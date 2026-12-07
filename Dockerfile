# Multi-stage build. Adapted from project 02 (dotnet-ci-cd-pipeline), whose Dockerfile is the original.
# RUNTIME_IMAGE exists only to measure the alternatives in docs/adr-001-chiseled-vs-alpine.md; the default is the choice.
ARG RUNTIME_IMAGE=mcr.microsoft.com/dotnet/aspnet:10.0-noble-chiseled

# Build stage: the full SDK, used only to restore, compile and publish. None of it reaches the final image.
FROM mcr.microsoft.com/dotnet/sdk:10.0 AS build
WORKDIR /src
# The project file first, so the restore layer is cached until a package reference changes.
COPY src/Vehicle/Vehicle.csproj src/Vehicle/
RUN dotnet restore src/Vehicle/Vehicle.csproj
COPY src/ src/
RUN dotnet publish src/Vehicle/Vehicle.csproj -c Release -o /app --no-restore

# Runtime stage: chiseled Ubuntu (no shell, no package manager, no curl), ASP.NET Core runtime only.
# No HEALTHCHECK: there is no shell or curl in this image to run one. Health is checked from outside
# (Kubernetes probes in k8s/deployment.yaml).
FROM ${RUNTIME_IMAGE}
ARG APP_VERSION=local
ENV APP_VERSION=$APP_VERSION
WORKDIR /app
COPY --from=build /app .
# The base image already defines a non-root user (APP_UID); stating it here makes it explicit and reviewable.
USER $APP_UID
# 8080 is the .NET container default (ASPNETCORE_HTTP_PORTS).
EXPOSE 8080
ENTRYPOINT ["dotnet", "Vehicle.dll"]
