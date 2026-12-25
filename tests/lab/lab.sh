#!/bin/bash
# 실제 컨테이너로 전체 구성을 띄우는 통합 테스트 랩.
#   tests/lab/lab.sh up      이미지 빌드, 컨테이너 기동, 인벤토리 생성
#   tests/lab/lab.sh deploy  site.yml 적용
#   tests/lab/lab.sh down    이 랩이 만든 컨테이너/네트워크 제거
# 필요: root 로 접근 가능한 docker, ansible(community.docker 포함), sshpass/oathtool 은 컨테이너 안에 있음
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd); root=$(cd "$here/../.." && pwd); work=$here/.work
net=172.30.0
# bastion/L4 의 OS: el9(기본, Rocky 9) 또는 ubuntu
node_os=${NODE_OS:-el9}
declare -A nodes=( [bastion1]=21 [bastion2]=22 [bastion3]=23 [l4a]=31 [l4b]=32
                   [isilon]=50 [siem]=60 [client]=201 [badclient]=202 )

run() { # 이름 IP 이미지 [추가 옵션...]
  local n=$1 ip=$2 img=$3; shift 3
  docker run -d --privileged --cgroupns=host -v /sys/fs/cgroup:/sys/fs/cgroup:rw --tmpfs /run --tmpfs /tmp \
    --network mfalab --ip "$net.$ip" -h "$n.infra.example.com" --name "mfalab-$n" "$@" "$img" >/dev/null
}

