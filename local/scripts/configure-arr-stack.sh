#!/usr/bin/env bash
set -euo pipefail

# Wire the *arr stack together after the Compose stack is up:
#   - qBittorrent: ensure a persistent admin password exists (saved in
#     local/.env as QBITTORRENT_PASSWORD) instead of the rotating temporary one
#   - Radarr/Sonarr: add the /data/movies and /data/tv root folders,
#     qBittorrent/SABnzbd download clients, and /downloads -> /data/downloads
#     remote path mappings so imports hardlink instead of copying
#   - Seerr: add Radarr and Sonarr, and finish initialization if Jellyfin is
#     already connected (Seerr's Jellyfin sign-in itself still happens in the UI)
#
# Idempotent; called by provision.sh after the stack starts, and safe to run
# manually on a running node.

SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
LOCAL_DIR="$(dirname "$SCRIPT_DIR")"
ENV_FILE="$LOCAL_DIR/.env"

if [ ! -f "$ENV_FILE" ]; then
  echo "WARNING: $ENV_FILE not found; skipping *arr stack configuration." >&2
  exit 0
fi
if ! command -v python3 >/dev/null 2>&1; then
  echo "WARNING: python3 not found; skipping *arr stack configuration." >&2
  exit 0
fi

HOMELAB_IP="$(grep -E '^HOMELAB_IP=' "$ENV_FILE" | tail -n1 | cut -d= -f2- || true)"
DOMAIN="$(grep -E '^DOMAIN=' "$ENV_FILE" | tail -n1 | cut -d= -f2- || true)"
if [ -z "$HOMELAB_IP" ] || [ -z "$DOMAIN" ]; then
  echo "WARNING: HOMELAB_IP or DOMAIN missing from $ENV_FILE; skipping *arr stack configuration." >&2
  exit 0
fi

python3 - "$LOCAL_DIR" "$ENV_FILE" "$HOMELAB_IP" "$DOMAIN" <<'PY'
import http.cookiejar
import json
import os
import re
import secrets
import subprocess
import sys
import time
import urllib.error
import urllib.parse
import urllib.request

LOCAL_DIR, ENV_FILE, HOMELAB_IP, DOMAIN = sys.argv[1:5]
QBT_URL = f"http://{HOMELAB_IP}:8080"
SAB_URL = f"http://{HOMELAB_IP}:8081"
RADARR_URL = f"http://{HOMELAB_IP}:7878"
SONARR_URL = f"http://{HOMELAB_IP}:8989"
SEERR_URL = f"http://{HOMELAB_IP}:5055"
WAIT_SECONDS = 120


def log(msg):
    print(f"  - {msg}", flush=True)


def warn(msg):
    print(f"  WARNING: {msg}", file=sys.stderr, flush=True)


def request(method, url, headers=None, body=None, form=None, opener=None,
            timeout=10):
    headers = dict(headers or {})
    data = None
    if body is not None:
        data = json.dumps(body).encode()
        headers.setdefault("Content-Type", "application/json")
    elif form is not None:
        data = urllib.parse.urlencode(form).encode()
        headers.setdefault("Content-Type", "application/x-www-form-urlencoded")
    req = urllib.request.Request(url, data=data, headers=headers, method=method)
    try:
        open_fn = opener.open if opener else urllib.request.urlopen
        with open_fn(req, timeout=timeout) as resp:
            raw = resp.read()
            try:
                parsed = json.loads(raw) if raw else None
            except Exception:
                parsed = raw.decode(errors="replace")
            return resp.status, parsed
    except urllib.error.HTTPError as e:
        raw = e.read()
        try:
            parsed = json.loads(raw) if raw else None
        except Exception:
            parsed = raw.decode(errors="replace")
        return e.code, parsed


def url_up(url):
    try:
        urllib.request.urlopen(url, timeout=3)
        return True
    except urllib.error.HTTPError:
        return True
    except Exception:
        return False


def wait_up(url, timeout=WAIT_SECONDS):
    deadline = time.time() + timeout
    while time.time() < deadline:
        if url_up(url):
            return True
        time.sleep(2)
    return False


def read_env_value(key):
    with open(ENV_FILE) as f:
        for line in f:
            if line.startswith(key + "="):
                return line.rstrip("\n").split("=", 1)[1]
    return ""


def set_env_value(key, value, comment=None):
    with open(ENV_FILE) as f:
        lines = f.readlines()
    found = False
    for i, line in enumerate(lines):
        if line.startswith(key + "="):
            lines[i] = f"{key}={value}\n"
            found = True
    if not found:
        if lines and not lines[-1].endswith("\n"):
            lines[-1] += "\n"
        if comment:
            lines.append(f"\n{comment}\n")
        lines.append(f"{key}={value}\n")
    st = os.stat(ENV_FILE)
    tmp = ENV_FILE + ".tmp"
    with open(tmp, "w") as f:
        f.writelines(lines)
    os.chmod(tmp, 0o600)
    try:
        os.chown(tmp, st.st_uid, st.st_gid)
    except PermissionError:
        pass
    os.replace(tmp, ENV_FILE)


