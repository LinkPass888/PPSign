#!/bin/sh
# this shouldn't be ran when testing, only when building via workflow

handle_error() {
  echo "Error: $1" >&2
  exit 1
}

echo "Fetching latest release data from GitHub..."
RELEASE_REPO="${RELEASE_REPO:-LinkPass888/PPSign}"
release_info=$(curl -s "https://api.github.com/repos/${RELEASE_REPO}/releases/latest")
clean_release_info=$(echo "$release_info" | tr -d '\000-\037')

updated_at=$(echo "$clean_release_info" | jq -r '.published_at // .created_at // empty')
version=$(echo "$clean_release_info" | jq -r '.tag_name | .[1:] // empty')

echo "Release version: $version"
echo "Updated at: $updated_at"

ipa_files=$(echo "$clean_release_info" | jq -r '[.assets[]? | select(.name | endswith(".ipa") or endswith(".tipa")) | {
    name: .name,
    size: (.size | tonumber),
    download_url: .browser_download_url
}]')

if [ "$(echo "$ipa_files" | jq 'length')" -gt 0 ]; then
    echo "Found IPA/TIPA files in release:"
    echo "$ipa_files" | jq -r '.[] | "• \(.name) (\(.size) bytes)"'

    JSON_FILE="app-repo.json"
    if [ ! -f "$JSON_FILE" ]; then
        handle_error "$JSON_FILE does not exist."
    fi

    cp "$JSON_FILE" "${JSON_FILE}.tmp"

    num_apps=$(jq '.apps | length' "$JSON_FILE")
    echo "Repository has $num_apps apps"

    # Collect every app's update first, then rewrite app-repo.json in one jq pass.
    updates="[]"
    app_index=0
    while [ "$app_index" -lt "$num_apps" ]; do
        app_name=$(jq -r ".apps[$app_index].name" "$JSON_FILE")
        app_id=$(jq -r ".apps[$app_index].bundleIdentifier" "$JSON_FILE")

        echo "Processing app[$app_index]: $app_name ($app_id)"

        matching_file=""

        if echo "$app_name" | grep -i "idevice" > /dev/null; then
            matching_file=$(echo "$ipa_files" | jq -r 'map(select(.name | endswith(".tipa") or contains("idevice"))) | first')
        else
            matching_file=$(echo "$ipa_files" | jq -r 'map(select(.name | endswith(".ipa") and (contains("idevice") | not))) | first')
        fi

        if [ "$matching_file" = "null" ] || [ -z "$matching_file" ]; then
            matching_file=$(echo "$ipa_files" | jq -r 'first')
            echo "No specific match found for $app_name, using first available file"
        fi

        if [ "$matching_file" != "null" ] && [ -n "$matching_file" ]; then
            name=$(echo "$matching_file" | jq -r '.name')
            size=$(echo "$matching_file" | jq -r '.size')
            download_url=$(echo "$matching_file" | jq -r '.download_url')

            echo "Updating $app_name with: $name"

            entry=$(jq -cn \
                --argjson index "$app_index" \
                --arg version "$version" \
                --arg date "$updated_at" \
                --argjson size "$size" \
                --arg url "$download_url" \
                --arg name "$name" \
                '{index: $index, version: $version, date: $date, size: $size, downloadURL: $url, name: $name}')
            updates=$(echo "$updates" | jq -c --argjson entry "$entry" '. + [$entry]')
        else
            echo "No matching file found for $app_name"
        fi

        app_index=$((app_index + 1))
    done

    if [ "$(echo "$updates" | jq 'length')" -gt 0 ]; then
        jq --argjson updates "$updates" '
            reduce $updates[] as $u (.;
                .apps[$u.index].version = $u.version |
                .apps[$u.index].versionDate = $u.date |
                .apps[$u.index].size = $u.size |
                .apps[$u.index].downloadURL = $u.downloadURL |
                .apps[$u.index].versions = [{
                    version: $u.version,
                    date: $u.date,
                    size: $u.size,
                    downloadURL: $u.downloadURL
                }]
            )' "$JSON_FILE" > "${JSON_FILE}.tmp"

        if jq '.' "${JSON_FILE}.tmp" >/dev/null 2>&1; then
            echo "JSON file is valid after update. Proceeding to replace."
            mv "${JSON_FILE}.tmp" "$JSON_FILE"
        else
            echo "Error: JSON file is invalid after update. Restoring backup."
            rm -f "${JSON_FILE}.tmp"
            handle_error "invalid app-repo.json"
        fi
    else
        rm -f "${JSON_FILE}.tmp"
        echo "No matching assets found for any app."
    fi

    echo "Repository update completed"
else
    echo "No .ipa or .tipa files found in the latest release."
fi