up() {
  mkdir -p "$work"
  docker build -q --network host -t mfalab-node -f "$here/Dockerfile.node" "$here"
  if [[ $node_os == el9 ]]; then
    local ca=${SSL_CERT_FILE:-/dev/null}
    docker build -q --network host --build-arg HTTPS_PROXY="${HTTPS_PROXY:-}" --secret id=ca,src="$ca" -t mfalab-el9 -f "$here/Dockerfile.el9" "$here"
  fi
  docker build -q -t mfalab-ipa -f "$here/Dockerfile.ipa" "$here"
  docker network inspect mfalab >/dev/null 2>&1 || docker network create --subnet $net.0/24 mfalab >/dev/null
  [[ -f $work/ansible_key ]] || ssh-keygen -q -t ed25519 -N '' -f "$work/ansible_key"
  [[ -f $work/user_key ]] || ssh-keygen -q -t ed25519 -N '' -f "$work/user_key"
  for i in 1 2 3; do
    docker inspect "mfalab-ipa$i" >/dev/null 2>&1 || run "ipa$i" "1$i" mfalab-ipa
  done
  for n in "${!nodes[@]}"; do
    docker inspect "mfalab-$n" >/dev/null 2>&1 || {
      local img=mfalab-node; [[ $node_os == el9 && $n =~ ^(bastion|l4) ]] && img=mfalab-el9
      run "$n" "${nodes[$n]}" $img; }
  done
  sleep 5
  for n in "${!nodes[@]}"; do
    docker exec -i "mfalab-$n" install -m600 -o ansible -g ansible /dev/stdin /home/ansible/.ssh/authorized_keys <"$work/ansible_key.pub"
  done
  # 가짜 Isilon: 비밀번호 SSH + 8080 WebUI
  docker exec mfalab-isilon bash -c '
    echo root:isilon-pass | chpasswd
    printf "PermitRootLogin yes\nPasswordAuthentication yes\n" > /etc/ssh/sshd_config.d/00-lab.conf
    mkdir -p /srv/www && echo isilon-webui > /srv/www/index.html
    systemctl restart ssh.socket ssh
    systemctl is-active -q webui || systemd-run -q --unit webui python3 -m http.server -d /srv/www 8080'
  # 가짜 SIEM
  docker exec mfalab-siem bash -c '
    printf "module(load=\"imtcp\")\ninput(type=\"imtcp\" port=\"514\" ruleset=\"siem\")\nruleset(name=\"siem\"){action(type=\"omfile\" file=\"/var/log/siem.log\")}\n" > /etc/rsyslog.d/10-siem.conf
    touch /var/log/siem.log && chown syslog:adm /var/log/siem.log
    systemctl restart rsyslog'
  docker cp -q "$work/user_key" mfalab-client:/root/user_key
  docker cp -q "$work/user_key" mfalab-badclient:/root/user_key
  docker exec mfalab-client chown root:root /root/user_key; docker exec mfalab-badclient chown root:root /root/user_key

  local isikey; isikey=$(docker exec mfalab-isilon cut -d' ' -f1,2 /etc/ssh/ssh_host_ed25519_key.pub)
  # 기본값은 실제 group_vars 를 그대로 쓰고 랩 값만 덮어쓴다
  mkdir -p "$work/group_vars/all"
  ln -sfn "$root/inventory/group_vars/all/main.yml" "$work/group_vars/all/main.yml"
  cat > "$work/group_vars/all/zz_lab.yml" <<EOF
lab_mode: true
manage_time: false
# 테스트가 기다리지 않고 다음 코드를 미리 쓸 수 있도록 FreeIPA 기본 창을 유지한다
ipa_totp_auth_window: 300
# 이 커널에 IPv6 가 없으면 conncheck 의 IPv6 응답기가 뜨지 못한다
ipa_replica_extra_args: [$([[ -e /proc/net/if_inet6 ]] || echo --skip-conncheck)]
vip: $net.30
allowed_client_cidrs: [$net.201/32]
mgmt_cidrs: [$net.1/32]
isilon_nodes:
  - { name: isilon-1, ip: $net.50, ssh_host_keys: ["$isikey"] }
syslog_target: $net.60
vault_ipa_admin_password: LabAdminPass-1234
vault_ipa_ds_password: LabDsPass-1234
bastion_users:
  - { name: hong, first: Gildong, last: Hong, ssh_public_keys: ["$(cat "$work/user_key.pub")"] }
  - { name: nokim, first: No, last: Token, ssh_public_keys: ["$(cat "$work/user_key.pub")"] }
  - { name: leaver, first: Le, last: Aver, ssh_public_keys: ["$(cat "$work/user_key.pub")"], state: "{{ 'absent' if leaver_gone | default(false) else 'present' }}" }
EOF
  cat > "$work/hosts.yml" <<EOF
all:
  vars:
    ansible_user: ansible
    ansible_host: "{{ node_ip }}"
    ansible_ssh_private_key_file: $work/ansible_key
    ansible_ssh_common_args: "-o UserKnownHostsFile=/dev/null -o StrictHostKeyChecking=no"
  children:
    ipa:
      vars: { ansible_connection: community.docker.docker, ansible_host: "mfalab-{{ inventory_hostname_short }}", ansible_become: false, ansible_user: root }
      hosts:
        ipa1.infra.example.com: { node_ip: $net.11 }
        ipa2.infra.example.com: { node_ip: $net.12 }
        ipa3.infra.example.com: { node_ip: $net.13 }
    bastion:
      hosts:
        bastion1.infra.example.com: { node_ip: $net.21 }
        bastion2.infra.example.com: { node_ip: $net.22 }
        bastion3.infra.example.com: { node_ip: $net.23 }
    l4:
      hosts:
        l4a.infra.example.com: { node_ip: $net.31 }
        l4b.infra.example.com: { node_ip: $net.32 }
EOF
}

case ${1:-} in
  up) up ;;
  deploy) shift; cd "$root" && ansible-playbook -i "$work/hosts.yml" site.yml "$@" ;;
  down)
    for n in ipa1 ipa2 ipa3 "${!nodes[@]}"; do docker rm -fv "mfalab-$n" >/dev/null 2>&1 || true; done
    docker network rm mfalab >/dev/null 2>&1 || true ;;
  *) sed -n '2,6p' "$0"; exit 1 ;;
esac