# ------------------------------------------------------------ qBittorrent --
def qbit_login(password):
    jar = http.cookiejar.CookieJar()
    opener = urllib.request.build_opener(
        urllib.request.HTTPCookieProcessor(jar))
    status, _ = request("POST", f"{QBT_URL}/api/v2/auth/login", opener=opener,
                        form={"username": "admin", "password": password})
    return opener, jar, status


def qbit_temp_password():
    try:
        logs = subprocess.check_output(
            ["docker", "logs", "qbittorrent"],
            stderr=subprocess.STDOUT, text=True,
        )
    except Exception:
        return None
    m = re.search(r"temporary password is provided for this session: (\S+)", logs)
    return m.group(1) if m else None


qbit_password = None
if wait_up(f"{QBT_URL}/api/v2/app/version"):
    existing = read_env_value("QBITTORRENT_PASSWORD")
    opener = None
    if existing:
        opener, jar, status = qbit_login(existing)
        if status in (200, 204) and len(jar) > 0:
            qbit_password = existing
            log("qBittorrent password already configured")
    if not qbit_password:
        temp = qbit_temp_password()
        if temp:
            opener, jar, status = qbit_login(temp)
            if status in (200, 204) and len(jar) > 0:
                new_password = secrets.token_urlsafe(24)
                status, _ = request(
                    "POST", f"{QBT_URL}/api/v2/app/setPreferences",
                    opener=opener,
                    form={"json": json.dumps({"web_ui_password": new_password})},
                )
                verify_opener, verify_jar, verify_status = qbit_login(new_password)
                if status == 200 and verify_status in (200, 204) and len(verify_jar) > 0:
                    set_env_value(
                        "QBITTORRENT_PASSWORD", new_password,
                        "# qBittorrent WebUI admin password (configured for the *arr stack)",
                    )
                    qbit_password = new_password
                    log("qBittorrent admin password set and saved to local/.env")
                else:
                    warn("could not persist the qBittorrent admin password")
    if not qbit_password:
        warn("qBittorrent login failed; skipping download-client setup")
else:
    warn("qBittorrent API did not come up; skipping download-client setup")


# ---------------------------------------------------------------- SABnzbd ---
sab_key = None
sab_ini_path = os.path.join(LOCAL_DIR, ".sabnzbd", "config", "sabnzbd.ini")
sab_ini = None
deadline = time.time() + WAIT_SECONDS
while time.time() < deadline:
    try:
        with open(sab_ini_path) as f:
            sab_ini = f.read()
        m = re.search(r"^api_key = (\S+)", sab_ini, re.M)
        if m:
            sab_key = m.group(1)
            break
    except OSError:
        pass
    time.sleep(2)

if not sab_key:
    warn("SABnzbd config not ready; skipping Usenet client setup")
else:
    def get_ini_misc_value(text, key):
        m = re.search(r"^" + re.escape(key) + r" = ?(.*)$", text, re.M)
        return m.group(1).strip() if m else None

    def set_ini_misc_value(text, key, value):
        head, sep, tail = text.partition("\n[logging]")
        if re.search(r"^" + re.escape(key) + r" = ?.*$", head, re.M):
            head = re.sub(
                r"^" + re.escape(key) + r" = ?.*$",
                f"{key} = {value}", head, count=1, flags=re.M,
            )
        else:
            head = head.rstrip("\n") + f"\n{key} = {value}\n"
        return head + sep + tail

    original_ini = sab_ini
    whitelist = [x.strip() for x in
                 (get_ini_misc_value(sab_ini, "host_whitelist") or "").split(",")
                 if x.strip()]
    new_whitelist = list(whitelist)
    for needed in ("sabnzbd", "sabnzbd:8080", f"sabnzbd.{DOMAIN}",
                   HOMELAB_IP, f"{HOMELAB_IP}:8081", "localhost", "127.0.0.1"):
        if needed not in new_whitelist:
            new_whitelist.append(needed)
    if new_whitelist != whitelist:
        sab_ini = set_ini_misc_value(
            sab_ini, "host_whitelist", ",".join(new_whitelist) + ",")
    if get_ini_misc_value(sab_ini, "download_dir") != "/downloads/incomplete":
        sab_ini = set_ini_misc_value(sab_ini, "download_dir", "/downloads/incomplete")
    if get_ini_misc_value(sab_ini, "complete_dir") != "/downloads/complete":
        sab_ini = set_ini_misc_value(sab_ini, "complete_dir", "/downloads/complete")
    if sab_ini != original_ini:
        st = os.stat(sab_ini_path)
        tmp = sab_ini_path + ".tmp"
        with open(tmp, "w") as f:
            f.write(sab_ini)
        os.chmod(tmp, 0o600)
        try:
            os.chown(tmp, st.st_uid, st.st_gid)
        except PermissionError:
            pass
        os.replace(tmp, sab_ini_path)
        log("updated SABnzbd host whitelist/download paths; restarting SABnzbd")
        subprocess.run(["docker", "compose", "restart", "sabnzbd"],
                       cwd=LOCAL_DIR, stdout=subprocess.DEVNULL,
                       stderr=subprocess.DEVNULL, check=False)

    def sab_api(mode, extra=None):
        params = {"mode": mode, "output": "json", "apikey": sab_key}
        if extra:
            params.update(extra)
        return request("GET", f"{SAB_URL}/api?{urllib.parse.urlencode(params)}")

    deadline = time.time() + WAIT_SECONDS
    sab_ready = False
    while time.time() < deadline:
        try:
            status, version = sab_api("version")
            if status == 200 and isinstance(version, dict) and version.get("version"):
                sab_ready = True
                break
        except Exception:
            pass
        time.sleep(2)

    if not sab_ready:
        warn("SABnzbd API did not come up; skipping Usenet client setup")
    else:
        log("SABnzbd API ready")
        if not read_env_value("SABNZBD_PASSWORD"):
            sab_password = secrets.token_urlsafe(24)
            st1, _ = sab_api("set_config", {
                "section": "misc", "keyword": "username", "value": "admin"})
            st2, _ = sab_api("set_config", {
                "section": "misc", "keyword": "password", "value": sab_password})
            if st1 == 200 and st2 == 200:
                set_env_value(
                    "SABNZBD_PASSWORD", sab_password,
                    "# SABnzbd WebUI admin password (configured for the *arr stack)",
                )
                log("SABnzbd WebUI admin password set and saved to local/.env")
            else:
                warn("could not set SABnzbd WebUI credentials")
        else:
            log("SABnzbd WebUI password already configured")

        status, cat_cfg = sab_api("get_config", {"section": "categories"})
        existing_cats = set()
        if status == 200 and isinstance(cat_cfg, dict):
            existing_cats = {
                c.get("name") for c in
                (cat_cfg.get("config", {}).get("categories") or [])}
        for order, cat_name in enumerate(("radarr", "tv-sonarr"), start=20):
            if cat_name not in existing_cats:
                status, _ = sab_api("set_config", {
                    "section": "categories", "keyword": cat_name,
                    "name": cat_name, "order": str(order), "dir": "",
                    "newzbin": cat_name,
                })
                if status == 200:
                    log(f"added SABnzbd category {cat_name}")
                else:
                    warn(f"could not add SABnzbd category {cat_name}")


