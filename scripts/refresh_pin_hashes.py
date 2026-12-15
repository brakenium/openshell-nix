#!/usr/bin/env python3
"""Recompute the hashes derived from Renovate's version/digest pins."""

import json
import pathlib
import re
import subprocess

ROOT = pathlib.Path(__file__).resolve().parent.parent
FAKE = "sha256-" + "A" * 43 + "="


def read(pattern, path):
    match = re.search(pattern, (ROOT / path).read_text(), re.MULTILINE)
    assert match, f"{path}: no match for {pattern!r}"
    return match.group(1)


def replace_once(path, pattern, value):
    file = ROOT / path
    text, count = re.subn(pattern, lambda _: value, file.read_text(), count=1)
    assert count == 1, f"{path}: expected one match for {pattern!r}, got {count}"
    file.write_text(text)


def probe(expr):
    result = subprocess.run(
        ["nix", "build", "--no-link", "--impure", "--expr", expr],
        cwd=ROOT,
        capture_output=True,
        text=True,
    )
    output = result.stdout + result.stderr
    match = re.search(r"got:\s+(sha256-[A-Za-z0-9+/=]+)", output)
    assert match, f"no hash in nix output:\n{output}"
    return match.group(1)


def nixpkgs(body):
    return f'''let
  pkgs = import (builtins.getFlake "github:NixOS/nixpkgs/{rev}") {{}};
in {body}'''


rev = json.loads((ROOT / "flake.lock").read_text())["nodes"]["nixpkgs"]["locked"]["rev"]
version = read(r'^[ \t]*version = "(\d+\.\d+\.\d+)";', "pkgs/openshell.nix")
digest = read(r'imageDigest = "(sha256:[0-9a-f]+)";', "pkgs/agent-image.nix")
tag = read(r'finalImageTag = "([^"]+)";', "pkgs/agent-image.nix")

src_hash = probe(nixpkgs(f'''pkgs.fetchFromGitHub {{
  owner = "ai-openshell"; repo = "openshell"; tag = "v{version}";
  hash = "{FAKE}";
}}'''))

cargo_hash = probe(f'''let
  pkgs = import (builtins.getFlake "github:NixOS/nixpkgs/{rev}") {{}};
  src = pkgs.fetchFromGitHub {{
    owner = "ai-openshell"; repo = "openshell"; tag = "v{version}";
    hash = "{src_hash}";
  }};
in pkgs.rustPlatform.fetchCargoVendor {{ inherit src; hash = "{FAKE}"; }}''')


def base_image(arch):
    return nixpkgs(f'''pkgs.dockerTools.pullImage {{
  imageName = "nvcr.io/nvidia/base/ubuntu";
  imageDigest = "{digest}";
  finalImageTag = "{tag}";
  arch = "{arch}";
  sha256 = "{FAKE}";
}}''')


amd64_hash = probe(base_image("amd64"))
arm64_hash = probe(base_image("arm64"))

replace_once("pkgs/openshell.nix", r'(?<=hash = ")[^"]+(?=";)', src_hash)
replace_once("pkgs/openshell.nix", r'(?<=cargoHash = ")[^"]+(?=";)', cargo_hash)
replace_once("pkgs/agent-image.nix", r'(?<=amd64 = ")[^"]+(?=";)', amd64_hash)
replace_once("pkgs/agent-image.nix", r'(?<=arm64 = ")[^"]+(?=";)', arm64_hash)

for path in ("flake.nix", "README.md", "lib/public-ips.nix"):
    file = ROOT / path
    file.write_text(re.sub(r"v\d+\.\d+\.\d+", f"v{version}", file.read_text()))

print(f"refreshed hashes for OpenShell {version} / base {digest}")
