#!/usr/bin/env bash
# Runs the exact same logic as .github/workflows/publish.yml, one step at a time, on your own
# machine against a real release's assets. Defaults to printing what would be sent; pass --live
# to actually POST to CurseForge/Modrinth.
set -euo pipefail

if [ "$#" -lt 1 ]; then
    echo "Usage: test_publish_locally.sh <release_tag> [--live]" >&2
    echo "Example: test_publish_locally.sh MCM_012_HBs-Boom-Seeds-1.20.1-1.1.0" >&2
    exit 1
fi

TAG="$1"
LIVE=false
if [ "${2:-}" == "--live" ]; then
    LIVE=true
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
WORKDIR="$REPO_DIR/staging/_local_test"
rm -rf "$WORKDIR"
mkdir -p "$WORKDIR/assets"
cd "$WORKDIR"

if ! command -v gh >/dev/null 2>&1; then
    echo "ERROR: 'gh' not found on PATH." >&2
    exit 1
fi

echo "== Step 1: Download release assets for tag $TAG =="
gh release download "$TAG" --repo jhw2167/MCM_Releases --dir assets --clobber
ls -la assets
test -f assets/manifest.json || { echo "manifest.json missing from release assets"; exit 1; }

echo
echo "== Step 2: Read manifest fields =="
PROJECT_ID=$(jq -r '.curseforge.project_id' assets/manifest.json)
MODRINTH_PROJECT_ID=$(jq -r '.modrinth.project_id' assets/manifest.json)
TARGETS=$(jq -r '.publish_targets // ["curseforge", "modrinth"] | join(" ")' assets/manifest.json)
MOD_VERSION=$(jq -r '.mod_version' assets/manifest.json)
VERSION_NAME=$(jq -r '.version_name' assets/manifest.json)
RELEASE_NOTES=$(jq -r '.release_notes' assets/manifest.json)
CHANGELOG_TYPE=$(jq -r '.curseforge.changelog_type' assets/manifest.json)
RELEASE_TYPE=$(jq -r '.curseforge.release_type' assets/manifest.json)
GAME_VERSIONS=$(jq -c '.resolved_game_versions' assets/manifest.json)
echo "curseforge_project_id = $PROJECT_ID"
echo "modrinth_project_id   = $MODRINTH_PROJECT_ID"
echo "publish_targets       = $TARGETS"
echo "mod_version           = $MOD_VERSION"
echo "version_name          = $VERSION_NAME"
echo "resolved_game_versions = $GAME_VERSIONS"

if [ -z "${CURSEFORGE_TOKEN:-}" ] || [ -z "${MODRINTH_TOKEN:-}" ]; then
    echo
    echo "NOTE: CURSEFORGE_TOKEN / MODRINTH_TOKEN are not set in this shell."
    echo "Export them first if you want to run with --live:"
    echo "  export CURSEFORGE_TOKEN=..."
    echo "  export MODRINTH_TOKEN=..."
    if [ "$LIVE" = true ]; then
        echo "ERROR: --live requires both tokens set." >&2
        exit 1
    fi
fi

echo
echo "== Step 3: Build + (optionally) send each CurseForge upload =="
if [[ " $TARGETS " == *" curseforge "* ]]; then
jq -c '.files[]' assets/manifest.json | while read -r file_entry; do
    loader=$(echo "$file_entry" | jq -r '.loader')
    filename=$(echo "$file_entry" | jq -r '.filename')

    case "$loader" in
        forge) loader_name="Forge" ;;
        fabric) loader_name="Fabric" ;;
        neoforge) loader_name="NeoForge" ;;
        *) echo "Unknown loader: $loader"; exit 1 ;;
    esac

    game_version_names=$(jq -c --arg loader "$loader_name" \
        '.resolved_game_versions + [$loader, "Client", "Server"]' assets/manifest.json)

    deps=$(jq -c --arg loader "$loader" '
        def cfType:
            if . == "required" then "requiredDependency"
            elif . == "optional" then "optionalDependency"
            elif . == "embedded" then "embeddedLibrary"
            else . end;
        .loaders[$loader].dependencies // [] | map({slug: .curseforge_slug, type: (.type | cfType)})
    ' assets/manifest.json)

    metadata=$(jq -n \
        --arg changelog "$RELEASE_NOTES" \
        --arg changelogType "$CHANGELOG_TYPE" \
        --arg releaseType "$RELEASE_TYPE" \
        --argjson gameVersionNames "$game_version_names" \
        --argjson relations "$deps" \
        '{changelog: $changelog, changelogType: $changelogType, releaseType: $releaseType, gameVersionNames: $gameVersionNames, relations: {projects: $relations}}')

    echo "--- $filename ($loader) -> CurseForge project $PROJECT_ID ---"
    echo "$metadata" | jq .

    if [ "$LIVE" = true ]; then
        echo "Sending..."
        curl -sS --fail-with-body -H "X-Api-Token: $CURSEFORGE_TOKEN" \
            --form-string "metadata=$metadata" \
            -F "file=@assets/$filename" \
            "https://minecraft.curseforge.com/api/projects/$PROJECT_ID/upload-file"
        echo
    else
        echo "(dry run - pass --live to actually POST this)"
    fi
    echo
done
fi

echo
echo "== Step 4: Build + (optionally) send each Modrinth upload =="
if [[ " $TARGETS " == *" modrinth "* ]]; then
jq -c '.files[]' assets/manifest.json | while read -r file_entry; do
    loader=$(echo "$file_entry" | jq -r '.loader')
    filename=$(echo "$file_entry" | jq -r '.filename')
    deps=$(jq -c --arg loader "$loader" '.loaders[$loader].dependencies // [] | map({project_id: .modrinth_project_id, dependency_type: .type})' assets/manifest.json)

    data=$(jq -n \
        --arg name "$VERSION_NAME ($loader)" \
        --arg version_number "$MOD_VERSION" \
        --arg changelog "$RELEASE_NOTES" \
        --arg project_id "$MODRINTH_PROJECT_ID" \
        --arg filename "$filename" \
        --argjson game_versions "$GAME_VERSIONS" \
        --argjson loaders "[\"$loader\"]" \
        --argjson dependencies "$deps" \
        '{name: $name, version_number: $version_number, changelog: $changelog, dependencies: $dependencies, game_versions: $game_versions, version_type: "release", loaders: $loaders, featured: true, status: "listed", requested_status: "listed", project_id: $project_id, file_parts: [$filename], primary_file: $filename}')

    echo "--- $filename ($loader) -> Modrinth project $MODRINTH_PROJECT_ID ---"
    echo "$data" | jq .

    if [ "$LIVE" = true ]; then
        echo "Sending..."
        curl -sS --fail-with-body -X POST "https://api.modrinth.com/v2/version" \
            -H "Authorization: $MODRINTH_TOKEN" \
            --form-string "data=$data" \
            -F "$filename=@assets/$filename"
        echo
    else
        echo "(dry run - pass --live to actually POST this)"
    fi
    echo
done
fi
