#!/usr/bin/env python3
"""Cross-platform (macOS/Linux/Windows) 1-click Minecraft client MOD/config sync script."""

import argparse
import fnmatch
import hashlib
import json
import os
import re
import shutil
import sys
import time
import urllib.parse
import urllib.request
import zipfile
from pathlib import Path

RAW_BASE_URL = "https://raw.githubusercontent.com/PhenylPropion/PokemonServer-Modpack/season2"
USER_AGENT = "PokemonServer-ClientSync/1.0"


def sha1_file(path: Path) -> str:
    h = hashlib.sha1()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(65536), b""):
            h.update(chunk)
    return h.hexdigest().lower()


def fetch_json(url: str) -> dict:
    req = urllib.request.Request(url, headers={"User-Agent": USER_AGENT})
    with urllib.request.urlopen(req, timeout=20) as r:
        return json.loads(r.read().decode("utf-8"))


def download_file(url: str, dest: Path, retries: int = 3) -> None:
    tmp = dest.with_suffix(dest.suffix + ".downloading")
    last_err = None
    for attempt in range(1, retries + 1):
        try:
            req = urllib.request.Request(url, headers={"User-Agent": USER_AGENT})
            with urllib.request.urlopen(req, timeout=60) as r, tmp.open("wb") as out:
                shutil.copyfileobj(r, out)
            os.replace(tmp, dest)
            return
        except Exception as ex:
            last_err = ex
            tmp.unlink(missing_ok=True)
            if attempt < retries:
                time.sleep(1.5 * attempt)
    raise last_err


BUILTIN_MOD_IDS = {"minecraft", "neoforge", "forge", "javafml", "fml", "lowcodefml"}


def _parse_mods_toml_text(txt: str):
    provided = set()
    required = set()
    is_client_only = False
    if re.search(r'displayTest\s*=\s*"(IGNORE_ALL_VERSION|NONE)"', txt):
        is_client_only = True
    sides = set(m.upper() for m in re.findall(r'side\s*=\s*"(CLIENT|SERVER|BOTH)"', txt, re.I))
    if sides == {"CLIENT"}:
        is_client_only = True

    section = ""
    cur = {}

    def flush(sec, kv):
        if not sec:
            return
        mid = kv.get("modId", "").lower()
        if sec == "mods" and mid:
            provided.add(mid)
        elif sec.startswith("dependencies.") and mid and mid not in BUILTIN_MOD_IDS:
            dep_type = kv.get("type", "").lower()
            mandatory = kv.get("mandatory", "").lower()
            side = kv.get("side", "BOTH").upper()
            is_req = (dep_type == "required") or (not dep_type and mandatory == "true")
            if is_req and side != "SERVER":
                required.add(mid)

    for raw_line in txt.splitlines():
        line = re.sub(r"#.*$", "", raw_line).strip()
        if not line:
            continue
        msec = re.match(r"^\[\[([^\]]+)\]\]$", line)
        if msec:
            flush(section, cur)
            section = msec.group(1).strip().replace('"', "").replace("'", "")
            cur = {}
            continue
        mkv = re.match(r'^([A-Za-z0-9_]+)\s*=\s*(.+)$', line)
        if mkv and section:
            val = mkv.group(2).strip().strip('"').strip("'")
            cur[mkv.group(1)] = val
    flush(section, cur)
    return provided, required, is_client_only