# ------------------------------------------------------------ Radarr/Sonarr --
def read_api_key(config_path):
    deadline = time.time() + WAIT_SECONDS
    while time.time() < deadline:
        try:
            with open(config_path) as f:
                text = f.read()
            m = re.search(r"<ApiKey>([^<]+)</ApiKey>", text)
            if m:
                return m.group(1)
        except OSError:
            pass
        time.sleep(2)
    return None


def wait_app(url, headers, api_version="v3"):
    deadline = time.time() + WAIT_SECONDS
    while time.time() < deadline:
        try:
            status, _ = request("GET", f"{url}/api/{api_version}/system/status",
                                headers=headers)
            if status == 200:
                return True
        except Exception:
            pass
        time.sleep(2)
    return False


def ensure_root_folder(url, headers, path):
    status, folders = request("GET", f"{url}/api/v3/rootfolder", headers=headers)
    if status == 200 and any(
            os.path.normpath(f.get("path", "")) == path for f in folders or []):
        log(f"{path} root folder already exists")
        return
    status, resp = request("POST", f"{url}/api/v3/rootfolder", headers=headers,
                           body={"path": path})
    if status in (200, 201):
        log(f"added root folder {path}")
    else:
        warn(f"could not add root folder {path} (HTTP {status}: {resp})")


def ensure_remote_path_mapping(url, headers, host, remote_path, local_path):
    status, mappings = request("GET", f"{url}/api/v3/remotepathmapping",
                               headers=headers)
    if status == 200 and any(
            m.get("host") == host
            and os.path.normpath(m.get("remotePath", "")) == remote_path
            and os.path.normpath(m.get("localPath", "")) == local_path
            for m in mappings or []):
        log(f"remote path mapping {host}: {remote_path} -> {local_path} already exists")
        return
    status, resp = request(
        "POST", f"{url}/api/v3/remotepathmapping", headers=headers,
        body={"host": host, "remotePath": remote_path,
              "localPath": local_path})
    if status in (200, 201):
        log(f"added remote path mapping {host}: {remote_path} -> {local_path}")
    else:
        warn(f"could not add remote path mapping for {host} (HTTP {status}: {resp})")


def migrate_root_folder(url, headers, app, old_path, new_path, items_path,
                        editor_path, id_field, ids_field, label):
    status, folders = request("GET", f"{url}/api/v3/rootfolder",
                              headers=headers)
    if status != 200 or not isinstance(folders, list):
        return
    old = next((f for f in folders
                if os.path.normpath(f.get("path", "")) == old_path), None)
    if not old:
        return
    status, items = request("GET", f"{url}{items_path}", headers=headers)
    affected = []
    if status == 200 and isinstance(items, list):
        for item in items:
            root = os.path.normpath(item.get("rootFolderPath", ""))
            item_path = item.get("path", "")
            if root == old_path or item_path.startswith(old_path.rstrip("/") + "/"):
                affected.append(item)
    if affected:
        ids = [item.get(id_field) for item in affected]
        st, resp = request("PUT", f"{url}{editor_path}", headers=headers,
                           body={ids_field: ids, "rootFolderPath": new_path,
                                 "moveFiles": False})
        if st in (200, 201, 202, 204):
            log(f"migrated {len(ids)} {label} from {old_path} to {new_path}")
        else:
            warn(f"could not migrate {app} {label} to {new_path} (HTTP {st}: {resp})")
            return
    # Only remove the old root folder if nothing still references it.
    status, items = request("GET", f"{url}{items_path}", headers=headers)
    remaining = []
    if status == 200 and isinstance(items, list):
        remaining = [
            item for item in items
            if os.path.normpath(item.get("rootFolderPath", "")) == old_path
            or item.get("path", "").startswith(old_path.rstrip("/") + "/")
        ]
    if not remaining:
        old_id = old.get("id")
        st, resp = request("DELETE", f"{url}/api/v3/rootfolder/{old_id}",
                           headers=headers)
        if st in (200, 201, 202, 204):
            log(f"removed old {app} root folder {old_path}")
        else:
            warn(f"could not remove old {app} root folder {old_path} (HTTP {st}: {resp})")


