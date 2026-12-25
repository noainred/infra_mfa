# 운영

## 사용자 관리

| 작업 | 방법 |
|---|---|
| 추가 | `bastion_users` 에 추가 → `playbooks/users.yml` 실행 → ipa1 에서 `sudo bastion-otp-issue <사용자>` |
| 휴대폰 분실, 비밀번호 분실 | ipa1 에서 `sudo bastion-otp-issue <사용자>` (기존 토큰 모두 폐기) |
| 공개키 변경 | `ssh_public_keys` 수정 → `playbooks/users.yml` |
| 퇴사 | `state: absent` 로 변경 → `playbooks/users.yml`. **목록에서 지우기만 하면 계정이 남습니다** |
| 잠금 해제 | 5회 실패 시 15분 잠금. 즉시 해제: ipa1 에서 `kinit admin && ipa user-unlock <사용자>` |
| 로그인 창도 없이 `Connection closed` | 같은 IP 에서 인증 실패가 잇따르면 OpenSSH 9.8 이상이 그 IP 를 15초~10분 차단한 것. 기다렸다 재시도. 여러 사람이 IP 하나(NAT)를 함께 쓰면 같이 차단됨 |

비활성화해도 이미 열린 세션은 유지됩니다. 급하면 각 bastion 에서 `sudo loginctl terminate-user <사용자>` 로 끊습니다.

## 장애

| 장애 | 결과 |
|---|---|
| L4 1대 | 수 초 안에 VIP 이동. **진행 중이던 세션은 끊기고** 재접속 필요. 복구돼도 VIP 는 되돌아가지 않음 |
| bastion 1~2대 | 그 bastion 의 세션만 끊김. 재접속하면 다른 노드로 연결 |
| IPA 1~2대 | 다른 IPA 로 자동 전환. 서버가 꺼지지 않고 멈춘 상태면 첫 로그인이 10초쯤 더 걸림 |
| IPA 전부 | 새 로그인 불가 (의도된 동작. 캐시로 OTP 없이 통과시키지 않음). 아래 비상 접속 사용. 복구 직후 몇 분은 새로 발급한 OTP 가 다른 IPA 로 복제되기 전이라 거부될 수 있음 |

첫 번째 IPA(ipa1)가 영구 손상되면 나머지에서 `ipa server-del` 과 CA renewal master 이전을 한 뒤, 새 서버를 `ipa` 그룹 **마지막**에 추가합니다.

## 비상 접속

네트워크로 우회하는 계정은 두지 않습니다. bastion/IPA 가 모두 죽으면 **Isilon 시리얼 콘솔**을 씁니다.
콘솔 비밀번호는 봉인 보관하고, 사용하면 즉시 교체합니다. 분기에 한 번 실제로 접속되는지 확인하세요.

## 관리용 계정(ansible)의 위험

`ansible` 계정은 OTP 없이 키만으로 서버에 들어가고 root 권한을 가집니다. `mgmt_cidrs` 에서 서버 자체 IP 의 22번 포트로만 가능하며 VIP 로는 불가능합니다.
이 키가 유출되면 bastion 이 뚫리므로, 키에 암호를 걸고 Ansible 실행 서버를 bastion 과 같은 수준으로 보호하세요.
IPA `admin` 비밀번호도 마찬가지입니다. IPA WebUI(443)는 `mgmt_cidrs` 에서만 열립니다.

## 기록

세션 화면은 journald 를 거쳐 `syslog_target` 으로 전송됩니다. bastion 이 침해되면 로컬 기록은 믿을 수 없으므로 **반드시 지정**하세요.
전송은 평문 TCP 입니다. 로그 서버까지 신뢰할 수 없는 구간이 있으면 TLS 를 추가해야 합니다.

사용자별 녹화 목록 (bastion 에서 root 로):

```bash
journalctl -t tlog-rec-session -o cat | sed -n 's/.*"rec":"\([^"]*\)","user":"\([^"]*\)".*/\2 \1/p' | sort -u
```

위에서 찾은 ID 로 재생:

```bash
tlog-play -r journal -M TLOG_REC=<ID>
```

- 화면 출력만 기록하고 키 입력은 기록하지 않습니다. Isilon 비밀번호가 로그에 남지 않게 하기 위해서입니다.
- 관리용 `ansible` 계정(로컬 계정)의 세션은 녹화되지 않습니다.
- WebUI 포워딩의 내용은 기록되지 않습니다. 누가 언제 접속했는지만 커널 로그의 `isilon-access:` (UID 포함)에 남습니다.
- L4 의 접속 기록은 `bastion-vip:` 로 남습니다.

## 기존 하드웨어 L4 사용

`l4_mode: external` 로 두고 `l4_external_gateway`(L4 의 floating self-IP), `l4_external_health_sources`(헬스체크 출발지 IP)를 채웁니다. L4 는 이렇게 설정합니다.

- VIP:22 → bastion:**2222** (22번은 서버 관리 전용)
- **클라이언트 IP 보존(SNAT 끔)**. SNAT 를 켜면 bastion 의 IP 제한에 걸려 접속되지 않고, 로그에도 L4 IP 만 남습니다.
- 헬스체크: TCP 2222, 응답 문자열 `SSH-2.0-`
- 세션 유지: source IP. 유휴 타임아웃은 `shell_idle_timeout` 보다 길게
- VIP 접속 허용 대역은 L4 에도 똑같이 설정

## 업데이트

bastion 과 L4 는 한 대씩, IPA 는 한 대씩 업데이트하고 매번 `playbooks/verify.yml` 로 확인합니다.
