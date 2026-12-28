"""Replay the C03 snapshot at its recorded revision. Never authorize a release."""
import hashlib
import json
from pathlib import Path
import sys

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parents[2] / "scripts"))
import panel_release as panel  # noqa: E402
import review_panel_inputs as inputs  # noqa: E402
from review_panel_rebuild import PREFIX  # noqa: E402


def load(file):
    return json.loads((HERE / file).read_bytes(), object_pairs_hook=panel.unique)


def main():
    record = load("inputs.json")
    inputs.verify(record)
    panel.require(panel.file_hash(HERE / "inputs.json") == "cce36dc663ca54e214f004b8c43f57ed4729abd65d8c844da26b664f240f4389", "changed input measurements")
    pairs = load("rebuilds.json")
    panel.require(set(pairs) == {"stable", "candidate"}, "missing channel")
    for channel, lock in panel.check().items():
        group = pairs[channel]
        service = lock["components"]["manage-service"]
        frontend = lock["components"]["manage-frontend"]
        panel.require(service["base"] in group["registry"]["error"], "wrong base")
        for build in ("default", "pinned"):
            trial = group[build]
            panel.checked_hash(trial["service"], "observed server")
            panel.require(trial["console"] == frontend["image_config_sha256"], "console ID changed")
            panel.require(trial["service"] != service["image_config_sha256"]
                          and "image config drift" in trial["error"], "recheck original rejection")
        actual = group["diagnostic"]["output"]
        a, b = actual["samples"]
        panel.require(a == b and actual["channel"] == channel and actual["diagnostic_only"] is True,
                      "different cold exports")
        panel.require(actual["matches_lock"] is False and actual["locked_config_sha256"] ==
                      service["image_config_sha256"] != a["config_sha256"], "lock result changed")
        config = (HERE / (channel + "-export.config.json")).read_bytes()
        sha = hashlib.sha256(config).hexdigest()
        panel.require([sha, sha] == group["local_config_sha256"] and sha == a["config_sha256"],
                      "local/runner configuration mismatch")
        ids = json.loads(config)["rootfs"]["diff_ids"]
        old = group["pinned"]["service_diff_ids"]
        panel.require(a["server_sha256"] == service["sha256"] and ids == a["diff_ids"]
                      and len(old) == len(ids) == 3 and ids[:2] == old[:2] == PREFIX and ids[2] != old[2],
                      "unexpected layer drift")
    control = pairs["candidate"]["control"]
    name = "candidate-control.config.json"
    panel.require(panel.file_hash(HERE / name) == control["config_sha256"]
                  and control["copy_dir_mtime"] > control["server_mtime"] == 0, "invalid local control")
    old = load(name)
    new = load("candidate-export.config.json")
    panel.require(old["rootfs"]["diff_ids"][:2] == PREFIX and old["rootfs"]["diff_ids"][2] !=
                  new["rootfs"]["diff_ids"][2], "unexpected control layers")
    old["rootfs"] = new["rootfs"]
    panel.require(old == new, "other image configuration changed")
    print("C03 records consistent. Locked service configs matched 0/2. Distribution on hold.")


if __name__ == "__main__":
    main()
