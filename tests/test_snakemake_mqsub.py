"""Tests for snakemake_mqsub's handling of --depend.

Snakemake passes every upstream job of the run as a dependency, including ones
PBS has since purged from its history; an afterok on such a job makes PBS end the
dependent job immediately. snakemake_mqsub drops IDs qstat reports as unknown.

qstat, mqsub and snakemake.utils are faked, so these run anywhere (no PBS needed).
"""

import json
import os
import stat
import subprocess
import sys
from pathlib import Path

REPO = Path(__file__).resolve().parents[1]
SNAKEMAKE_MQSUB = REPO / "bin" / "snakemake_mqsub"

FAKE_SNAKEMAKE_UTILS = '''
import json
def read_job_properties(jobscript):
    with open(jobscript) as f:
        for line in f:
            if line.startswith("# properties = "):
                return json.loads(line[len("# properties = "):])
'''

# Mimics PBS: known IDs go to stdout, unknown ones to stderr with the server
# suffix appended, exit 153 if any were unknown.
FAKE_QSTAT = '''#!/usr/bin/env python3
import os, sys
if os.environ.get("FAKE_QSTAT_FAIL"):
    print("Communication failure.", file=sys.stderr)
    sys.exit(255)
known = set(os.environ.get("FAKE_QSTAT_KNOWN", "").split())
rc = 0
for arg in sys.argv[1:]:
    if arg.startswith("-"):
        continue
    num = arg.split(".")[0]
    if num in known:
        print(num + ".aqua          job  user  0 F queue")
    else:
        print("qstat: Unknown Job Id " + num + ".aqua", file=sys.stderr)
        rc = 153
sys.exit(rc)
'''

FAKE_MQSUB = '''#!/usr/bin/env python3
import os, sys
with open(os.environ["FAKE_MQSUB_ARGS"], "w") as f:
    f.write("\\n".join(sys.argv[1:]))
print("qsub stdout: 999.aqua")
'''


def _write_exe(path, content):
    path.write_text(content)
    path.chmod(path.stat().st_mode | stat.S_IXUSR)


def run_snakemake_mqsub(tmp_path, depend, known=(), qstat_fail=False):
    fake_bin = tmp_path / "bin"
    fake_bin.mkdir()
    _write_exe(fake_bin / "qstat", FAKE_QSTAT)
    _write_exe(fake_bin / "mqsub", FAKE_MQSUB)
    pkg = tmp_path / "py" / "snakemake"
    pkg.mkdir(parents=True)
    (pkg / "__init__.py").write_text("")
    (pkg / "utils.py").write_text(FAKE_SNAKEMAKE_UTILS)

    jobscript = tmp_path / "snakejob.rule.1.sh"
    props = {"threads": 1, "resources": {"mem_mb": 16384}}
    jobscript.write_text("#!/bin/sh\n# properties = {}\necho hi\n".format(json.dumps(props)))

    args_file = tmp_path / "mqsub_args"
    env = {k: v for k, v in os.environ.items() if k != "SNAKEMAKE_MQSUB_DRY_RUN"}
    env.update(
        PATH="{}:{}".format(fake_bin, env.get("PATH", "")),
        PYTHONPATH=str(tmp_path / "py"),
        FAKE_QSTAT_KNOWN=" ".join(known),
        FAKE_MQSUB_ARGS=str(args_file),
    )
    if qstat_fail:
        env["FAKE_QSTAT_FAIL"] = "1"
    result = subprocess.run(
        [sys.executable, str(SNAKEMAKE_MQSUB), "--queue", "aqua", "--depend", depend, str(jobscript)],
        text=True, capture_output=True, env=env, cwd=str(tmp_path),
    )
    assert result.returncode == 0, result.stderr
    assert result.stdout.strip() == "999.aqua"
    return args_file.read_text().split("\n"), result.stderr


def depend_ids(mqsub_args):
    if "--depend" not in mqsub_args:
        return []
    i = mqsub_args.index("--depend") + 1
    ids = []
    while i < len(mqsub_args) and not mqsub_args[i].startswith("-"):
        ids.append(mqsub_args[i])
        i += 1
    return ids


def test_known_dependencies_are_kept(tmp_path):
    args, stderr = run_snakemake_mqsub(tmp_path, "100.aqua 101.aqua", known=["100", "101"])
    assert depend_ids(args) == ["100.aqua", "101.aqua"]
    assert "dropping" not in stderr


def test_forgotten_dependencies_are_dropped(tmp_path):
    args, stderr = run_snakemake_mqsub(tmp_path, "100.aqua 29982559.aqua 101 29982579", known=["100", "101"])
    assert depend_ids(args) == ["100.aqua", "101"]
    assert "29982559.aqua" in stderr and "29982579" in stderr


def test_all_forgotten_means_no_depend(tmp_path):
    args, _ = run_snakemake_mqsub(tmp_path, "29982559.aqua 29982579.aqua")
    assert "--depend" not in args


def test_qstat_failure_keeps_all_dependencies(tmp_path):
    args, _ = run_snakemake_mqsub(tmp_path, "100.aqua 29982559.aqua", qstat_fail=True)
    assert depend_ids(args) == ["100.aqua", "29982559.aqua"]


def test_empty_depend_passes_no_depend(tmp_path):
    args, _ = run_snakemake_mqsub(tmp_path, "")
    assert "--depend" not in args
