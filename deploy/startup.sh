#!/bin/bash
# EC2 user data for the launch template studyvault-lt.
# Change REPO_URL and VERSION, then paste the whole file into "User data".
set -euo pipefail

REPO_URL="https://github.com/CHANGE-ME/studyvault.git"
VERSION="v1.0"          # a Git tag, so every instance runs the same code
REGION="us-east-1"
APP=/opt/studyvault

dnf install -y git python3.11 python3.11-pip
git clone --depth 1 --branch "$VERSION" "$REPO_URL" "$APP"
python3.11 -m venv "$APP/venv"
"$APP/venv/bin/pip" install --quiet -r "$APP/requirements.txt"

# Certificate used to check that we are really talking to RDS
curl -fsS --retry 3 -o /etc/studyvault-rds.pem \
  https://truststore.pki.rds.amazonaws.com/global/global-bundle.pem

# Read settings from SSM (LabRole gives access) into a root-only file.
# /studyvault/admin/ is not read here, so the app never sees the admin password.
umask 077
aws ssm get-parameters-by-path --region "$REGION" --path /studyvault/ --with-decryption \
  --query 'Parameters[].[Name,Value]' --output text |
  while IFS=$'\t' read -r name value; do echo "${name##*/}=$value"; done > /etc/studyvault.env
grep -q '^SECRET_KEY=' /etc/studyvault.env   # stop here if the settings are missing
echo "AWS_REGION=$REGION" >> /etc/studyvault.env
echo "DB_SSL_CA=/etc/studyvault-rds.pem" >> /etc/studyvault.env
umask 022
chmod 644 /etc/studyvault-rds.pem

id studyvault &>/dev/null || useradd --system --shell /sbin/nologin studyvault
cat > /etc/systemd/system/studyvault.service <<UNIT
[Unit]
Description=StudyVault web app
After=network-online.target
Wants=network-online.target

[Service]
User=studyvault
WorkingDirectory=$APP
EnvironmentFile=/etc/studyvault.env
ExecStart=$APP/venv/bin/gunicorn --workers 2 --bind 0.0.0.0:3000 --timeout 60 --access-logfile - app:app
Restart=always

[Install]
WantedBy=multi-user.target
UNIT
systemctl daemon-reload
systemctl enable --now studyvault