def ensure_qbit_download_client(url, headers, app, category, share):
    status, clients = request("GET", f"{url}/api/v3/downloadclient",
                              headers=headers)
    if status == 200 and any(
            c.get("implementation", "").lower() == "qbittorrent"
            for c in clients or []):
        log(f"{app} qBittorrent download client already exists")
        return
    if not qbit_password:
        warn(f"skipping {app} qBittorrent download client (no qBittorrent password)")
        return
    status, schema = request("GET", f"{url}/api/v3/downloadclient/schema",
                             headers=headers)
    template = None
    if status == 200:
        template = next(
            (s for s in schema or []
             if s.get("implementation") == "QBittorrent"), None)
    if not template:
        warn(f"could not read {app} qBittorrent client schema")
        return
    payload = dict(template)
    payload.pop("id", None)
    payload.update({
        "enable": True,
        "protocol": "torrent",
        "priority": 1,
        "removeCompletedDownloads": True,
        "removeFailedDownloads": True,
        "name": "qBittorrent",
        "implementation": "QBittorrent",
        "configContract": "QBittorrentSettings",
        "tags": [],
    })
    category_field = "movieCategory" if app == "radarr" else "tvCategory"
    category_import_field = ("movieImportedCategory" if app == "radarr"
                             else "tvImportedCategory")
    field_values = {
        "host": "qbittorrent",
        "port": 8080,
        "useSsl": False,
        "urlBase": "",
        "apiKey": "",
        "username": "admin",
        "password": qbit_password,
        category_field: category,
        category_import_field: "",
    }
    fields = []
    for field in payload.get("fields", []):
        field = dict(field)
        if field.get("name") in field_values:
            field["value"] = field_values[field["name"]]
        fields.append(field)
    payload["fields"] = fields
    status, _ = request("POST", f"{url}/api/v3/downloadclient/test",
                        headers=headers, body=payload)
    if status not in (200, 201, 204):
        warn(f"{app} qBittorrent connection test failed (HTTP {status}); skipping client")
        return
    status, resp = request("POST", f"{url}/api/v3/downloadclient",
                           headers=headers, body=payload)
    if status in (200, 201):
        log(f"added qBittorrent download client to {app}")
    else:
        warn(f"could not add qBittorrent to {app} (HTTP {status}: {resp})")


def ensure_sabnzbd_download_client(url, headers, app, category, api_key):
    status, clients = request("GET", f"{url}/api/v3/downloadclient",
                              headers=headers)
    if status == 200 and any(
            c.get("implementation", "").lower() == "sabnzbd"
            for c in clients or []):
        log(f"{app} SABnzbd download client already exists")
        return
    if not api_key:
        warn(f"skipping {app} SABnzbd download client (SABnzbd not ready)")
        return
    status, schema = request("GET", f"{url}/api/v3/downloadclient/schema",
                             headers=headers)
    template = None
    if status == 200:
        template = next(
            (s for s in schema or []
             if s.get("implementation") == "Sabnzbd"), None)
    if not template:
        warn(f"could not read {app} SABnzbd client schema")
        return
    payload = dict(template)
    payload.pop("id", None)
    payload.update({
        "enable": True,
        "protocol": "usenet",
        "priority": 1,
        "removeCompletedDownloads": True,
        "removeFailedDownloads": True,
        "name": "SABnzbd",
        "implementation": "Sabnzbd",
        "configContract": "SabnzbdSettings",
        "tags": [],
    })
    category_field = "movieCategory" if app == "radarr" else "tvCategory"
    field_values = {
        "host": "sabnzbd",
        "port": 8080,
        "useSsl": False,
        "urlBase": "",
        "apiKey": api_key,
        "username": "",
        "password": "",
        category_field: category,
    }
    fields = []
    for field in payload.get("fields", []):
        field = dict(field)
        if field.get("name") in field_values:
            field["value"] = field_values[field["name"]]
        fields.append(field)
    payload["fields"] = fields
    status, _ = request("POST", f"{url}/api/v3/downloadclient/test",
                        headers=headers, body=payload)
    if status not in (200, 201, 204):
        warn(f"{app} SABnzbd connection test failed (HTTP {status}); skipping client")
        return
    status, resp = request("POST", f"{url}/api/v3/downloadclient",
                           headers=headers, body=payload)
    if status in (200, 201):
        log(f"added SABnzbd download client to {app}")
    else:
        warn(f"could not add SABnzbd to {app} (HTTP {status}: {resp})")


