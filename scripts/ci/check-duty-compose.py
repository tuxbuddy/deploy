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
    "ALERT_WEBHOOK_PROJECT_ID": "12",
    "ALERT_NOTIFY_ASYNC": "true",
    "ALERT_NOTIFY_AGGREGATE": "true",
    "ALERT_NOTIFY_RETRY": "true",
    "OTEL_EXPORT_ENABLED": "true",
    "OTEL_EXPORT_ENDPOINT": "http://collector:4318",
}


def check(variant, enabled, envfile):
    settings = {**REQUIRED, **(DUTY if enabled else {})}
    envfile.write_text("".join(f"{k}={v}\n" for k, v in settings.items()))
    cmd = ["docker", "compose", "--env-file", str(envfile)]
    if variant == "compose.edge.yaml":
        cmd.extend(["-f", "docker/compose.yaml", "--profile", "edge"])
    cmd.extend(["-f", "docker/" + variant, "config", "--format", "json"])
    rendered = subprocess.check_output(cmd, cwd=ROOT, env={"PATH": os.environ["PATH"], "HOME": os.environ["HOME"]})
    services = json.loads(rendered)["services"]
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
        for name in ("compose.yaml", "compose.panel.yaml", "compose.edge.yaml"):
            for explicit in (False, True):
                check(name, explicit, Path(folder) / "render.env")