def parse_mod_metadata(jar_path: Path):
    """Return (provided_mod_ids: set[str], required_deps: set[str], is_client_only: bool)."""
    import io
    provided = set()
    required = set()
    is_client_only = False
    try:
        with zipfile.ZipFile(jar_path, "r") as z:
            names = set(z.namelist())
            for entry_name in ("META-INF/neoforge.mods.toml", "META-INF/mods.toml"):
                if entry_name in names:
                    txt = z.read(entry_name).decode("utf-8", errors="ignore")
                    p, r, c = _parse_mods_toml_text(txt)
                    provided |= p
                    required |= r
                    is_client_only = is_client_only or c
                    break

            # Jar-in-Jar embedded mods count as provided (read nested toml for exact modIds)
            if "META-INF/jarjar/metadata.json" in names:
                try:
                    jj = json.loads(z.read("META-INF/jarjar/metadata.json").decode("utf-8", errors="ignore"))
                    for jar_entry in jj.get("jars") or []:
                        ident = jar_entry.get("identifier") or {}
                        artifact = (ident.get("artifact") or "").lower()
                        if artifact:
                            provided.add(artifact)
                            provided.add(artifact.replace("-", "_"))
                        nested_path = jar_entry.get("path")
                        if nested_path and nested_path in names:
                            try:
                                with zipfile.ZipFile(io.BytesIO(z.read(nested_path)), "r") as nz:
                                    nnames = set(nz.namelist())
                                    for nen in ("META-INF/neoforge.mods.toml", "META-INF/mods.toml"):
                                        if nen in nnames:
                                            ntxt = nz.read(nen).decode("utf-8", errors="ignore")
                                            np, _, _ = _parse_mods_toml_text(ntxt)
                                            provided |= np
                                            break
                            except Exception:
                                pass
                except Exception:
                    pass
    except Exception:
        pass
    return provided, required, is_client_only


def collect_required_closure(seed_jars, meta_cache, jar_by_modid):
    """Return set of extra jar Paths needed transitively by seed_jars."""
    needed_jars = set()
    visited_mods = set()
    queue = []
    for p in seed_jars:
        if p not in meta_cache:
            meta_cache[p] = parse_mod_metadata(p)
        for dep in meta_cache[p][1]:
            if dep not in visited_mods:
                visited_mods.add(dep)
                queue.append(dep)
    while queue:
        dep = queue.pop()
        for provider in jar_by_modid.get(dep, ()):
            if provider in seed_jars or provider in needed_jars:
                continue
            needed_jars.add(provider)
            for next_dep in meta_cache[provider][1]:
                if next_dep not in visited_mods:
                    visited_mods.add(next_dep)
                    queue.append(next_dep)
    return needed_jars


def detect_instances():
    home = Path.home()
    roots = [
        home / "Documents/curseforge/minecraft/Instances",
        home / "curseforge/minecraft/Instances",
        home / "Library/Application Support/PrismLauncher/instances",
        home / "Library/Application Support/ModrinthApp/profiles",
        home / ".local/share/PrismLauncher/instances",
    ]
    found = []
    for root in roots:
        if root.is_dir():
            for child in sorted(root.iterdir()):
                if child.is_dir():
                    mc = child / ".minecraft"
                    found.append(mc if mc.is_dir() else child)
    return found


def pick_instance(cli_path: str, script_dir: Path) -> Path:
    if cli_path:
        p = Path(cli_path).expanduser().resolve()
        if not p.is_dir():
            raise SystemExit(f"[エラー] フォルダが見つかりません: {p}")
        return p

    save_file = script_dir / ".mc_sync_target.txt"
    if save_file.exists():
        saved = Path(save_file.read_text(encoding="utf-8").strip())
        if saved.is_dir():
            print(f"前回の対象フォルダ: {saved}")
            ans = input("このまま同期しますか？ [Enter=続行 / c=変更]: ").strip().lower()
            if ans != "c":
                return saved

    candidates = detect_instances()
    print("\n同期先の Minecraft インスタンスフォルダを選んでください:")
    for i, c in enumerate(candidates, 1):
        print(f"  [{i}] {c}")
    print("  [0] フォルダパスを手動入力")
    pick = input("番号を入力: ").strip()
    if pick.isdigit() and 1 <= int(pick) <= len(candidates):
        chosen = candidates[int(pick) - 1]
    else:
        chosen = Path(input("フォルダのフルパスを入力: ").strip().strip('"').strip("'")).expanduser().resolve()

    if not chosen.is_dir():
        raise SystemExit(f"[エラー] フォルダが見つかりません: {chosen}")
    save_file.write_text(str(chosen) + "\n", encoding="utf-8")
    return chosen


