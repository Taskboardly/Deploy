#!/bin/bash
# EC2 user-data: chạy 1 lần khi máy khởi tạo (Ubuntu 24.04).
set -euxo pipefail

# 2 GB swap — máy 1 GB RAM chạy postgres + redis + 2 app Node
if [ ! -f /swapfile ]; then
  fallocate -l 2G /swapfile
  chmod 600 /swapfile
  mkswap /swapfile
  swapon /swapfile
  echo '/swapfile none swap sw 0 0' >> /etc/fstab
  sysctl -w vm.swappiness=20
  echo 'vm.swappiness=20' > /etc/sysctl.d/99-swap.conf
fi

curl -fsSL https://get.docker.com | sh
usermod -aG docker ubuntu
systemctl enable --now docker

# Log container không phình ổ đĩa
cat > /etc/docker/daemon.json <<'EOF'
{ "log-driver": "json-file", "log-opts": { "max-size": "10m", "max-file": "3" } }
EOF
systemctl restart docker

mkdir -p /home/ubuntu/backlog && chown ubuntu:ubuntu /home/ubuntu/backlog
touch /var/lib/cloud/backlog-ready