def enforce_1080p_limits(url, headers, app):
    # Cap 1080p releases at 35 MB/min = ~2.1 GB/hour.
    status, definitions = request("GET", f"{url}/api/v3/qualitydefinition",
                                  headers=headers)
    if status == 200 and isinstance(definitions, list):
        changed_count = 0
        for definition in definitions:
            qname = (definition.get("quality") or {}).get("name", "")
            if "1080p" not in qname:
                continue
            if (definition.get("minSize") != 0
                    or definition.get("preferredSize") != 30
                    or definition.get("maxSize") != 35):
                definition["minSize"] = 0
                definition["preferredSize"] = 30
                definition["maxSize"] = 35
                did = definition.get("id")
                st, resp = request(
                    "PUT", f"{url}/api/v3/qualitydefinition/{did}",
                    headers=headers, body=definition)
                if st in (200, 201, 202, 204):
                    changed_count += 1
                else:
                    warn(f"could not update {app} quality definition {qname} (HTTP {st}: {resp})")
        log(f"{app} 1080p size cap set to 35 MB/min (~2.1 GB/hour)")

    def allowed_name(name):
        return "1080p" in name and "remux" not in name.lower()

    status, profiles = request("GET", f"{url}/api/v3/qualityprofile",
                               headers=headers)
    if status != 200 or not isinstance(profiles, list):
        warn(f"could not read {app} quality profiles")
        return
    hd_profile = next(
        (p for p in profiles if p.get("name") == "HD-1080p"), None)
    ref_cutoff = hd_profile.get("cutoff") if hd_profile else None
    for profile in profiles:
        before = json.dumps(profile.get("items"))
        cutoff_changed = False
        for item in profile.get("items", []):
            children = item.get("items") or []
            if children:
                child_allowed = False
                for child in children:
                    cname = (child.get("quality") or {}).get("name", "")
                    child["allowed"] = allowed_name(cname)
                    if child["allowed"]:
                        child_allowed = True
                item["allowed"] = child_allowed
            else:
                qname = (item.get("quality") or {}).get("name", "")
                item["allowed"] = allowed_name(qname)
        if ref_cutoff is not None and profile.get("cutoff") != ref_cutoff:
            profile["cutoff"] = ref_cutoff
            cutoff_changed = True
        if json.dumps(profile.get("items")) != before or cutoff_changed:
            pid = profile.get("id")
            st, resp = request(
                "PUT", f"{url}/api/v3/qualityprofile/{pid}",
                headers=headers, body=profile)
            if st not in (200, 201, 202, 204):
                warn(f"could not update {app} profile {profile.get('name')} (HTTP {st}: {resp})")
    log(f"{app} quality profiles restricted to 1080p (remux/4K/720p disabled)")


def pick_profile(url, headers):
    status, profiles = request("GET", f"{url}/api/v3/qualityprofile",
                               headers=headers)
    if status == 200 and profiles:
        for profile in profiles:
            if profile.get("name") == "HD-1080p":
                return profile["id"], profile["name"]
        return profiles[0]["id"], profiles[0]["name"]
    return 1, "Any"


def ensure_arr_auth(url, headers, app, env_key, api_version="v3"):
    status, host = request("GET", f"{url}/api/{api_version}/config/host",
                           headers=headers)
    if status != 200 or not isinstance(host, dict):
        warn(f"could not read {app} host config")
        return
    changed = False
    method = str(host.get("authenticationMethod", "")).lower()
    if method == "forms":
        log(f"{app} authentication already enabled (Forms)")
    else:
        password = read_env_value(env_key)
        if not password:
            password = secrets.token_urlsafe(24)
            set_env_value(
                env_key, password,
                f"# {app.capitalize()} WebUI password (configured for the *arr stack)",
            )
        host["authenticationMethod"] = "forms"
        host["authenticationRequired"] = "enabled"
        host["username"] = "stevo"
        host["password"] = password
        host["passwordConfirmation"] = password
        changed = True
    # Allow the public hostname, the compose service name (for Seerr),
    # the LAN IP, and localhost while keeping host-header filtering enabled.
    allowed = [h.strip() for h in str(host.get("allowedHosts", "")).split(",")
               if h.strip()]
    for needed in (f"*.{DOMAIN}", app, HOMELAB_IP, "localhost"):
        if needed not in allowed:
            allowed.append(needed)
            changed = True
    if changed:
        host["allowedHosts"] = ",".join(allowed)
        status, resp = request("PUT", f"{url}/api/{api_version}/config/host",
                               headers=headers, body=host)
        if status in (200, 202, 204):
            if method != "forms":
                log(f"{app} Forms authentication enabled (saved to local/.env as {env_key})")
            log(f"{app} allowed hosts updated")
        else:
            warn(f"could not update {app} host config (HTTP {status}: {resp})")
    else:
        log(f"{app} host config already hardened")


radarr_key = read_api_key(os.path.join(LOCAL_DIR, ".radarr", "config", "config.xml"))
sonarr_key = read_api_key(os.path.join(LOCAL_DIR, ".sonarr", "config", "config.xml"))
# Send an always-allowed Host header so API calls still work once host-header
# filtering (AllowedHosts) is enabled.
radarr_headers = (
    {"X-Api-Key": radarr_key, "Host": f"radarr.{DOMAIN}"} if radarr_key else {})