def sync_group(entries, inst_dir: Path, rel_folder: str, prev_map: dict, backup_root: Path, dry_run: bool) -> dict:
    folder = inst_dir / rel_folder
    if not dry_run:
        folder.mkdir(parents=True, exist_ok=True)

    desired_by_name = {e["filename"].lower(): e for e in entries}
    new_map = {}

    def backup_old(p: Path):
        if not p.exists():
            return
        if dry_run:
            print(f"  [DryRun/退避] {rel_folder}/{p.name}")
            return
        bdir = backup_root / rel_folder
        bdir.mkdir(parents=True, exist_ok=True)
        shutil.move(str(p), str(bdir / p.name))

    removed = 0
    for old_name in prev_map:
        if old_name.lower() not in desired_by_name:
            old_p = folder / old_name
            if old_p.exists():
                backup_old(old_p)
                print(f"  [削除/退避] {rel_folder}/{old_name}")
                removed += 1

    existing_files = [p for p in folder.iterdir() if p.is_file()] if folder.is_dir() else []
    existing_hashes = {p.name.lower(): sha1_file(p) for p in existing_files}

    downloaded = skipped = failed = 0
    failed_files = []
    for e in entries:
        fn = e["filename"]
        dest = folder / fn
        expected_sha1 = (e.get("sha1") or "").lower()

        if fn.lower() in existing_hashes and existing_hashes[fn.lower()] == expected_sha1:
            new_map[fn] = e.get("key", "")
            skipped += 1
            continue

        prefix = (e.get("prefix") or "").lower()
        if prefix:
            for ef in existing_files:
                if ef.name.lower() != fn.lower() and ef.name.lower() not in desired_by_name:
                    if ef.name.lower().startswith(prefix) and ef.exists():
                        backup_old(ef)
                        print(f"  [旧版退避]  {rel_folder}/{ef.name} -> {fn}")
                        removed += 1

        if dry_run:
            print(f"  [DryRun/DL] {rel_folder}/{fn}")
            new_map[fn] = e.get("key", "")
            downloaded += 1
            continue

        url = e.get("url")
        if not url:
            print(f"  [スキップ]  {fn}: URL未登録")
            failed += 1
            failed_files.append(f"{rel_folder}/{fn}")
            continue

        print(f"  [DL] {rel_folder}/{fn} ...")
        try:
            download_file(url, dest)
            if expected_sha1 and sha1_file(dest) != expected_sha1:
                dest.unlink(missing_ok=True)
                print(f"  [失敗] {fn}: SHA1不一致")
                failed += 1
                failed_files.append(f"{rel_folder}/{fn}")
                continue
            new_map[fn] = e.get("key", "")
            downloaded += 1
        except Exception as ex:
            print(f"  [失敗] {fn}: {ex}")
            failed += 1
            failed_files.append(f"{rel_folder}/{fn}")

    print(f"  => {rel_folder}: 最新済み {skipped} / 取得 {downloaded} / 旧版退避 {removed} / 失敗 {failed}")
    return new_map, failed_files


def post_json(url: str, payload: dict) -> dict:
    req = urllib.request.Request(
        url,
        data=json.dumps(payload).encode("utf-8"),
        headers={"User-Agent": USER_AGENT, "Content-Type": "application/json"},
    )
    with urllib.request.urlopen(req, timeout=20) as r:
        return json.loads(r.read().decode("utf-8"))


def is_client_only_by_toml(jar_path: Path) -> bool:
    try:
        with zipfile.ZipFile(jar_path, "r") as z:
            for name in ("META-INF/neoforge.mods.toml", "META-INF/mods.toml"):
                if name in z.namelist():
                    txt = z.read(name).decode("utf-8", errors="ignore")
                    if re.search(r'displayTest\s*=\s*"(IGNORE_ALL_VERSION|NONE)"', txt):
                        return True
                    # If mod declares side="CLIENT" and does NOT declare side="BOTH" or "SERVER"
                    sides = set(m.upper() for m in re.findall(r'side\s*=\s*"(CLIENT|SERVER|BOTH)"', txt, re.I))
                    if sides == {"CLIENT"}:
                        return True
    except Exception:
        pass
    return False


