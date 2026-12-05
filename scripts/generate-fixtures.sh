#!/usr/bin/env bash
set -euo pipefail

# Generates real, cryptographically signed test fixtures for both Swift and Kotlin tests:
# - Signed sample APKs (v1, v2 same signer, v3 mismatched signer)
# - Signed F-Droid v2 (entry.jar, index-v2.json, diff patch) and v1 (index-v1.jar)
# - GitHub Releases JSON payloads
# - Sample sync-config.json + fixtures-manifest.json
#
# Ephemeral test keys are generated in a temp directory and discarded after signing so
# no private keys are ever committed to the repository.

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
FIXTURES_DIR="$ROOT_DIR/shared/fixtures"

ANDROID_SDK="${ANDROID_HOME:-$HOME/Library/Android/sdk}"
BUILD_TOOLS="$(ls -d "$ANDROID_SDK"/build-tools/* | sort -V | tail -n1)"
ANDROID_JAR="$(ls -d "$ANDROID_SDK"/platforms/android-*/android.jar | sort -V | tail -n1)"

AAPT2="$BUILD_TOOLS/aapt2"
ZIPALIGN="$BUILD_TOOLS/zipalign"
APKSIGNER="$BUILD_TOOLS/apksigner"

WORK_DIR="$(mktemp -d)"
trap 'rm -rf "$WORK_DIR"' EXIT

mkdir -p "$FIXTURES_DIR/apks" "$FIXTURES_DIR/fdroid/diff" "$FIXTURES_DIR/github"

gen_key() {
  local ks="$1" alias="$2" cn="$3"
  keytool -genkeypair -noprompt \
    -keystore "$ks" -storepass testpass -keypass testpass \
    -alias "$alias" -keyalg RSA -keysize 2048 -validity 3650 \
    -dname "CN=$cn, OU=Fixtures, O=Teleporter, C=US" >/dev/null 2>&1
  keytool -exportcert -keystore "$ks" -storepass testpass -alias "$alias" 2>/dev/null \
    | shasum -a 256 | awk '{print toupper($1)}'
}

build_apk() {
  local out_apk="$1" version_code="$2" version_name="$3" ks="$4" alias="$5"
  local stage="$WORK_DIR/apk_${version_code}"
  mkdir -p "$stage"
  cat > "$stage/AndroidManifest.xml" <<EOF
<?xml version="1.0" encoding="utf-8"?>
<manifest xmlns:android="http://schemas.android.com/apk/res/android"
    package="studio.teleporter.fixtureapp"
    android:versionCode="$version_code"
    android:versionName="$version_name">
    <uses-sdk android:minSdkVersion="29" android:targetSdkVersion="36" />
    <application android:label="Fixture App" android:hasCode="false" />
</manifest>
EOF
  "$AAPT2" link \
    -I "$ANDROID_JAR" \
    --manifest "$stage/AndroidManifest.xml" \
    -o "$stage/unsigned.apk"
  "$ZIPALIGN" -f 4 "$stage/unsigned.apk" "$stage/aligned.apk"
  "$APKSIGNER" sign \
    --ks "$ks" --ks-pass pass:testpass --ks-key-alias "$alias" --key-pass pass:testpass \
    --v1-signing-enabled true --v2-signing-enabled true --v3-signing-enabled true --v4-signing-enabled false \
    --out "$out_apk" "$stage/aligned.apk"
  "$APKSIGNER" verify "$out_apk"
}

echo "Generating ephemeral fixture signing keys..."
SIGNER_A_SHA256="$(gen_key "$WORK_DIR/app_a.p12" "appA" "Teleporter Fixture Signer A")"
SIGNER_B_SHA256="$(gen_key "$WORK_DIR/app_b.p12" "appB" "Teleporter Fixture Signer B")"
REPO_SHA256="$(gen_key "$WORK_DIR/repo.p12" "repo" "Teleporter Fixture FDroid Repo")"

echo "Building and signing fixture APKs..."
APK_V1="$FIXTURES_DIR/apks/sample-app-v1.apk"
APK_V2="$FIXTURES_DIR/apks/sample-app-v2.apk"
APK_V3="$FIXTURES_DIR/apks/sample-app-v3-wrong-signer.apk"

build_apk "$APK_V1" 1 "1.0.0" "$WORK_DIR/app_a.p12" "appA"
build_apk "$APK_V2" 2 "1.1.0" "$WORK_DIR/app_a.p12" "appA"
build_apk "$APK_V3" 3 "2.0.0" "$WORK_DIR/app_b.p12" "appB"

