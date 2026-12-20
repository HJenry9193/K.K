#!/usr/bin/env python3
"""
K.K SideStore / AltStore Source JSON Generator
Inspects the built patched KakaoTalk .ipa, extracts app metadata & icon.png,
and generates a SideStore- & AltStore-compatible source JSON (sidestore-source.json).
"""

import argparse
import datetime
import json
import os
import plistlib
import shutil
import subprocess
import sys
import urllib.parse
import zipfile


def extract_ipa_metadata_and_icon(ipa_path: str, icon_out_path: str) -> dict:
    if not os.path.isfile(ipa_path):
        raise FileNotFoundError(f"IPA not found: {ipa_path}")

    ipa_size = os.path.getsize(ipa_path)

    with zipfile.ZipFile(ipa_path, "r") as zf:
        names = zf.namelist()
        info_candidates = [
            n for n in names if n.startswith("Payload/") and n.endswith(".app/Info.plist") and n.count("/") == 2
        ]
        if not info_candidates:
            raise RuntimeError(f"Could not find Payload/*.app/Info.plist inside {ipa_path}")

        info_entry = info_candidates[0]
        app_prefix = info_entry[: -len("Info.plist")]
        plist = plistlib.loads(zf.read(info_entry))

        bundle_id = plist.get("CFBundleIdentifier", "com.iwilab.KakaoTalk")
        app_name = plist.get("CFBundleDisplayName") or plist.get("CFBundleName") or "KakaoTalk K.K"
        short_version = plist.get("CFBundleShortVersionString", "1.0.0")
        build_version = plist.get("CFBundleVersion", short_version)
        min_os = plist.get("MinimumOSVersion", "15.0")

        # Locate highest-resolution AppIcon PNG inside Payload/*.app/
        icon_candidates = []
        icons_dict = plist.get("CFBundleIcons") or plist.get("CFBundleIcons~ipad") or {}
        primary_icon = icons_dict.get("CFBundlePrimaryIcon") or {}
        icon_files = primary_icon.get("CFBundleIconFiles") or []

        app_pngs = [
            n for n in names if n.startswith(app_prefix) and "/" not in n[len(app_prefix) :] and n.lower().endswith(".png")
        ]
        for base_icon in reversed(icon_files):
            for png in sorted(app_pngs, reverse=True):
                fn = png[len(app_prefix) :]
                if fn.startswith(base_icon):
                    icon_candidates.append(png)
        for png in sorted(app_pngs, reverse=True):
            fn = png[len(app_prefix) :]
            if "AppIcon" in fn and png not in icon_candidates:
                icon_candidates.append(png)

        icon_extracted = False
        if icon_candidates and icon_out_path:
            os.makedirs(os.path.dirname(os.path.abspath(icon_out_path)), exist_ok=True)
            raw_png = zf.read(icon_candidates[0])
            with open(icon_out_path, "wb") as icf:
                icf.write(raw_png)

            # If PNG uses Apple's proprietary CgBI chunk, uncrush it on macOS using xcrun pngcrush
            if b"CgBI" in raw_png[:64] and sys.platform == "darwin" and shutil.which("xcrun"):
                tmp_png = icon_out_path + ".uncrushed.png"
                res = subprocess.run(
                    ["xcrun", "-sdk", "iphoneos", "pngcrush", "-q", "-revert-iphone-optimizations", icon_out_path, tmp_png],
                    capture_output=True,
                )
                if res.returncode == 0 and os.path.isfile(tmp_png) and os.path.getsize(tmp_png) > 0:
                    os.replace(tmp_png, icon_out_path)
                elif os.path.exists(tmp_png):
                    os.remove(tmp_png)
            icon_extracted = True

    return {
        "app_name": app_name,
        "bundle_id": bundle_id,
        "version": short_version,
        "build_version": build_version,
        "min_os": min_os,
        "size": ipa_size,
        "icon_extracted": icon_extracted,
    }