def classify_extra_mods(extra_paths, allowed_patterns):
    """Classify unmanaged extra .jar files in client mods/ into (client_ok, server_required, unknown)."""
    client_ok, server_req, unknown = [], [], []
    if not extra_paths:
        return client_ok, server_req, unknown

    need_api = []
    for p in extra_paths:
        low = p.name.lower()
        if any(fnmatch.fnmatch(low, pat.lower()) for pat in allowed_patterns):
            client_ok.append((p, "定番クライアントMOD"))
        else:
            need_api.append(p)

    if not need_api:
        return client_ok, server_req, unknown

    # Batch Modrinth SHA1 lookup -> project server_side check
    hash_to_paths = {}
    for p in need_api:
        hash_to_paths.setdefault(sha1_file(p), []).append(p)

    ver_by_hash = {}
    proj_by_id = {}
    try:
        hashes = list(hash_to_paths.keys())
        for i in range(0, len(hashes), 100):
            ver_by_hash.update(post_json("https://api.modrinth.com/v2/version_files", {"hashes": hashes[i : i + 100], "algorithm": "sha1"}))
        pids = list({v["project_id"] for v in ver_by_hash.values() if v.get("project_id")})
        for i in range(0, len(pids), 100):
            qs = urllib.parse.urlencode({"ids": json.dumps(pids[i : i + 100])})
            for pr in fetch_json(f"https://api.modrinth.com/v2/projects?{qs}"):
                proj_by_id[pr["id"]] = pr
    except Exception:
        pass

    for h, paths in hash_to_paths.items():
        ver = ver_by_hash.get(h)
        pr = proj_by_id.get(ver["project_id"]) if ver and ver.get("project_id") else None
        for p in paths:
            if pr:
                ss = (pr.get("server_side") or "").lower()
                title = pr.get("title") or p.name
                if ss in ("unsupported", "optional"):
                    client_ok.append((p, f"Modrinth判定: クライアント専用 ({title})"))
                    continue
                if ss == "required":
                    server_req.append((p, f"Modrinth判定: サーバー必須MOD ({title})"))
                    continue
            if is_client_only_by_toml(p):
                client_ok.append((p, "mods.toml判定: クライアント専用"))
            else:
                unknown.append((p, "配布元/サイド不明"))

    return client_ok, server_req, unknown


def export_client_mods_json(inst_dir: Path, manifest: dict, out_path: Path) -> None:
    """Export unmanaged extra mods in inst_dir/mods/ to client_mods.json (URLs resolved via Modrinth/CurseForge)."""
    mods_dir = inst_dir / "mods"
    if not mods_dir.is_dir():
        raise SystemExit(f"[エラー] mods フォルダが見つかりません: {mods_dir}")

    server_names = {e["filename"].lower() for e in manifest.get("mods") or []}
    extra_jars = sorted(p for p in mods_dir.glob("*.jar") if p.name.lower() not in server_names)
    if not extra_jars:
        print("サーバー外の追加MODは見つかりませんでした。")
        return

    hash_to_paths = {}
    for p in extra_jars:
        hash_to_paths.setdefault(sha1_file(p), []).append(p)

    ver_by_hash = {}
    try:
        hashes = list(hash_to_paths.keys())
        for i in range(0, len(hashes), 100):
            ver_by_hash.update(
                post_json("https://api.modrinth.com/v2/version_files", {"hashes": hashes[i : i + 100], "algorithm": "sha1"})
            )
    except Exception as ex:
        print(f"[警告] Modrinth照会エラー: {ex}")

    cf_by_name = {}
    cf_inst = inst_dir / "minecraftinstance.json"
    if cf_inst.exists():
        try:
            data = json.loads(cf_inst.read_text(encoding="utf-8-sig"))
            for a in data.get("installedAddons") or []:
                f = a.get("installedFile") or {}
                fn = f.get("fileName")
                if fn and f.get("downloadUrl"):
                    cf_by_name[fn.lower()] = {
                        "addon_id": a.get("addonID"),
                        "file_id": f.get("id"),
                        "url": f["downloadUrl"],
                    }
        except Exception:
            pass

    entries = []
    unresolved = []
    for h, paths in hash_to_paths.items():
        ver = ver_by_hash.get(h)
        for p in paths:
            entry = None
            if ver:
                files = ver.get("files") or []
                primary = next((f for f in files if (f.get("hashes") or {}).get("sha1", "").lower() == h), files[0] if files else None)
                if primary:
                    entry = {
                        "filename": p.name,
                        "sha1": h,
                        "size": p.stat().st_size,
                        "source": "modrinth",
                        "key": f"mr:{ver.get('project_id')}",
                        "version": ver.get("version_number", ""),
                        "url": primary["url"],
                        "client_only": True,
                    }
            if not entry and p.name.lower() in cf_by_name:
                cf = cf_by_name[p.name.lower()]
                entry = {
                    "filename": p.name,
                    "sha1": h,
                    "size": p.stat().st_size,
                    "source": "curseforge",
                    "key": f"cf:{cf.get('addon_id')}",
                    "version": str(cf.get("file_id", "")),
                    "url": cf["url"],
                    "client_only": True,
                }
            if entry:
                entries.append(entry)
            else:
                unresolved.append(p.name)

    entries.sort(key=lambda x: x["filename"].lower())
    out_path.write_text(
        json.dumps(
            {
                "exported_at": time.strftime("%Y-%m-%d %H:%M:%S"),
                "minecraft_version": manifest.get("minecraft_version", ""),
                "client_mods": entries,
            },
            ensure_ascii=False,
            indent=2,
        )
        + "\n",
        encoding="utf-8",
    )
    print(f"\n[完了] {out_path} に {len(entries)} 個のクライアント専用MODを書き出しました。")
    print("  -> このファイルをサーバー側PCの _server_tools/client_mods.json に置いて PublishModpack.command を実行すると、全員へ配布されます。")
    if unresolved:
        print(f"  [注意] URL未解決 ({len(unresolved)}個): {', '.join(unresolved)}")