echo "Generating F-Droid v2/v1 indexes, diff patch, GitHub payloads, and manifest..."
python3 - "$FIXTURES_DIR" "$WORK_DIR" "$SIGNER_A_SHA256" "$SIGNER_B_SHA256" "$REPO_SHA256" <<'PY'
import hashlib, json, os, sys, zipfile

fixtures_dir, work_dir, signer_a, signer_b, repo_fp = sys.argv[1:6]

def file_meta(path):
    with open(path, "rb") as f:
        data = f.read()
    return hashlib.sha256(data).hexdigest(), len(data)

v1_sha, v1_size = file_meta(os.path.join(fixtures_dir, "apks", "sample-app-v1.apk"))
v2_sha, v2_size = file_meta(os.path.join(fixtures_dir, "apks", "sample-app-v2.apk"))
v3_sha, v3_size = file_meta(os.path.join(fixtures_dir, "apks", "sample-app-v3-wrong-signer.apk"))

prev_ts = 1700000000000
curr_ts = 1700086400000

def make_v2_version(version_code, version_name, apk_name, sha256, size, signer_hex, added):
    return {
        "added": added,
        "file": {
            "name": f"/{apk_name}",
            "sha256": sha256,
            "size": size,
        },
        "manifest": {
            "versionName": version_name,
            "versionCode": version_code,
            "usesSdk": {"minSdkVersion": 29, "targetSdkVersion": 36},
            "signer": {"sha256": [signer_hex.lower()]},
            "nativecode": ["arm64-v8a"],
        },
        "whatsNew": {"en-US": f"Release {version_name}"},
    }

v1_entry = make_v2_version(1, "1.0.0", "sample-app-v1.apk", v1_sha, v1_size, signer_a, prev_ts)
v2_entry = make_v2_version(2, "1.1.0", "sample-app-v2.apk", v2_sha, v2_size, signer_a, curr_ts)

index_v2 = {
    "repo": {
        "name": {"en-US": "Teleporter Fixture Repo"},
        "description": {"en-US": "Deterministic F-Droid v2 test fixture repository."},
        "address": "https://fixtures.teleporter.studio/fdroid/repo",
        "timestamp": curr_ts,
        "categories": {"utilities": {"name": {"en-US": "Utilities"}}},
    },
    "packages": {
        "studio.teleporter.fixtureapp": {
            "metadata": {
                "added": prev_ts,
                "lastUpdated": curr_ts,
                "name": {"en-US": "Fixture App"},
                "summary": {"en-US": "Minimal deterministic app for Teleporter tests."},
                "description": {"en-US": "Used to verify index parsing, diffs, and signer pinning."},
                "license": "Apache-2.0",
                "categories": ["utilities"],
                "sourceCode": "https://github.com/teleporter-studio/fixture-app",
            },
            "versions": {
                v2_sha: v2_entry,
                v1_sha: v1_entry,
            },
        }
    },
}

index_v2_path = os.path.join(fixtures_dir, "fdroid", "index-v2.json")
with open(index_v2_path, "w", encoding="utf-8") as f:
    json.dump(index_v2, f, indent=2, sort_keys=True)
    f.write("\n")

diff_patch = {
    "repo": {"timestamp": curr_ts},
    "packages": {
        "studio.teleporter.fixtureapp": {
            "metadata": {"lastUpdated": curr_ts},
            "versions": {v2_sha: v2_entry},
        }
    },
}
diff_path = os.path.join(fixtures_dir, "fdroid", "diff", f"{prev_ts}.json")
with open(diff_path, "w", encoding="utf-8") as f:
    json.dump(diff_patch, f, indent=2, sort_keys=True)
    f.write("\n")

index_v2_sha, index_v2_size = file_meta(index_v2_path)
diff_sha, diff_size = file_meta(diff_path)

entry_json = {
    "timestamp": curr_ts,
    "version": 20002,
    "maxAge": 14,
    "index": {
        "name": "/index-v2.json",
        "sha256": index_v2_sha,
        "size": index_v2_size,
        "numPackages": 1,
    },
    "diffs": {
        str(prev_ts): {
            "name": f"/diff/{prev_ts}.json",
            "sha256": diff_sha,
            "size": diff_size,
            "numPackages": 1,
        }
    },
}

entry_jar_unsigned = os.path.join(work_dir, "entry-unsigned.jar")
with zipfile.ZipFile(entry_jar_unsigned, "w", zipfile.ZIP_DEFLATED) as zf:
    zf.writestr("entry.json", json.dumps(entry_json, indent=2, sort_keys=True) + "\n")