sonarr_headers = (
    {"X-Api-Key": sonarr_key, "Host": f"sonarr.{DOMAIN}"} if sonarr_key else {})

radarr_profile = (1, "Any")
sonarr_profile = (1, "Any")

if radarr_key and wait_app(RADARR_URL, radarr_headers):
    ensure_arr_auth(RADARR_URL, radarr_headers, "radarr", "RADARR_PASSWORD")
    enforce_1080p_limits(RADARR_URL, radarr_headers, "radarr")
    ensure_root_folder(RADARR_URL, radarr_headers, "/data/movies")
    migrate_root_folder(RADARR_URL, radarr_headers, "radarr", "/movies",
                        "/data/movies", "/api/v3/movie", "/api/v3/movie/editor",
                        "id", "movieIds", "movies")
    ensure_qbit_download_client(RADARR_URL, radarr_headers, "radarr", "radarr", None)
    ensure_sabnzbd_download_client(RADARR_URL, radarr_headers, "radarr", "radarr", sab_key)
    ensure_remote_path_mapping(RADARR_URL, radarr_headers, "qbittorrent",
                               "/downloads", "/data/downloads")
    ensure_remote_path_mapping(RADARR_URL, radarr_headers, "sabnzbd",
                               "/downloads", "/data/downloads")
    radarr_profile = pick_profile(RADARR_URL, radarr_headers)
else:
    warn("Radarr API did not come up; skipping Radarr setup")

if sonarr_key and wait_app(SONARR_URL, sonarr_headers):
    ensure_arr_auth(SONARR_URL, sonarr_headers, "sonarr", "SONARR_PASSWORD")
    enforce_1080p_limits(SONARR_URL, sonarr_headers, "sonarr")
    ensure_root_folder(SONARR_URL, sonarr_headers, "/data/tv")
    migrate_root_folder(SONARR_URL, sonarr_headers, "sonarr", "/tv",
                        "/data/tv", "/api/v3/series", "/api/v3/series/editor",
                        "id", "seriesIds", "series")
    ensure_qbit_download_client(SONARR_URL, sonarr_headers, "sonarr", "tv-sonarr", None)
    ensure_sabnzbd_download_client(SONARR_URL, sonarr_headers, "sonarr", "tv-sonarr", sab_key)
    ensure_remote_path_mapping(SONARR_URL, sonarr_headers, "qbittorrent",
                               "/downloads", "/data/downloads")
    ensure_remote_path_mapping(SONARR_URL, sonarr_headers, "sabnzbd",
                               "/downloads", "/data/downloads")
    sonarr_profile = pick_profile(SONARR_URL, sonarr_headers)
else:
    warn("Sonarr API did not come up; skipping Sonarr setup")


# ---------------------------------------------------------------- Prowlarr --
PROWLARR_URL = f"http://{HOMELAB_IP}:9696"
prowlarr_key = read_api_key(
    os.path.join(LOCAL_DIR, ".prowlarr", "config", "config.xml"))
prowlarr_headers = (
    {"X-Api-Key": prowlarr_key, "Host": f"prowlarr.{DOMAIN}"}
    if prowlarr_key else {})


def ensure_prowlarr_application(url, headers, app, base_url, api_key):
    status, apps = request("GET", f"{url}/api/v1/applications",
                           headers=headers)
    if status == 200 and any(
            a.get("name") == app or a.get("implementation") == app
            for a in apps or []):
        log(f"Prowlarr already has {app} configured")
        return
    if not api_key:
        warn(f"skipping Prowlarr {app} (missing {app} API key)")
        return
    status, schema = request("GET", f"{url}/api/v1/applications/schema",
                             headers=headers)
    template = None
    if status == 200:
        template = next(
            (s for s in schema or [] if s.get("implementation") == app), None)
    if not template:
        warn(f"could not read Prowlarr {app} application schema")
        return
    payload = dict(template)
    payload.pop("id", None)
    payload.pop("presets", None)
    payload.update({
        "name": app,
        "implementation": app,
        "implementationName": app,
        "configContract": f"{app}Settings",
        "enable": True,
        "syncLevel": template.get("syncLevel") or "fullSync",
        "tags": [],
    })
    field_values = {
        "prowlarrUrl": "http://prowlarr:9696",
        "baseUrl": base_url,
        "apiKey": api_key,
        "authUsername": "",
        "authPassword": "",
    }
    fields = []
    for field in payload.get("fields", []):
        field = dict(field)
        if field.get("name") in field_values:
            field["value"] = field_values[field["name"]]
        fields.append(field)
    payload["fields"] = fields
    status, _ = request("POST", f"{url}/api/v1/applications/test",
                        headers=headers, body=payload)
    if status not in (200, 201, 204):
        warn(f"Prowlarr {app} connection test failed (HTTP {status}); skipping application")
        return
    status, resp = request("POST", f"{url}/api/v1/applications",
                           headers=headers, body=payload)
    if status in (200, 201):
        log(f"connected {app} to Prowlarr")
    else:
        warn(f"could not connect {app} to Prowlarr (HTTP {status}: {resp})")


