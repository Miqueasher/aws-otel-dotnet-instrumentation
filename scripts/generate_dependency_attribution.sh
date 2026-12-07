#!/bin/bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: Apache-2.0
# Regenerate attribution/DEPENDENCY_ATTRIBUTION and attribution/DEPENDENCY_ATTRIBUTION_WINDOWS: the third-party code
# bundled in the Linux and Windows Docker images.
# Needs docker, jq, python3 and the .NET SDK; the Rust part runs in the image Dockerfile.linux builds with. See
# attribution/README.md.
set -euo pipefail

SCRIPT_DIR="$( cd "$( dirname "${BASH_SOURCE[0]}" )" && pwd )"
REPO_ROOT="$( cd "$SCRIPT_DIR/.." && pwd )"
WORK_DIR="$REPO_ROOT/.temp_attribution"

cleanup() {
    echo "Cleaning up..."
    rm -rf "$WORK_DIR"
}

trap cleanup EXIT
rm -rf "$WORK_DIR" && mkdir -p "$WORK_DIR"

# .NET dependencies: the NuGet packages of the two shipped projects, from `dotnet list package` after a restore.
# Analyzers (PrivateAssets="all") and what only they pull in are dropped. License and texts come from each package's
# .nuspec and files in the NuGet cache.
echo "Generating dependency attribution..."
TEMP_DOTNET="$WORK_DIR/dotnet.json"
TEMP_DOTNET_WINDOWS="$WORK_DIR/dotnet-windows.json"
TEMP_RUST="$WORK_DIR/rust.json"
NUGET_PACKAGES=$(dotnet nuget locals global-packages --list | sed 's/^global-packages: //')
OTEL_VERSION=$(sed -n 's/.*OpenTelemetryAutoInstrumentationDefaultVersion = "v\([^"]*\)".*/\1/p' "$REPO_ROOT/build/Build.cs")

# scan_dotnet <out.json>. With OS=Windows_NT, the projects also target net472, as they do in the Windows build.
scan_dotnet() {
    local project
    for project in AWS.Distro.OpenTelemetry.AutoInstrumentation AWS.Distro.OpenTelemetry.ServiceEvents; do
        dotnet restore "$REPO_ROOT/src/$project" --verbosity quiet
        dotnet list "$REPO_ROOT/src/$project" package --include-transitive --format json > "$WORK_DIR/$project.json"
    done
    python3 - "$NUGET_PACKAGES" "$OTEL_VERSION" "$WORK_DIR"/AWS.Distro.OpenTelemetry.*.json > "$1" <<'EOF'
import json
import os
import re
import sys
import xml.etree.ElementTree as ET

nuget, otel_version, lists = sys.argv[1], sys.argv[2], sys.argv[3:]
LICENSE_FILE = re.compile(r"^(LICEN[CS]E|COPYING|COPYRIGHT)", re.IGNORECASE)
NOTICE_FILE = re.compile(r"^NOTICE", re.IGNORECASE)
# Older packages name their license only by URL.
LICENSE_URLS = {
    "http://aws.amazon.com/apache2.0/": "Apache-2.0",
    "https://raw.githubusercontent.com/aspnet/Home/2.0.0/LICENSE.txt": "Apache-2.0",
}


def shipped(project_path):
    """Per framework, the package ids reachable without going through a PrivateAssets="all" package."""
    with open(os.path.join(os.path.dirname(project_path), "obj", "project.assets.json"), encoding="utf-8") as f:
        assets = json.load(f)
    keep = {}
    for framework, spec in assets["project"]["frameworks"].items():
        graph = {key.split("/")[0].lower(): node for key, node in assets["targets"][framework].items()}
        todo = [i.lower() for i, d in spec.get("dependencies", {}).items() if d.get("suppressParent") != "All"]
        todo += [i for i, node in graph.items() if node["type"] == "project"]
        seen = set()
        while todo:
            package = todo.pop()
            if package not in seen:
                seen.add(package)
                todo += [i.lower() for i in graph.get(package, {}).get("dependencies", {})]
        keep[framework] = seen
    return keep


def texts(directory, pattern):
    files = sorted(f for f in os.listdir(directory) if pattern.match(f) and os.path.isfile(os.path.join(directory, f)))

    def read(name):
        with open(os.path.join(directory, name), encoding="utf-8", errors="replace") as f:
            return f.read().strip()

    if not files:
        return "UNKNOWN"
    if len(files) == 1:
        return read(files[0])
    return "\n\n".join(f"--- {name} ---\n{read(name)}" for name in files)


def entry(package, version):
    directory = os.path.join(nuget, package.lower(), version.lower())
    nuspec = next(f for f in os.listdir(directory) if f.endswith(".nuspec"))
    metadata = ET.parse(os.path.join(directory, nuspec)).getroot().find("{*}metadata")
    license_ = metadata.find("{*}license")
    license_url = (metadata.findtext("{*}licenseUrl") or "").strip()
    if license_ is not None and license_.get("type") == "expression":
        license_id = license_.text.strip()
    else:
        license_id = LICENSE_URLS.get(license_url, "UNKNOWN")
    license_text = texts(directory, LICENSE_FILE)
    # No license file: point to the license, except Apache-2.0, whose text the generator fills in.
    if license_text == "UNKNOWN" and license_id != "Apache-2.0" and license_url:
        license_text = license_url
    return {
        "Author": (metadata.findtext("{*}authors") or "").strip() or "UNKNOWN",
        "License": license_id,
        "LicenseText": license_text,
        "Name": package,
        "NoticeText": texts(directory, NOTICE_FILE),
        "URL": (metadata.findtext("{*}projectUrl") or "").strip() or "UNKNOWN",
        "Version": version,
    }


packages = set()
for path in lists:
    with open(path, encoding="utf-8") as f:
        projects = json.load(f)["projects"]
    for project in projects:
        keep = shipped(project["path"])
        for framework in project["frameworks"]:
            for package in framework.get("topLevelPackages", []) + framework.get("transitivePackages", []):
                if package["id"].lower() in keep[framework["framework"]]:
                    packages.add((package["id"], package["resolvedVersion"]))
deps = [entry(*p) for p in sorted(packages)]
# Not a NuGet dependency of the projects: the build downloads this upstream release (build/Build.cs) and ships it.
deps.append(
    {
        "Author": "OpenTelemetry Authors",
        "License": "Apache-2.0",
        "LicenseText": "UNKNOWN",
        "Name": "OpenTelemetry.AutoInstrumentation",
        "NoticeText": "UNKNOWN",
        "URL": "https://opentelemetry.io/",
        "Version": otel_version,
    }
)
json.dump(deps, sys.stdout, indent=1)
EOF
}
scan_dotnet "$TEMP_DOTNET"
OS=Windows_NT scan_dotnet "$TEMP_DOTNET_WINDOWS"

