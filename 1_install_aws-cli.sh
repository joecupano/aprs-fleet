#!/bin/bash
#
# 1. Install (or update) AWS CLI v2 on the administrator's workstation.
#
# Needs curl and unzip; installs unzip with apt on Debian/Ubuntu if it is missing.
#
set -euo pipefail

case "$(uname -m)" in
  x86_64|aarch64) ;;
  *) echo "ERROR: AWS CLI v2 has no Linux installer for $(uname -m)" >&2; exit 1 ;;
esac

need_apt=()
command -v curl  >/dev/null || need_apt+=(curl)
command -v unzip >/dev/null || need_apt+=(unzip)
if [ "${#need_apt[@]}" -gt 0 ]; then
  command -v apt-get >/dev/null || { echo "ERROR: install ${need_apt[*]} and re-run" >&2; exit 1; }
  echo "Installing ${need_apt[*]} (sudo)..."
  sudo apt-get update -qq
  sudo apt-get install -y "${need_apt[@]}"
fi

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

curl -fsSL "https://awscli.amazonaws.com/awscli-exe-linux-$(uname -m).zip" -o "$work/awscliv2.zip"
unzip -q "$work/awscliv2.zip" -d "$work"
# --update makes re-runs safe when the CLI is already installed.
sudo "$work/aws/install" --update
aws --version