def ensure_flaresolverr_proxy(url, headers):
    # Byparr exposes the same /v1 API as FlareSolverr, so Prowlarr uses its
    # FlareSolverr proxy type. Prowlarr only applies a proxy to indexers
    # sharing a tag with it.
    tag_label = "byparr"
    status, tags = request("GET", f"{url}/api/v1/tag", headers=headers)
    tag = None
    if status == 200 and isinstance(tags, list):
        tag = next(
            (t for t in tags
             if str(t.get("label", "")).lower() == tag_label), None)
    if not tag:
        status, resp = request("POST", f"{url}/api/v1/tag",
                               headers=headers, body={"label": tag_label})
        if status not in (200, 201) or not isinstance(resp, dict):
            warn(f"could not create Prowlarr tag {tag_label} (HTTP {status}: {resp})")
            return
        tag = resp
    tag_id = tag.get("id")

    status, proxies = request("GET", f"{url}/api/v1/indexerproxy",
                              headers=headers)
    existing = None
    if status == 200 and isinstance(proxies, list):
        existing = next(
            (p for p in proxies
             if p.get("implementation") == "FlareSolverr"), None)

    status, schema = request("GET", f"{url}/api/v1/indexerproxy/schema",
                             headers=headers)
    template = None
    if status == 200:
        template = next(
            (s for s in schema or []
             if s.get("implementation") == "FlareSolverr"), None)
    if not template:
        warn("could not read Prowlarr FlareSolverr/Byparr schema")
        return

    payload = dict(existing or template)
    payload.pop("presets", None)
    payload.update({
        "name": "Byparr",
        "implementation": "FlareSolverr",
        "implementationName": "FlareSolverr",
        "configContract": "FlareSolverrSettings",
        "tags": [tag_id] if tag_id is not None else [],
    })
    fields = []
    for field in payload.get("fields", []):
        field = dict(field)
        if field.get("name") == "host":
            field["value"] = "http://byparr:8191/"
        elif field.get("name") == "requestTimeout":
            field["value"] = 120
        fields.append(field)
    payload["fields"] = fields

    # Byparr may still be starting its browser; retry the connection test.
    deadline = time.time() + WAIT_SECONDS
    test_ok = False
    while time.time() < deadline:
        status, _ = request("POST", f"{url}/api/v1/indexerproxy/test",
                            headers=headers, body=payload)
        if status in (200, 201, 204):
            test_ok = True
            break
        time.sleep(3)
    if not test_ok:
        warn("Prowlarr Byparr connection test failed; skipping proxy")
        return
    if existing and existing.get("id") is not None:
        proxy_id = existing["id"]
        status, resp = request("PUT", f"{url}/api/v1/indexerproxy/{proxy_id}",
                               headers=headers, body=payload)
        if status in (200, 201, 202, 204):
            log("updated Prowlarr indexer proxy to Byparr (tag: byparr)")
        else:
            warn(f"could not update Prowlarr Byparr proxy (HTTP {status}: {resp})")
    else:
        status, resp = request("POST", f"{url}/api/v1/indexerproxy",
                               headers=headers, body=payload)
        if status in (200, 201):
            log("connected Byparr to Prowlarr (tag: byparr)")
        else:
            warn(f"could not add Byparr to Prowlarr (HTTP {status}: {resp})")


if prowlarr_key and wait_app(PROWLARR_URL, prowlarr_headers, "v1"):
    ensure_arr_auth(PROWLARR_URL, prowlarr_headers, "prowlarr",
                    "PROWLARR_PASSWORD", "v1")
    ensure_flaresolverr_proxy(PROWLARR_URL, prowlarr_headers)
    ensure_prowlarr_application(
        PROWLARR_URL, prowlarr_headers, "Radarr", "http://radarr:7878",
        radarr_key)
    ensure_prowlarr_application(
        PROWLARR_URL, prowlarr_headers, "Sonarr", "http://sonarr:8989",
        sonarr_key)
else:
    warn("Prowlarr API did not come up; skipping Prowlarr setup")


# ------------------------------------------------------------------ Seerr --
seerr_settings_path = os.path.join(LOCAL_DIR, ".seerr", "config", "settings.json")
seerr_api_key = None
deadline = time.time() + WAIT_SECONDS
while time.time() < deadline:
    try:
        with open(seerr_settings_path) as f:
            seerr_settings = json.load(f)
        seerr_api_key = (seerr_settings.get("main") or {}).get("apiKey")
        if seerr_api_key:
            break
    except Exception:
        pass
    time.sleep(2)

if not seerr_api_key:
    warn("Seerr settings not ready; skipping Seerr setup")
elif not wait_up(f"{SEERR_URL}/api/v1/status"):
    warn("Seerr API did not come up; skipping Seerr setup")