# Generate Rust attribution for cp-utility (/bin/cp in the image), in the Rust image the Dockerfile builds it with.
echo "Generating Rust dependency attribution for cp-utility..."
RUST_IMAGE=$(awk '$1 == "FROM" && $3 == "AS" && $4 == "builder" { print $2 }' "$REPO_ROOT/Dockerfile.linux")
docker run --rm -v "$REPO_ROOT:/repo:ro" "$RUST_IMAGE" \
    /repo/scripts/attribution/rust_attribution.sh /repo/tools/cp-utility > "$TEMP_RUST"

# Linux images: .NET and Rust dependencies. Windows image: .NET only; it has no /bin/cp.
jq -s 'add | sort_by(.Name)' "$TEMP_DOTNET" "$TEMP_RUST" > "$WORK_DIR/linux.json"
jq 'sort_by(.Name)' "$TEMP_DOTNET_WINDOWS" > "$WORK_DIR/windows.json"

# finish <scan.json> <output file>
finish() {
TEMP_FILE=$1
OUTPUT_FILE=$2

if [ -f "$OUTPUT_FILE" ]; then
    echo "Merging with existing attribution..."
    # Merge: Index by Name@Version, preserve License/NoticeText/LicenseText from old file when new value is UNKNOWN,
    # allowing manual replacement if pip-license cannot find data.
    # Version changes trigger full refresh. Removes stale entries.
    jq -s -f "$SCRIPT_DIR/attribution/merge.jq" "$OUTPUT_FILE" "$TEMP_FILE" > "${TEMP_FILE}.merged"
    mv "${TEMP_FILE}.merged" "$TEMP_FILE"
fi

echo "Applying Apache-2.0 license text where applicable..."
# Sometimes pip-license struggles to find license text specifically for Apache-2.0/Apache Software License, give it
# a hand when this happens.
# The repository's own LICENSE is the Apache-2.0 text, so no download is needed.
jq --sort-keys --rawfile apacheLicense "$REPO_ROOT/LICENSE" '
    map(
        if ((.License == "Apache-2.0" or .License == "Apache Software License") and (.LicenseText == "UNKNOWN" or .LicenseText == null or .LicenseText == "")) then
            .LicenseText = $apacheLicense
        else
            .
        end
    )
' "$TEMP_FILE" > "${TEMP_FILE}.final"
mv "${TEMP_FILE}.final" "$OUTPUT_FILE"

echo "Dependency attribution generated at: $OUTPUT_FILE ($(jq length "$OUTPUT_FILE") entries)"
}
finish "$WORK_DIR/linux.json" "$REPO_ROOT/attribution/DEPENDENCY_ATTRIBUTION"
finish "$WORK_DIR/windows.json" "$REPO_ROOT/attribution/DEPENDENCY_ATTRIBUTION_WINDOWS"
