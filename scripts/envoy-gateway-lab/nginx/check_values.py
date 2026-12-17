#!/usr/bin/env python3
"""Checks that values-hot.yaml says the same as HOT's Terraform, by rendering the chart both ways."""
import difflib
import pathlib
import re
import subprocess
import sys

LAB = pathlib.Path(__file__).resolve().parent.parent
CHART = LAB / ".work/charts/ingress-nginx-4.15.1.tgz"
LEFT_OUT = ("controller.replicaCount", "controller.topologySpreadConstraints")  # see values-lab.yaml

text = (LAB.parents[1] / "terraform/helm-repos.tf").read_text()  # this repo, two levels up
release = text[text.index('resource "helm_release" "ingress"'):text.index("# SUPPORT OPTIONS")]
types = " ".join(re.findall(r'"([^"]+)"', re.search(r'ingress_compressed_types = join\(" ", \[(.*?)\]\)', text, re.S).group(1)))

settings = []  # (helm flag, name, value)
for name, value in re.findall(r'"([\w-]+)"\s*=\s*(\S+)', re.search(r"ingress_compression = \{(.*?)\n  \}", text, re.S).group(1)):
    settings.append(("--set-string", f"controller.config.{name}", types if value.startswith("local.") else value.strip('"')))
for block in re.findall(r"\n  set \{(.*?)\n  \}", release, re.S):
    name = re.search(r'name\s*=\s*"(.*)"', block).group(1).replace("\\\\", "\\")
    value = re.search(r"value\s*=\s*(.*)", block).group(1).strip().strip('"')
    if not name.startswith(LEFT_OUT):
        settings.append(("--set-string" if "type" in block else "--set", name, value))


def render(args):
    command = ["helm", "template", "ingress", str(CHART), "--namespace", "ingress-nginx", *args]
    return subprocess.run(command, capture_output=True, text=True, check=True).stdout.splitlines()


terraform = render([part for flag, name, value in settings for part in (flag, f"{name}={value}")])
ours = render(["-f", str(LAB / "nginx/values-hot.yaml")])
diff = list(difflib.unified_diff(terraform, ours, "terraform", "values-hot.yaml", lineterm=""))
print("\n".join(diff) or f"same: {len(settings)} settings, {len(ours)} rendered lines")
sys.exit(1 if diff else 0)