else:
    seerr_headers = {"X-Api-Key": seerr_api_key}
    if radarr_key:
        status, arrs = request("GET", f"{SEERR_URL}/api/v1/settings/radarr",
                               headers=seerr_headers)
        existing = next(
            (a for a in arrs or [] if a.get("hostname") == "radarr"), None) \
            if status == 200 else None
        if existing:
            if existing.get("activeDirectory") != "/data/movies":
                existing["activeDirectory"] = "/data/movies"
                rid = existing.get("id")
                st, resp = request(
                    "PUT", f"{SEERR_URL}/api/v1/settings/radarr/{rid}",
                    headers=seerr_headers, body=existing)
                if st in (200, 201, 204):
                    log("updated Seerr Radarr root path to /data/movies")
                else:
                    warn(f"could not update Seerr Radarr path (HTTP {st}: {resp})")
            else:
                log("Seerr already has Radarr configured")
        else:
            body = {
                "name": "Radarr",
                "hostname": "radarr",
                "port": 7878,
                "apiKey": radarr_key,
                "useSsl": False,
                "baseUrl": "",
                "activeProfileId": radarr_profile[0],
                "activeProfileName": radarr_profile[1],
                "activeDirectory": "/data/movies",
                "is4k": False,
                "minimumAvailability": "Released",
                "isDefault": True,
                "externalUrl": f"https://radarr.{DOMAIN}",
                "syncEnabled": True,
                "preventSearch": False,
            }
            status, resp = request("POST", f"{SEERR_URL}/api/v1/settings/radarr",
                                   headers=seerr_headers, body=body)
            if status in (200, 201):
                log("connected Radarr to Seerr")
            else:
                warn(f"could not connect Radarr to Seerr (HTTP {status}: {resp})")
    if sonarr_key:
        status, arrs = request("GET", f"{SEERR_URL}/api/v1/settings/sonarr",
                               headers=seerr_headers)
        existing = next(
            (a for a in arrs or [] if a.get("hostname") == "sonarr"), None) \
            if status == 200 else None
        if existing:
            if existing.get("activeDirectory") != "/data/tv":
                existing["activeDirectory"] = "/data/tv"
                sid = existing.get("id")
                st, resp = request(
                    "PUT", f"{SEERR_URL}/api/v1/settings/sonarr/{sid}",
                    headers=seerr_headers, body=existing)
                if st in (200, 201, 204):
                    log("updated Seerr Sonarr root path to /data/tv")
                else:
                    warn(f"could not update Seerr Sonarr path (HTTP {st}: {resp})")
            else:
                log("Seerr already has Sonarr configured")
        else:
            body = {
                "name": "Sonarr",
                "hostname": "sonarr",
                "port": 8989,
                "apiKey": sonarr_key,
                "useSsl": False,
                "baseUrl": "",
                "activeProfileId": sonarr_profile[0],
                "activeProfileName": sonarr_profile[1],
                "activeDirectory": "/data/tv",
                "activeLanguageProfileId": 1,
                "is4k": False,
                "enableSeasonFolders": True,
                "isDefault": True,
                "externalUrl": f"https://sonarr.{DOMAIN}",
                "syncEnabled": True,
                "preventSearch": False,
            }
            status, resp = request("POST", f"{SEERR_URL}/api/v1/settings/sonarr",
                                   headers=seerr_headers, body=body)
            if status in (200, 201):
                log("connected Sonarr to Seerr")
            else:
                warn(f"could not connect Sonarr to Seerr (HTTP {status}: {resp})")
    # Seerr only becomes fully usable once Jellyfin has been connected.
    status, public = request("GET", f"{SEERR_URL}/api/v1/settings/public",
                             headers=seerr_headers)
    initialized = None
    if status == 200 and isinstance(public, dict):
        initialized = public.get("initialized")
    try:
        with open(seerr_settings_path) as f:
            fresh_settings = json.load(f)
        jf = fresh_settings.get("jellyfin") or {}
        jellyfin_connected = bool(jf.get("ip") and jf.get("apiKey"))
    except Exception:
        jellyfin_connected = False
    if jellyfin_connected and not initialized:
        status, resp = request("POST", f"{SEERR_URL}/api/v1/settings/initialize",
                               headers=seerr_headers, body={})
        if status in (200, 201, 204):
            log("initialized Seerr (Jellyfin already connected)")
        else:
            warn(f"could not initialize Seerr (HTTP {status}: {resp})")
    elif jellyfin_connected:
        log("Seerr already initialized with Jellyfin")
    else:
        log("Seerr still needs Jellyfin onboarding in the browser, then re-run this script")
    # Enable CSRF last, after the settings updates above (which use the API
    # key and would otherwise require a CSRF token).
    status, net = request("GET", f"{SEERR_URL}/api/v1/settings/network",
                          headers=seerr_headers)
    if status == 200 and isinstance(net, dict):
        if not net.get("trustProxy") or not net.get("csrfProtection"):
            net["trustProxy"] = True
            net["csrfProtection"] = True
            status, resp = request("POST", f"{SEERR_URL}/api/v1/settings/network",
                                   headers=seerr_headers, body=net)
            if status in (200, 201, 204):
                log("Seerr trustProxy and CSRF protection enabled")
            else:
                warn(f"could not update Seerr network settings (HTTP {status}: {resp})")
        else:
            log("Seerr trustProxy and CSRF protection already enabled")
    else:
        warn(f"could not read Seerr network settings (HTTP {status})")
PY

# Apps rewrite their config files with the process umask; re-assert private
# permissions after configuration so secrets stay owner-only.
for dir in "$LOCAL_DIR/.seerr/config" "$LOCAL_DIR/.radarr/config" \
  "$LOCAL_DIR/.sonarr/config" "$LOCAL_DIR/.qbittorrent/config" \
  "$LOCAL_DIR/.sabnzbd/config" "$LOCAL_DIR/.prowlarr/config"; do
  [ -d "$dir" ] && chmod -R u+rwX,go-rwx "$dir"
done
