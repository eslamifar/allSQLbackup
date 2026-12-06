"""Exercise the actual loopback web entry point using only disposable data."""
import http.cookiejar
import json
import os
import pathlib
import re
import subprocess
import tempfile
import time
import urllib.error
import urllib.parse
import urllib.request


with tempfile.TemporaryDirectory() as directory:
    root = pathlib.Path(directory)
    port = os.environ.get("SMOKE_PORT", "15817")
    settings = dict(os.environ, DataRoot=directory, ControlPort=port, ASPNETCORE_ENVIRONMENT="Production",
                    Tools__Rar=str(root / "not-installed.exe"))
    web = pathlib.Path("src/AllSqlBackup.Web/bin") / os.environ.get("CONFIGURATION", "Debug") / "net10.0/AllSqlBackup.Web.dll"
    client = urllib.request.build_opener(urllib.request.HTTPCookieProcessor(http.cookiejar.CookieJar()))
    base_url = f"http://127.0.0.1:{port}"

    def request(path, data=None, key=None, host=None, encoded_form=False):
        headers = {}
        payload = None
        if data is not None:
            if encoded_form:
                headers["Content-Type"] = "application/x-www-form-urlencoded"
                payload = urllib.parse.urlencode(data).encode()
            else:
                headers["Content-Type"] = "application/json"
                payload = json.dumps(data).encode()
        if key is not None:
            headers["X-Backup-Key"] = key
        if host is not None:
            headers["Host"] = host
        req = urllib.request.Request(base_url + path, data=payload, headers=headers)
        try:
            with client.open(req, timeout=4) as response:
                return response.status, response.read()
        except urllib.error.HTTPError as error:
            return error.code, error.read()

    with (root / "app.log").open("w") as log:
        proc = subprocess.Popen(["dotnet", str(web)], env=settings, stdout=log, stderr=log)
        try:
            for _ in range(90):
                if proc.poll() is not None:
                    raise RuntimeError("Web process exited. " + (root / "app.log").read_text()[-2500:])
                try:
                    code, login = request("/")
                    if code == 200 and b"Sign in" in login:
                        break
                except urllib.error.URLError:
                    pass
                time.sleep(0.15)
            else:
                raise RuntimeError("The Razor Pages login did not start")

            assert request("/api/jobs")[0] == 401
            assert request("/", host="example.invalid")[0] == 400
            assert request("/Login", {"ControlKey": "invalid"}, encoded_form=True)[0] == 400
            assert request("/site.css")[0] == 200
            csrf = re.search(rb'name="__RequestVerificationToken"[^>]+value="([^"]+)"', login)
            assert csrf, login
            key = (root / "control.token").read_text()
            code, dashboard = request("/Login", {
                "ControlKey": key, "__RequestVerificationToken": csrf.group(1).decode()
            }, encoded_form=True)
            assert code == 200 and b"Backup jobs" in dashboard, dashboard
            status, new_job = request("/Jobs/Create")
            assert status == 200
            assert b"Folder path" in new_job and b"FTP username" not in new_job
            assert len(re.findall(rb"<label[^>]*data-destination-credentials[^>]*hidden=", new_job)) == 2
            assert re.search(rb"<label[^>]*data-legacy-ftp[^>]*hidden=", new_job)
            assert len(re.findall(rb"<label data-db-credentials[^>]*>", new_job)) == 2
            assert not re.search(rb"<label[^>]*data-db-credentials[^>]*hidden=", new_job)
            assert re.search(rb"<details[^>]*data-sql-staging[^>]*>\s*<summary>", new_job)
            assert request("/backup-job-form.js")[0] == 200
            assert re.search(rb'<option[^>]*value="rar"[^>]*disabled=', new_job)
            csrf = re.search(rb'name="__RequestVerificationToken"[^>]+value="([^"]+)"', new_job)
            assert csrf, new_job
            status, windows_auth_form = request("/Jobs/Create", {
                "__RequestVerificationToken": csrf.group(1).decode(),
                "Form.Engine": "sqlserver", "Form.Host": "127.0.0.1", "Form.Port": 1,
                "Form.Integrated": "true", "Form.Password": "unused-db-password",
                "Form.DestinationKind": "share", "Form.DestinationPassword": "unused-smb-password",
            }, encoded_form=True)
            assert status == 200 and b"Enter a job name" in windows_auth_form
            assert len(re.findall(rb"<label[^>]*data-db-credentials[^>]*hidden=", windows_auth_form)) == 2
            assert not re.search(rb"<label[^>]*data-destination-credentials[^>]*hidden=", windows_auth_form)
            assert b"unused-db-password" not in windows_auth_form and b"unused-smb-password" not in windows_auth_form

            draft = {
                "name": "Smoke",
                "source": {"engine": "sqlserver", "host": "127.0.0.1", "port": 1, "user": "test",
                           "password": "sentinel-lab-only", "integrated": False, "trustServerCertificate": False},
                "databases": ["disposable"], "times": ["02:00"], "timeZone": "Asia/Tehran",
                "method": "copy-only", "compression": "zip",
                "destination": {"kind": "local", "path": str(root / "destination"),
                                "user": None, "password": None, "allowPlainFtp": False},
                "sqlServerStagingPath": None,
            }
            unavailable = draft | {"compression": "rar"}
            status, body = request("/api/jobs", unavailable, key)
            assert status == 400 and b"RAR requires an installed WinRAR" in body, (status, body)
            status, body = request("/api/jobs", draft, key)
            assert status == 200 and b"sentinel-lab-only" not in body, (status, body)
            job = json.loads(body)
            assert not job["enabled"]
            assert request("/api/jobs/" + job["id"] + "/run", {}, key)[0] == 202
            for _ in range(100):
                listing = json.loads(request("/api/jobs", key=key)[1])
                if listing[0]["lastRun"]:
                    break
                time.sleep(0.2)
            else:
                raise RuntimeError("Backup failure was not recorded")
            assert listing[0]["lastRun"]["success"] is False
            assert listing[0]["lastRun"]["delivered"] == []
            assert not (root / "destination").exists()
            print("PASS: Razor login, anti-forgery, loopback host policy, protected API, and safe failed backup.")
        finally:
            proc.terminate()
            proc.wait(timeout=10)
