# Isilon(PowerScale) 차단과 침해 후속 조치

> OneFS 장비 없이 작성했습니다. 명령은 Dell 공개 문서 기준이며 **실장비에서 검증하지 않았습니다.**
> 버전별로 옵션이 다를 수 있으니 `isi network firewall rules create --help` 로 확인하고, 콘솔 접속이 가능한 상태에서 적용하세요.

## 0. 적용 순서

1. bastion 경유로 Isilon 에 로그인되는지 먼저 확인합니다.
2. 시리얼 콘솔/iDRAC 접속이 되는지 확인합니다. 규칙을 잘못 넣으면 이것이 유일한 복구 경로입니다.
3. 아래 차단을 적용합니다.
4. `ansible-playbook playbooks/verify.yml` 로 직접 접속이 막혔는지 확인합니다.

## 1. 어디로 들어올 수 있는지 확인

SSH 와 WebUI/API 는 "mgmt 포트"에서만 열리는 것이 아닙니다. **System access zone 에 속한 모든 IP 풀**의 IP 에서 열립니다.
데이터용 풀이 System zone 이면 mgmt 만 막아도 그쪽으로 들어올 수 있습니다.

```bash
isi network pools list -v | egrep 'ID|Access Zone|Ranges'
```
```bash
isi network external view
```

System zone 에 있는 모든 IP 를 차단 대상 목록으로 만들고, 데이터 서비스는 별도 access zone 으로 옮기는 것을 권장합니다.

## 2-A. OneFS 9.5 이상: 내장 방화벽

내장 방화벽은 기본으로 꺼져 있습니다. 켜면 **기본 정책이 모든 풀에 적용**되고, 기본 정책은 기본 포트가 아닌 것을 모두 차단합니다.
비표준 포트를 쓰는 서비스가 있다면 업무 시간 외에 적용하세요.

먼저 현재 정책을 확인하고 복제합니다.

```bash
isi network firewall policies view default_pools_policy
```
```bash
isi network firewall policies clone default_pools_policy mgmt_bastion_only
```
```bash
isi network firewall rules list --policy mgmt_bastion_only
```

복제한 정책에서 **SSH(22), WebUI/API(8080) 허용 규칙**의 출발지를 bastion IP 3개로 제한합니다. 규칙 이름은 위 목록에서 확인합니다.

```bash
isi network firewall rules modify mgmt_bastion_only.<SSH규칙> --src-networks 10.10.0.21/32,10.10.0.22/32,10.10.0.23/32
```
```bash
isi network firewall rules modify mgmt_bastion_only.<WebUI규칙> --src-networks 10.10.0.21/32,10.10.0.22/32,10.10.0.23/32
```

1번에서 찾은 System zone 의 **모든** 풀에 정책을 연결하고 방화벽을 켭니다.

```bash
isi network firewall policies modify mgmt_bastion_only --add-pools groupnet0.subnet0.pool0
```
```bash
isi network firewall settings modify --enabled true
```

InsightIQ, SyncIQ, 모니터링, 백업이 8080 이나 22 를 쓰고 있다면 그 서버 IP 도 출발지에 추가해야 합니다.

## 2-B. OneFS 9.5 미만: 스위치/방화벽 ACL

Isilon 바로 앞의 L3 스위치나 방화벽에서 막습니다. Cisco IOS 형식 예:

```
ip access-list extended ISILON-MGMT
 permit tcp host 10.10.0.21 10.10.5.0 0.0.0.255 eq 22
 permit tcp host 10.10.0.22 10.10.5.0 0.0.0.255 eq 22
 permit tcp host 10.10.0.23 10.10.5.0 0.0.0.255 eq 22
 permit tcp host 10.10.0.21 10.10.5.0 0.0.0.255 eq 8080
 permit tcp host 10.10.0.22 10.10.5.0 0.0.0.255 eq 8080
 permit tcp host 10.10.0.23 10.10.5.0 0.0.0.255 eq 8080
 deny   tcp any 10.10.5.0 0.0.0.255 eq 22 log
 deny   tcp any 10.10.5.0 0.0.0.255 eq 8080 log
 permit ip any any
```

ACL 은 라우팅되는 트래픽만 막습니다. **Isilon 과 같은 VLAN 에 있는 서버는 막지 못하므로** mgmt 를 전용 VLAN 으로 분리하거나 VACL/PVLAN 을 함께 씁니다.

## 3. Isilon 자체 강화

- `root`, `admin` 대신 개인 계정과 RBAC 역할을 씁니다. 공용 계정은 누가 작업했는지 남지 않습니다.
- root SSH 로그인을 끄고 필요한 작업은 `sudo` 로 합니다.
- 감사 로그를 켜고 외부 syslog 로 보냅니다: `isi audit settings global modify --config-auditing-enabled=true`
- 쓰지 않는 FTP, HTTP, HDFS 등을 끕니다: `isi services -l`

## 4. 침해 후속 조치

접속 경로를 막아도 **이미 심어진 백도어는 남습니다.** 증거를 먼저 보존하고 점검하세요.

1. **증거 보존**: `/var/log`, `/ifs/.ifsvar/audit`, 셸 히스토리를 클러스터 밖으로 복사합니다. `isi_gather_info` 결과도 보관합니다.
2. **계정**: 모르는 계정과 역할 변경을 찾습니다. `isi auth users list --zone System`, `isi auth roles list -v`
3. **SSH 키**: 모든 노드의 `authorized_keys` 를 확인합니다.
   `isi_for_array 'find /root /ifs/home -name "authorized_keys*" -exec ls -la {} \; -exec cat {} \;'`
4. **예약 작업**: `isi_for_array 'cat /etc/crontab; ls -la /var/cron/tabs'`, `isi job schedules list`
5. **데이터 유출 경로**: 모르는 SMB 공유, NFS export, SyncIQ 정책, 스냅샷 삭제 이력을 확인합니다.
6. **자격증명 전부 교체**: root/admin 과 모든 로컬 계정, SSH 키, API 계정, AD 가입 계정, SyncIQ/NDMP 비밀번호
7. root 권한이 탈취됐다면 OS 무결성을 믿을 수 없습니다. Dell 지원에 문의해 노드 재이미징 여부를 판단하세요.

백도어 제거 전에 2번 차단을 먼저 적용하면 공격자의 재접속을 막은 상태에서 조사할 수 있습니다.
