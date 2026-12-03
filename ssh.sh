#!/usr/bin/env bash
set -e

# ================= 配置区域 =================
NEW_PORT="10010"

# 1. 现代 ED25519 公钥（适用于 OpenSSH 6.5+，主力使用）
PUB_KEY_ED25519="ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIMbTDBZ+m4qRhGTWbnLu5StgERA1O5TNaQF3xjUyEMIM unified-root-ed25519"

# 2. 传统 RSA 4096 公钥（适用于老旧系统 CentOS 6/7 等不支持 ed25519 的环境）
PUB_KEY_RSA="ssh-rsa AAAAB3NzaC1yc2EAAAADAQABAAACAQDXepKZGrm0qYbn9EGrBmOb50bIheADYPImUygG2LUE8lmefdsFNd+5ueyqjzXG8y0KDs+mv2XzTLbdADeEbFJyRhVNOYU2sNpwJR4Wm+gCyI4K2PP186R5aH+wGcRf0oKfHnRkZFzbQVzwRhiqIG27GgALyn1Pyg2ABsuVvc6sOi5mi5C7efKOBfFxWbm85qkkZb1AO8HeISVEztGA2AILUqh28RhXJYZ5LIEYOTVoiSzJRAixz4MxRpwgDuILv/0llpSuD9L+ou9yCJkJHInfQofMltt5lykzvU4iECi5iGZ4OmN+THLcSMye+aY+LuJ3UIFWQo+q4mFNt4e+D/BXfd3R4YizjNV+co0StvRoLM0xZKs2hJIziS5XOhj6XoP4cOVbINs+By6nT8Scu+/N4GIFybHWldX/4SNK8CDJ2v+lf3NCwkmiO0NRrGfLT4M/b5o1EaITyblLnq2pNMV9bMBUzJpCC85bAf2cfgNdDLB5wbkleDAkgLgYmLOHymS49c0lNCXI7VWdUWYLLV1/3XLfvjWqhUOJv+Jx0/ceSG1bgA8SlAODX2oHWW9wF21fwAL/FCIR46fEgNr6/cj2ULkuPnTRJrHj13uG4/bmGI522BZ0sTmccEFKpb3XkceLrw5OZZsMONa/Krx4+sQoXeWip0ZXeVBFtpCc+rWMow== unified-root-rsa"
# ===========================================

# 1. 权限与参数检查
if [[ $EUID -ne 0 ]]; then
   echo "错误：请使用 root 权限运行此脚本 (sudo bash $0)"
   exit 1
fi

# 清理变量中可能残留的回车符 (\r)
PUB_KEY_ED25519=$(echo "$PUB_KEY_ED25519" | tr -d '\r')
PUB_KEY_RSA=$(echo "$PUB_KEY_RSA" | tr -d '\r')

if [[ "$PUB_KEY_ED25519" == *"YourEd25519KeyHere"* ]] && [[ "$PUB_KEY_RSA" == *"YourRsa4096KeyHere"* ]]; then
    echo "错误：请至少在脚本中配置一把有效的公钥！"
    exit 1
fi

# 2. 检测当前系统的 OpenSSH 版本
SSH_VER=$(ssh -V 2>&1 | grep -oE 'OpenSSH_[0-9]+\.[0-9]+' | cut -d'_' -f2)
SSH_MAJOR=$(echo "$SSH_VER" | cut -d'.' -f1)
SSH_MINOR=$(echo "$SSH_VER" | cut -d'.' -f2)
SSH_VER_NUM=$((SSH_MAJOR * 100 + SSH_MINOR))
echo "[0/5] 检测到当前系统 OpenSSH 版本: ${SSH_VER:-未知} (内部版本号: ${SSH_VER_NUM})"

echo "[1/5] 正在配置 root 用户的双密钥 authorized_keys..."
mkdir -p /root/.ssh
chmod 700 /root/.ssh
: > /root/.ssh/authorized_keys

# 写入 ED25519 公钥（仅当系统 OpenSSH >= 6.5 时写入）
if [[ "$PUB_KEY_ED25519" != *"YourEd25519KeyHere"* ]] && [[ -n "$PUB_KEY_ED25519" ]]; then
    if [[ "$SSH_VER_NUM" -ge 605 ]] || [[ "$SSH_VER_NUM" -eq 0 ]]; then
        echo "$PUB_KEY_ED25519" >> /root/.ssh/authorized_keys
        echo " -> 已写入 ED25519 公钥"
    else
        echo " -> 警告：当前 OpenSSH 版本 ($SSH_VER) 过低，跳过写入 ED25519 公钥"
    fi
fi

# 写入 RSA 公钥（全版本支持）
if [[ "$PUB_KEY_RSA" != *"YourRsa4096KeyHere"* ]] && [[ -n "$PUB_KEY_RSA" ]]; then
    echo "$PUB_KEY_RSA" >> /root/.ssh/authorized_keys
    echo " -> 已写入 RSA 公钥"