def main():
    parser = argparse.ArgumentParser(description="PokemonServer client modpack sync")
    parser.add_argument("--manifest", help="ローカルまたはURLの pack_manifest.json を指定")
    parser.add_argument("--raw-base-url", default=RAW_BASE_URL, help="GitHub Raw Base URL")
    parser.add_argument("--instance", default="", help="同期先のMinecraftインスタンスフォルダ")
    parser.add_argument("--dry-run", action="store_true", help="実際には変更せず差分だけ確認")
    parser.add_argument("--export-client-mods", action="store_true", help="このPCの追加MODを client_mods.json に書き出す")
    args = parser.parse_args()

    print("========================================================")
    print("  PokemonServer MOD環境 自動同期ツール")
    print("========================================================")

    raw_base = (args.raw_base_url or "").rstrip("/")
    if args.manifest and Path(args.manifest).is_file():
        manifest = json.loads(Path(args.manifest).read_text(encoding="utf-8"))
        local_repo_root = Path(args.manifest).resolve().parent
    else:
        if not raw_base or not raw_base.startswith(("http://", "https://")):
            raise SystemExit("[エラー] GitHub Raw URL が未設定です。")
        manifest_url = args.manifest or f"{raw_base}/pack_manifest.json"
        print(f"最新マニフェスト取得中: {manifest_url}")
        manifest = fetch_json(manifest_url)
        local_repo_root = None

    inst_dir = pick_instance(args.instance, Path(__file__).resolve().parent)
    if args.export_client_mods:
        export_client_mods_json(inst_dir, manifest, Path(__file__).resolve().parent / "client_mods.json")
        return

    cfg_count = (manifest.get("config_bundle") or {}).get("file_count", 0)
    client_mods = manifest.get("client_mods") or []
    desired_mods = list(manifest["mods"]) + list(client_mods)
    print(f"\nサーバー構成: Minecraft {manifest['minecraft_version']} / NeoForge {manifest['neoforge_version']}")
    print(f"最終更新: {manifest['updated_at']}")
    cm_note = f" (うちクライアント専用 {len(client_mods)}個)" if client_mods else ""
    print(f"対象: MOD {len(desired_mods)}個{cm_note} / ResourcePack {len(manifest['resourcepacks'])}個 / Config {cfg_count}個")

    cf_inst = inst_dir / "minecraftinstance.json"
    if cf_inst.exists():
        m = re.search(r'"neoforge-([0-9.]+)"', cf_inst.read_text(encoding="utf-8", errors="ignore"))
        if m and m.group(1) != manifest["neoforge_version"]:
            print(f"\n[注意] ローカル NeoForge ({m.group(1)}) != サーバー ({manifest['neoforge_version']})")

    state_path = inst_dir / ".mc_server_sync_state.json"
    prev_state = {"mods": {}, "resourcepacks": {}}
    if state_path.exists():
        try:
            prev_state = json.loads(state_path.read_text(encoding="utf-8"))
        except Exception:
            pass

    backup_root = inst_dir / "backup" / ("sync_removed_" + time.strftime("%Y%m%d_%H%M%S"))

    print("\n--- MOD 同期 ---")
    new_mods, failed_mods = sync_group(desired_mods, inst_dir, "mods", prev_state.get("mods", {}), backup_root, args.dry_run)
    all_failed = list(failed_mods)

    # Check any extra unmanaged .jar files left in mods/ (keep client-only AND their library deps!)
    mods_dir = inst_dir / "mods"
    if mods_dir.is_dir():
        desired_lower = {e["filename"].lower() for e in desired_mods}
        all_jars = sorted(mods_dir.glob("*.jar"))
        extra_jars = [p for p in all_jars if p.name.lower() not in desired_lower]
        if extra_jars:
            print(f"\n--- 追加MODチェック ({len(extra_jars)} 個のサーバー外MODを検査中) ---")
            client_ok, server_req, unknown = classify_extra_mods(
                extra_jars, manifest.get("client_allowed_patterns") or []
            )

            # Build mod metadata index so library dependencies of kept mods are never quarantined!
            meta_cache = {}
            jar_by_modid = {}
            for p in all_jars:
                meta = parse_mod_metadata(p)
                meta_cache[p] = meta
                for mid in meta[0]:
                    jar_by_modid.setdefault(mid, []).append(p)

            seed_jars = {p for p in all_jars if p.name.lower() in desired_lower} | {p for p, _ in client_ok}
            needed_extra = collect_required_closure(seed_jars, meta_cache, jar_by_modid)
            if needed_extra:
                kept_paths = {p for p, _ in client_ok}
                new_server_req = []
                for p, reason in server_req:
                    if p in needed_extra:
                        client_ok.append((p, "依存ライブラリとして自動維持"))
                        kept_paths.add(p)
                    else:
                        new_server_req.append((p, reason))
                server_req = new_server_req

                new_unknown = []
                for p, reason in unknown:
                    if p in needed_extra:
                        client_ok.append((p, "依存ライブラリとして自動維持"))
                        kept_paths.add(p)
                    else:
                        new_unknown.append((p, reason))
                unknown = new_unknown

            for p, reason in client_ok:
                print(f"  [そのまま維持] {p.name} ({reason})")
            for p, reason in server_req:
                print(f"  [⚠️ 接続不可/自動退避] {p.name} ({reason})")
                if not args.dry_run:
                    bdir = backup_root / "incompatible_mods"
                    bdir.mkdir(parents=True, exist_ok=True)
                    shutil.move(str(p), str(bdir / p.name))
            if unknown:
                print("\n  [?] サーバーに無く、クライアント専用か自動判定できないMODが見つかりました:")
                for p, _ in unknown:
                    print(f"      - {p.name}")
                if args.dry_run:
                    print("  [DryRun] 実実行時はこれらを退避するか確認します。")
                else:
                    ans = input("  これらが両側MODだと接続エラーになります。バックアップへ退避しますか？ (Y/n): ").strip().lower()
                    if ans in ("", "y", "yes"):
                        bdir = backup_root / "unknown_extra_mods"
                        bdir.mkdir(parents=True, exist_ok=True)
                        for p, _ in unknown:
                            shutil.move(str(p), str(bdir / p.name))
                            print(f"  [退避] {p.name}")
                    else:
                        print("  そのまま残しました（もし接続エラーが出たら外してください）。")

    new_rps = {}
    if manifest.get("resourcepacks"):
        print("\n--- ResourcePack 同期 ---")
        new_rps, failed_rps = sync_group(
            manifest["resourcepacks"], inst_dir, "resourcepacks", prev_state.get("resourcepacks", {}), backup_root, args.dry_run
        )
        all_failed.extend(failed_rps)

    new_cfg_sha1 = prev_state.get("config_bundle_sha1", "")
    cb = manifest.get("config_bundle")
    if cb and cb.get("sha1"):
        print("\n--- Config (バランス調整設定) 同期 ---")
        target_sha1 = cb["sha1"].lower()
        if new_cfg_sha1 == target_sha1:
            print(f"  => config: 最新済み ({cb['file_count']} ファイル)")
        elif args.dry_run:
            print(f"  [DryRun/Config] {cb['filename']} ({cb['file_count']} ファイル) を適用予定")
        else:
            tmp_zip = inst_dir / "config_bundle.zip.downloading"
            try:
                if local_repo_root is not None:
                    shutil.copy2(local_repo_root / cb["filename"], tmp_zip)
                else:
                    print(f"  [DL] {cb['filename']} を取得中...")
                    download_file(f"{raw_base}/{cb['filename']}", tmp_zip)
                if sha1_file(tmp_zip) != target_sha1:
                    tmp_zip.unlink(missing_ok=True)
                    print("  [失敗/Config] ハッシュ不一致のためスキップしました")
                else:
                    with zipfile.ZipFile(tmp_zip, "r") as zf:
                        for member in zf.namelist():
                            if member.endswith("/") or ".." in Path(member).parts:
                                continue
                            dest = inst_dir / member
                            dest.parent.mkdir(parents=True, exist_ok=True)
                            dest.write_bytes(zf.read(member))
                    tmp_zip.unlink(missing_ok=True)
                    new_cfg_sha1 = target_sha1
                    print(f"  => config: {cb['file_count']} ファイルを一括同期しました")
            except Exception as ex:
                tmp_zip.unlink(missing_ok=True)
                print(f"  [失敗/Config] {ex}")

    # Final dependency verification (restore from current run's backup if accidentally removed)
    missing_deps = []
    if mods_dir.is_dir() and not args.dry_run:
        present_jars = sorted(mods_dir.glob("*.jar"))
        provided_all = set()
        req_map = {}
        for p in present_jars:
            prov, req, _ = parse_mod_metadata(p)
            provided_all |= prov
            if req:
                req_map[p.name] = req

        # Build backup lookup from this run only
        backup_jars = {}
        if backup_root.is_dir():
            for bp in backup_root.rglob("*.jar"):
                bprov, _, _ = parse_mod_metadata(bp)
                for mid in bprov:
                    backup_jars.setdefault(mid, bp)

        restored_any = False
        changed = True
        while changed:
            changed = False
            for src_name, reqs in list(req_map.items()):
                for dep in reqs:
                    if dep not in provided_all and dep in backup_jars:
                        bp = backup_jars.pop(dep)
                        dest = mods_dir / bp.name
                        if not dest.exists():
                            shutil.move(str(bp), str(dest))
                            print(f"  [依存自動復元] {dest.name} (要求元: {src_name} -> {dep})")
                            bprov, breq, _ = parse_mod_metadata(dest)
                            provided_all |= bprov
                            if breq:
                                req_map[dest.name] = breq
                            restored_any = True
                            changed = True

        for src_name, reqs in sorted(req_map.items()):
            for dep in sorted(reqs):
                if dep not in provided_all:
                    missing_deps.append((src_name, dep))

    if not args.dry_run:
        state_path.write_text(
            json.dumps(
                {
                    "updated_at": manifest["updated_at"],
                    "mods": new_mods,
                    "resourcepacks": new_rps,
                    "config_bundle_sha1": new_cfg_sha1,
                },
                indent=2,
            )
            + "\n",
            encoding="utf-8",
        )

    print("\n========================================================")
    if all_failed or missing_deps:
        print("  [警告] 同期は完了しましたが、未解決の問題があります！")
        if all_failed:
            print(f"  - ダウンロード失敗 ({len(all_failed)} 件): 次回再実行で自動リトライします")
            for f in all_failed:
                print(f"      * {f}")
        if missing_deps:
            print(f"  - 不足している依存MOD ({len(missing_deps)} 件):")
            for src_name, dep in missing_deps:
                print(f"      * {src_name} が '{dep}' を要求しています")
        print("  -> これらを解決してから Minecraft を起動してください。")
    else:
        print("  同期完了！Minecraft を起動してサーバーへ接続できます！")
    print("========================================================")


if __name__ == "__main__":
    main()
