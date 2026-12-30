"""Render only. Never start containers, use an existing env file, or query a cluster."""
import json
import os
from pathlib import Path
import re
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[2]
CTL = "http://manage.invalid:18000"
AGENT = "http://diagagent:8788"


def render(*args, values=None, reject=False):
    env = {k: os.environ[k] for k in ("PATH", "HOME", "SYSTEMROOT", "DOCKER_CONFIG") if k in os.environ}
    proc = subprocess.run(args, cwd=ROOT, env={**env, **(values or {})},
                          text=True, capture_output=True, check=False, timeout=90)
    if reject:
        if proc.returncode == 0 or "required" not in proc.stderr:
            raise RuntimeError("incomplete Helm settings were not rejected")
    elif proc.returncode:
        raise RuntimeError(f"{args[0]} render failed: {proc.stderr[:300]}")
    return proc.stdout


def check(value, message):
    if not value:
        raise RuntimeError(message)


def compose():
    def services(**values):
        env = dict(AUTH_JWT_SECRET="jwt-fixture", LLM_API_KEY="model-fixture",
                   MYSQL_ROOT_PASSWORD="root-fixture", DB_PASSWORD="database-fixture",
                   REDIS_PASSWORD="cache-fixture", DIAGLITE_API_TOKEN="lite-fixture", **values)
        result = render("docker", "compose", "--env-file", os.devnull, "-f", "docker/compose.yaml",
                        "--profile", "diag", "config", "--format", "json", values=env)
        return {name: s.get("environment", {}) for name, s in json.loads(result)["services"].items()}

    off = services()
    check(not off["ai-service"].get("DIAG_READINGS_BASE_URL") and
          not off["diagagent"].get("DIAG_EVIDENCE_BASE_URL"), "unexpected default")
    on = services(DIAGAGENT_API_TOKEN="agent-fixture", DIAGAGENT_BASE_URL=AGENT,
                  DIAG_EVIDENCE_BASE_URL=CTL, DIAG_EVIDENCE_TOKEN="collector-fixture")
    ai, agent = on["ai-service"], on["diagagent"]
    check(ai.get("DIAG_READINGS_BASE_URL") == agent.get("DIAG_EVIDENCE_BASE_URL") == CTL,
          "review-only address not passed")
    check(ai.get("DIAGAGENT_BASE_URL") == AGENT and ai.get("DIAGAGENT_API_TOKEN")
          == agent.get("DIAGAGENT_API_TOKEN") == "agent-fixture", "wrong session credential")
    check(agent.get("DIAG_EVIDENCE_TOKEN") == "collector-fixture", "collector credential missing")
    for name, env in on.items():
        if name != "diagagent":
            check("collector-fixture" not in str(env) and "DIAG_EVIDENCE_BASE_URL" not in env,
                  "collector access outside diagagent")
    check(ai["DIAG_AUTH_HEADER"] == "Authorization: Bearer lite-fixture", "diaglite auth lost")
    print("PASS compose default, opt-in, credential separation, probe group off")


def helm():
    def chart(*values, reject=False):
        flags = [arg for pair in values for arg in ("--set-string", pair)]
        return render("helm", "template", "review", "k8s/ai", *flags, reject=reject)

    base = ("secrets.authJwtSecret=jwt-fixture", "secrets.llmApiKey=model-fixture",
            "secrets.diagliteApiToken=lite-fixture")
    enabled = ("integration.readingsBaseUrl=" + CTL, "integration.diagagentBaseUrl=" + AGENT)
    check("name: DIAG_READINGS_BASE_URL" not in chart(*base), "review enabled by default")
    chart(*base, *enabled, reject=True)
    chart("existingSecret=external", enabled[0], reject=True)
    for opts in [(*base, "secrets.diagagentApiToken=agent-fixture"), ("existingSecret=external",)]:
        result = chart(*opts, *enabled)
        for key, expected in [("DIAG_READINGS_BASE_URL", CTL), ("DIAGAGENT_BASE_URL", AGENT)]:
            match = re.findall(r"- name: " + key + r"\s+value: [\x22']?([^\s\x22']+)", result)
            check(match == [expected], "wrong " + key)
        check(result.count("name: DIAGAGENT_API_TOKEN") == 1 and "key: diagagentApiToken" in result,
              "missing secret reference")
        check("name: DIAG_EVIDENCE_" not in result, "unexpected access to probes")
        if "existingSecret=external" in opts:
            check("name: external, key: diagagentApiToken" in result and "kind: Secret" not in result,
                  "unexpected managed secret")
        else:
            check(result.count("agent-fixture") == 1, "credential must only occur in secret")
    print("PASS helm default, required settings, managed and external secret, probe group off")


if __name__ == "__main__":
    for mode in sys.argv[1:] or ["compose", "helm"]:
        {"compose": compose, "helm": helm}[mode]()