index_v1 = {
    "repo": {
        "timestamp": curr_ts,
        "version": 20001,
        "name": "Teleporter Fixture Repo",
        "address": "https://fixtures.teleporter.studio/fdroid/repo",
        "description": "Deterministic F-Droid v1 fallback fixture repository.",
    },
    "apps": [
        {
            "packageName": "studio.teleporter.fixtureapp",
            "name": "Fixture App",
            "summary": "Minimal deterministic app for Teleporter tests.",
            "license": "Apache-2.0",
            "suggestedVersionCode": "2",
            "suggestedVersionName": "1.1.0",
        }
    ],
    "packages": {
        "studio.teleporter.fixtureapp": [
            {
                "added": curr_ts,
                "apkName": "sample-app-v2.apk",
                "hash": v2_sha,
                "hashType": "sha256",
                "minSdkVersion": 29,
                "targetSdkVersion": 36,
                "nativecode": ["arm64-v8a"],
                "packageName": "studio.teleporter.fixtureapp",
                "signer": signer_a.lower(),
                "size": v2_size,
                "versionCode": 2,
                "versionName": "1.1.0",
            }
        ]
    },
}

index_v1_jar_unsigned = os.path.join(work_dir, "index-v1-unsigned.jar")
with zipfile.ZipFile(index_v1_jar_unsigned, "w", zipfile.ZIP_DEFLATED) as zf:
    zf.writestr("index-v1.json", json.dumps(index_v1, indent=2, sort_keys=True) + "\n")

latest_release = {
    "id": 9001002,
    "tag_name": "v1.1.0",
    "name": "Fixture App v1.1.0",
    "draft": False,
    "prerelease": False,
    "published_at": "2026-12-01T18:00:00Z",
    "html_url": "https://github.com/teleporter-studio/fixture-app/releases/tag/v1.1.0",
    "body": "### What's New\n- Performance improvements\n- Bug fixes",
    "assets": [
        {
            "id": 5001,
            "name": "fixture-app-v1.1.0-arm64-v8a.apk",
            "content_type": "application/vnd.android.package-archive",
            "size": v2_size,
            "digest": f"sha256:{v2_sha}",
            "browser_download_url": "https://fixtures.teleporter.studio/github/fixture-app-v1.1.0-arm64-v8a.apk",
        },
        {
            "id": 5002,
            "name": "fixture-app-v1.1.0-armeabi-v7a.apk",
            "content_type": "application/vnd.android.package-archive",
            "size": v2_size,
            "digest": f"sha256:{v2_sha}",
            "browser_download_url": "https://fixtures.teleporter.studio/github/fixture-app-v1.1.0-armeabi-v7a.apk",
        },
        {
            "id": 5003,
            "name": "fixture-app-v1.1.0-universal.apk",
            "content_type": "application/vnd.android.package-archive",
            "size": v2_size,
            "digest": f"sha256:{v2_sha}",
            "browser_download_url": "https://fixtures.teleporter.studio/github/fixture-app-v1.1.0-universal.apk",
        },
        {
            "id": 5004,
            "name": "fixture-app-v1.1.0-arm64-v8a.apk.sha256",
            "content_type": "text/plain",
            "size": 98,
            "browser_download_url": "https://fixtures.teleporter.studio/github/fixture-app-v1.1.0-arm64-v8a.apk.sha256",
        },
    ],
}

releases_list = [
    {
        "id": 9001003,
        "tag_name": "v1.2.0-beta.1",
        "name": "Fixture App v1.2.0-beta.1",
        "draft": False,
        "prerelease": True,
        "published_at": "2026-12-03T12:00:00Z",
        "html_url": "https://github.com/teleporter-studio/fixture-app/releases/tag/v1.2.0-beta.1",
        "body": "Beta preview build.",
        "assets": [
            {
                "id": 5010,
                "name": "fixture-app-v1.2.0-beta.1-arm64-v8a.apk",
                "content_type": "application/vnd.android.package-archive",
                "size": v2_size,
                "digest": f"sha256:{v2_sha}",
                "browser_download_url": "https://fixtures.teleporter.studio/github/fixture-app-v1.2.0-beta.1-arm64-v8a.apk",
            }
        ],
    },
    latest_release,
    {
        "id": 9001001,
        "tag_name": "v1.0.0",
        "name": "Fixture App v1.0.0",
        "draft": False,
        "prerelease": False,
        "published_at": "2026-11-15T12:00:00Z",
        "html_url": "https://github.com/teleporter-studio/fixture-app/releases/tag/v1.0.0",
        "body": "Initial release.",
        "assets": [
            {
                "id": 5000,
                "name": "fixture-app-v1.0.0-arm64-v8a.apk",
                "content_type": "application/vnd.android.package-archive",
                "size": v1_size,
                "digest": f"sha256:{v1_sha}",
                "browser_download_url": "https://fixtures.teleporter.studio/github/fixture-app-v1.0.0-arm64-v8a.apk",
            }
        ],
    },
]