def build_sidestore_source(
    ipa_path: str,
    repo: str,
    release_tag: str,
    output_json_path: str,
    icon_out_path: str = "",
    existing_json_path: str = "",
    tweak_version: str = "0.1.0",
    commit_sha: str = "",
    source_branch: str = "sidestore",
) -> dict:
    meta = extract_ipa_metadata_and_icon(ipa_path, icon_out_path)

    ipa_filename = os.path.basename(ipa_path)
    encoded_ipa = urllib.parse.quote(ipa_filename)
    encoded_tag = urllib.parse.quote(release_tag)

    download_url = f"https://github.com/{repo}/releases/download/{encoded_tag}/{encoded_ipa}"
    source_url = f"https://raw.githubusercontent.com/{repo}/{source_branch}/sidestore-source.json"

    if meta["icon_extracted"]:
        icon_url = f"https://raw.githubusercontent.com/{repo}/{source_branch}/icon.png"
    else:
        icon_url = f"https://github.com/{repo.split('/')[0]}.png"

    now_iso = datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    short_sha = commit_sha[:7] if commit_sha else ""
    sha_note = f" (commit {short_sha})" if short_sha else ""

    version_desc = (
        f"KakaoTalk v{meta['version']} + K.K Tweak v{tweak_version}{sha_note}\n"
        "- 삭제된 메시지·사진·영상 보존 및 [삭제됨] 배지 표시\n"
        "- 몰래 읽기 및 답장 시 읽음 처리\n"
        "- 채팅 목록·비즈보드·배너 광고 제거\n"
        "- 하단 불필요한 탭 숨기기\n"
        "- 말풍선 텍스트 부분 복사"
    )

    full_desc = (
        "iOS용 카카오톡 올인원 트윅 K.K가 주입된 카카오톡입니다.\n\n"
        "주요 기능:\n"
        "• 삭제된 메시지·사진·동영상 로컬 보존 및 [삭제됨] 배지\n"
        "• 몰래 읽기 (채팅방 진입 시 숫자 1 유지, 답장 시 읽음 전송 옵션)\n"
        "• 광고 제거 (채팅방 목록, 비즈보드, AdFit 배너 숨김)\n"
        "• 하단 탭 정리 (오픈채팅/지금, 쇼핑, 숏폼/뷰, 카나나 AI, 통화 탭 선택 숨김)\n"
        "• 말풍선 부분 복사 시트\n\n"
        "설치 후 카카오톡 [더보기 → 우측 상단 설정(톱니바퀴) → 최하단 K.K 설정]에서 모든 기능을 켜고 끌 수 있습니다."
    )

    new_version_entry = {
        "version": meta["version"],
        "buildVersion": meta["build_version"],
        "date": now_iso,
        "localizedDescription": version_desc,
        "downloadURL": download_url,
        "size": meta["size"],
        "minOSVersion": meta["min_os"],
        "absoluteVersion": meta["version"],
    }

    # Merge previous version history if an existing source JSON was supplied
    previous_versions = []
    if existing_json_path and os.path.isfile(existing_json_path):
        try:
            with open(existing_json_path, "r", encoding="utf-8") as ef:
                old_doc = json.load(ef)
            for old_app in old_doc.get("apps", []):
                if old_app.get("bundleIdentifier") == meta["bundle_id"]:
                    previous_versions = old_app.get("versions", [])
                    break
        except Exception as exc:
            print(f"[sidestore] Warning: failed to parse existing source JSON ({exc}); starting fresh.")

    merged_versions = [new_version_entry]
    for pv in previous_versions:
        # Avoid duplicate entries for the same release downloadURL or rolling 'latest' build of same version
        if pv.get("downloadURL") == download_url:
            continue
        if release_tag == "latest" and "/releases/download/latest/" in pv.get("downloadURL", ""):
            continue
        if pv.get("version") == meta["version"] and pv.get("buildVersion") == meta["build_version"]:
            continue
        merged_versions.append(pv)
        if len(merged_versions) >= 15:
            break

    display_name = meta["app_name"]
    if "K.K" not in display_name:
        display_name = f"{display_name} (K.K)"

    owner_slug = repo.split("/")[0].lower().replace("_", "-")
    repo_slug = repo.split("/")[-1].lower().replace("_", "-")

    source_doc = {
        "name": "K.K Source",
        "identifier": f"com.{owner_slug}.{repo_slug}.source",
        "subtitle": "iOS 카카오톡 트윅 K.K 자동 빌드 소스",
        "description": "GitHub Actions에서 자동 빌드되는 K.K 패치 카카오톡 SideStore / AltStore 소스입니다.",
        "sourceURL": source_url,
        "iconURL": icon_url,
        "tintColor": "F7E600",
        "userinfo": {},
        "apps": [
            {
                "name": display_name,
                "bundleIdentifier": meta["bundle_id"],
                "appID": meta["bundle_id"],
                "developerName": repo.split("/")[0],
                "subtitle": "삭제 메시지 보존 · 몰래 읽기 · 광고 제거 · 탭 숨기기",
                "version": meta["version"],
                "absoluteVersion": meta["version"],
                "versionDate": now_iso,
                "versionDescription": version_desc,
                "downloadURL": download_url,
                "localizedDescription": full_desc,
                "iconURL": icon_url,
                "tintColor": "F7E600",
                "size": meta["size"],
                "screenshotURLs": [],
                "beta": False,
                "versions": merged_versions,
            }
        ],
        "news": [],
    }

    os.makedirs(os.path.dirname(os.path.abspath(output_json_path)), exist_ok=True)
    with open(output_json_path, "w", encoding="utf-8") as out_f:
        json.dump(source_doc, out_f, ensure_ascii=False, indent=2)
        out_f.write("\n")

    print(f"[sidestore] Generated SideStore source JSON -> {output_json_path}")
    print(f"[sidestore]   App: {display_name} ({meta['bundle_id']}) v{meta['version']} ({meta['size']} bytes)")
    print(f"[sidestore]   Download URL: {download_url}")
    return source_doc


def main() -> None:
    parser = argparse.ArgumentParser(description="Generate SideStore / AltStore source JSON from patched IPA.")
    parser.add_argument("--ipa", required=True, help="Path to built patched .ipa")
    parser.add_argument("--repo", required=True, help="GitHub owner/repo (e.g. HJenry9193/K.K)")
    parser.add_argument("--tag", required=True, help="GitHub Release tag hosting the IPA (e.g. latest or v0.1.0)")
    parser.add_argument("--output", default="dist/sidestore-source.json", help="Output JSON file path")
    parser.add_argument("--icon-out", default="dist/icon.png", help="Extracted icon PNG output path")
    parser.add_argument("--existing", default="", help="Optional existing sidestore-source.json to preserve history")
    parser.add_argument("--tweak-version", default="0.1.0", help="K.K tweak version string")
    parser.add_argument("--sha", default="", help="Git commit SHA")
    parser.add_argument("--source-branch", default="sidestore", help="Branch hosting raw sidestore-source.json")
    args = parser.parse_args()

    build_sidestore_source(
        ipa_path=args.ipa,
        repo=args.repo,
        release_tag=args.tag,
        output_json_path=args.output,
        icon_out_path=args.icon_out,
        existing_json_path=args.existing,
        tweak_version=args.tweak_version,
        commit_sha=args.sha,
        source_branch=args.source_branch,
    )


if __name__ == "__main__":
    main()