fi

if [[ ! -s /root/.ssh/authorized_keys ]]; then
    echo "严重错误：没有任何有效公钥被写入，为防止失联已终止脚本！"
    exit 1
fi

chmod 600 /root/.ssh/authorized_keys
chown -R root:root /root/.ssh

echo "[2/5] 正在备份原始 SSH 配置文件..."
SSHD_CONFIG="/etc/ssh/sshd_config"
BACKUP_FILE="${SSHD_CONFIG}.bak.$(date +%F_%H%M%S)"
cp "$SSHD_CONFIG" "$BACKUP_FILE"

echo "[3/5] 正在根据系统版本生成兼容的 SSH 配置..."
# 注释掉云厂商在 sshd_config.d 下的覆盖配置
if [ -d /etc/ssh/sshd_config.d ]; then
    sed -i -E 's/^(PasswordAuthentication|PermitRootLogin|Port|PubkeyAuthentication|KbdInteractiveAuthentication|ChallengeResponseAuthentication|PubkeyAcceptedAlgorithms)/#\1/g' /etc/ssh/sshd_config.d/*.conf 2>/dev/null || true
fi

# 注释原配置项并将新配置插入文件最顶部（防止被尾部 Match 块覆盖）
update_sshd_config() {
    local key="$1"
    local value="$2"
    sed -i -E "s|^#?${key}\b.*|# &|g" "$SSHD_CONFIG"
    sed -i "1i ${key} ${value}" "$SSHD_CONFIG"
}

update_sshd_config "Port" "$NEW_PORT"
update_sshd_config "PubkeyAuthentication" "yes"
update_sshd_config "PasswordAuthentication" "no"

if [[ "$SSH_VER_NUM" -ge 700 ]]; then
    update_sshd_config "PermitRootLogin" "prohibit-password"
else
    update_sshd_config "PermitRootLogin" "without-password"
fi

update_sshd_config "ChallengeResponseAuthentication" "no"
if [[ "$SSH_VER_NUM" -ge 807 ]]; then
    update_sshd_config "KbdInteractiveAuthentication" "no"
fi

# 针对 OpenSSH 8.8+ 开启对传统 ssh-rsa 签名的兼容
if [[ "$SSH_VER_NUM" -ge 808 ]]; then
    update_sshd_config "PubkeyAcceptedAlgorithms" "+ssh-rsa"
    echo " -> 已针对新版 OpenSSH ($SSH_VER) 开启 +ssh-rsa 签名算法兼容"
fi

echo "[4/5] 正在处理防火墙与 SELinux..."
if command -v ufw >/dev/null 2>&1 && ufw status | grep -q "Status: active"; then
    ufw allow "${NEW_PORT}/tcp" >/dev/null
    echo " -> UFW 已放行 ${NEW_PORT}/tcp"
fi

if command -v firewall-cmd >/dev/null 2>&1 && systemctl is-active --quiet firewalld 2>/dev/null; then
    firewall-cmd --permanent --add-port="${NEW_PORT}/tcp" >/dev/null
    firewall-cmd --reload >/dev/null
    echo " -> Firewalld 已放行 ${NEW_PORT}/tcp"
fi

if command -v semanage >/dev/null 2>&1 && getenforce 2>/dev/null | grep -q "Enforcing"; then
    semanage port -a -t ssh_port_t -p tcp "$NEW_PORT" 2>/dev/null || semanage port -m -t ssh_port_t -p tcp "$NEW_PORT"
    echo " -> SELinux 已注册端口 ${NEW_PORT}"
fi

echo "[5/5] 校验配置语法并重启 SSH 服务..."
if ! sshd -t; then
    echo "严重错误：sshd_config 语法校验失败！正在自动回滚配置..."
    cp "$BACKUP_FILE" "$SSHD_CONFIG"
    exit 1
fi

# 兼容 Ubuntu 22.10+ / 24.04 的 systemd socket 激活机制
if command -v systemctl >/dev/null 2>&1; then
    if systemctl is-active --quiet ssh.socket 2>/dev/null; then
        systemctl stop ssh.socket
        systemctl disable ssh.socket
    fi
    if systemctl list-unit-files | grep -q "^sshd.service"; then
        systemctl restart sshd
    else
        systemctl restart ssh
    fi
else
    service sshd restart 2>/dev/null || service ssh restart
fi

echo "=================================================="
echo "全版本兼容 SSH 配置完成！"
echo "端口: $NEW_PORT | 用户: root | 认证: 仅公钥 (ED25519 + RSA 双兼容)"
echo "测试命令: ssh -p $NEW_PORT root@<服务器IP>"
echo "=================================================="
