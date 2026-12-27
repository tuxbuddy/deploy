"""Render the supported Compose variants without a daemon, credentials or inherited settings."""
import json
import os
from pathlib import Path
import subprocess
import tempfile


ROOT = Path(__file__).resolve().parents[2]
REQUIRED = {
    "AUTH_JWT_SECRET": "render-test-only",
    "AGENT_REGISTER_TOKEN": "render-test-only",
    "ADMIN_INITIAL_PASSWORD": "render-test-only",
    "PANEL_HOSTNAME": "example.invalid",
}
DUTY = {
    "ALERT_CONSOLE_ORIGIN": "https://manage.example.invalid",
    "ALERT_AUTO_RESOLVE": "true",
    "DB_MAX_OPEN_CONNS": "13",
    "ALERT_WEBHOOK_PROJECT_ID": "12",
    "ALERT_NOTIFY_ASYNC": "true",
    "ALERT_NOTIFY_AGGREGATE": "true",
    "ALERT_NOTIFY_RETRY": "true",
    "OTEL_EXPORT_ENABLED": "true",
    "OTEL_EXPORT_ENDPOINT": "http://collector:4318",
}


def check(variant, enabled, envfile):
    settings = {**REQUIRED, **(DUTY if enabled else {})}
    if variant == "compose.restore.yaml":
        settings["MANAGE_RESTORED_VOLUME"] = "duty-recovery"
    envfile.write_text("".join(f"{k}={v}\n" for k, v in settings.items()))
    cmd = ["docker", "compose", "--env-file", str(envfile)]
    if variant == "compose.edge.yaml":
        cmd.extend(["-f", "docker/compose.yaml", "--profile", "edge"])
    if variant == "compose.restore.yaml":
        cmd.extend(["-f", "docker/compose.yaml"])
    cmd.extend(["-f", "docker/" + variant, "config", "--format", "json"])
    rendered = subprocess.check_output(cmd, cwd=ROOT, env={"PATH": os.environ["PATH"], "HOME": os.environ["HOME"]})
    config = json.loads(rendered)
    services = config["services"]
    if variant == "compose.restore.yaml":
        volume = config["volumes"]["manage-data"]
        mounts = [m.get("source") for m in services["manage-service"]["volumes"] if m["target"] == "/data"]
        if volume["name"] != settings["MANAGE_RESTORED_VOLUME"] or not volume.get("external") or mounts != ["manage-data"]:
            raise ValueError("recovery must use the prepared external volume")
        missing = Path(envfile).with_name("missing.env")
        missing.write_text("".join(f"{k}={v}\n" for k, v in REQUIRED.items()))
        cmd[3] = str(missing)
        invalid = subprocess.run(cmd, cwd=ROOT, env={"PATH": os.environ["PATH"], "HOME": os.environ["HOME"]},
                                 capture_output=True)
        if invalid.returncode == 0 or b"MANAGE_RESTORED_VOLUME" not in invalid.stderr:
            raise ValueError("missing restored volume was not rejected")
    environment = services["manage-service"]["environment"]
    for key, value in DUTY.items():
        actual = environment.get(key)
        if enabled and actual != value:
            raise ValueError(f"{variant} missing opt-in {key}")
        if not enabled and actual is not None and (key != "ALERT_CONSOLE_ORIGIN" or actual != ""):
            raise ValueError(f"{variant} overrides service defaults for {key}")
        for name, service in services.items():
            if name != "manage-service" and key in (service.get("environment") or {}):
                raise ValueError(f"{variant} leaks {key} into {name}")
    print(variant, "opt-in" if enabled else "defaults", "ok")


if __name__ == "__main__":
    with tempfile.TemporaryDirectory() as folder:
        for name in ("compose.yaml", "compose.panel.yaml", "compose.edge.yaml", "compose.restore.yaml"):
            for explicit in (False, True):
                check(name, explicit, Path(folder) / "render.env")