with open(os.path.join(fixtures_dir, "github", "latest-release.json"), "w", encoding="utf-8") as f:
    json.dump(latest_release, f, indent=2)
    f.write("\n")

with open(os.path.join(fixtures_dir, "github", "releases-list.json"), "w", encoding="utf-8") as f:
    json.dump(releases_list, f, indent=2)
    f.write("\n")

sync_config_sample = {
    "schemaVersion": 1,
    "updatedAt": "2026-12-04T12:00:00Z",
    "fdroidRepos": [
        {
            "id": "fdroid-official",
            "name": "F-Droid",
            "url": "https://f-droid.org/repo",
            "fingerprintSha256": "43238D512C1E5EB2D6569F4A3AFBF5523418B82E0A3ED1552770ABB9A9C9CCAB",
            "enabled": True,
            "priority": 0,
        }
    ],
    "gitReleaseApps": [
        {
            "id": "gh-fixture-app",
            "provider": "github",
            "displayName": "Fixture App",
            "repoUrl": "https://github.com/teleporter-studio/fixture-app",
            "owner": "teleporter-studio",
            "repo": "fixture-app",
            "assetFilterRegex": ".*-arm64-v8a\\.apk$",
            "includePrereleases": False,
            "pinnedPackageName": "studio.teleporter.fixtureapp",
            "pinnedSignerSha256": signer_a,
            "lastInstalledTag": "v1.0.0",
            "lastInstalledReleaseId": "9001001",
            "lastInstalledVersionCode": 1,
            "enabled": True,
        }
    ],
    "ignoredPackages": ["com.example.ignored"],
    "pinnedPackageSources": {
        "studio.teleporter.fixtureapp": "gh-fixture-app"
    },
}

with open(os.path.join(fixtures_dir, "sync-config.sample.json"), "w", encoding="utf-8") as f:
    json.dump(sync_config_sample, f, indent=2)
    f.write("\n")

manifest = {
    "packageName": "studio.teleporter.fixtureapp",
    "repoCertSha256": repo_fp,
    "signerASha256": signer_a,
    "signerBSha256": signer_b,
    "fdroid": {
        "previousTimestamp": prev_ts,
        "currentTimestamp": curr_ts,
        "indexV2Sha256": index_v2_sha,
        "diffSha256": diff_sha,
    },
    "apks": {
        "v1": {"file": "apks/sample-app-v1.apk", "versionCode": 1, "versionName": "1.0.0", "sha256": v1_sha, "size": v1_size, "signerSha256": signer_a},
        "v2": {"file": "apks/sample-app-v2.apk", "versionCode": 2, "versionName": "1.1.0", "sha256": v2_sha, "size": v2_size, "signerSha256": signer_a},
        "v3WrongSigner": {"file": "apks/sample-app-v3-wrong-signer.apk", "versionCode": 3, "versionName": "2.0.0", "sha256": v3_sha, "size": v3_size, "signerSha256": signer_b},
    },
}

with open(os.path.join(fixtures_dir, "fixtures-manifest.json"), "w", encoding="utf-8") as f:
    json.dump(manifest, f, indent=2)
    f.write("\n")
PY

echo "Signing F-Droid JAR fixtures..."
jarsigner -keystore "$WORK_DIR/repo.p12" -storepass testpass -keypass testpass \
  -sigalg SHA256withRSA -digestalg SHA-256 \
  -signedjar "$FIXTURES_DIR/fdroid/entry.jar" "$WORK_DIR/entry-unsigned.jar" "repo" >/dev/null
jarsigner -verify "$FIXTURES_DIR/fdroid/entry.jar" >/dev/null

jarsigner -keystore "$WORK_DIR/repo.p12" -storepass testpass -keypass testpass \
  -sigalg SHA256withRSA -digestalg SHA-256 \
  -signedjar "$FIXTURES_DIR/fdroid/index-v1.jar" "$WORK_DIR/index-v1-unsigned.jar" "repo" >/dev/null
jarsigner -verify "$FIXTURES_DIR/fdroid/index-v1.jar" >/dev/null

echo "Fixtures generated successfully in $FIXTURES_DIR"
