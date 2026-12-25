# infra_mfa

Isilon(PowerScale) 관리 접속을 **MFA bastion 3대로만** 허용하는 체계를 구성하는 Ansible 코드입니다.

```
관리자 PC (허용 IP)
   │ ssh 사용자@VIP          공개키 + 비밀번호 + OTP
   ▼
[ L4 VIP ]  l4a / l4b        keepalived + HAProxy, 클라이언트 IP 보존
   ▼
[ bastion1 | 2 | 3 ]  ◄───►  [ ipa1 | 2 | 3 ]  FreeIPA: 계정, 공개키, OTP
   │ 22 / 8080               세션 녹화 → 중앙 로그 서버
   ▼
[ Isilon ]                   bastion IP 3개 외 전부 차단
```

> 이 코드는 Isilon 을 설정하지 않습니다. **[docs/isilon.md](docs/isilon.md) 의 차단까지 적용해야 효과가 있습니다.**
> 차단이 없으면 공격자는 bastion 을 거치지 않고 예전처럼 Isilon 에 직접 접속합니다.

## 무엇을 막는가

| 공격 | 방어 |
|---|---|
| 비밀번호 유출 | 공개키와 OTP 없이는 로그인 불가 |
| 공개키(개인키 파일) 유출 | 비밀번호와 OTP 필요 |
| OTP 가로채기 후 재사용 | FreeIPA 가 사용한 코드를 거부. 단, 사용 기록이 다른 IPA 로 복제되기 전(보통 1초 미만, 복제가 밀리면 더 길 수 있음)에는 그 IPA 에서 한 번 더 통할 수 있음. SSH 키와 비밀번호도 있어야 가능 |
| OTP 미등록 계정으로 우회 | KDC 가 OTP 인증 사용자에게만 bastion 티켓 발급 |
| bastion 에 백도어 키 심기 | `authorized_keys` 무시, 공개키는 IPA 에서만 조회 |
| ProxyJump/터널로 녹화 우회 | WebUI 포트 외 포워딩 차단 |
| bastion 을 발판으로 확산 | 나가는 트래픽도 Isilon/IPA/로그 서버로 제한 |

## 준비물

- Rocky/RHEL/Alma 9 서버 8대: FreeIPA 3 (4GB RAM 이상), bastion 3, L4 2. bastion 과 L4 는 같은 서브넷
- 모든 서버에 sudo 가능한 로컬 계정 `ansible` 과 SSH 키 (root 직접 접속은 차단됨)
- Ansible 실행 서버: `ansible-core` 2.15 이상. 추가 컬렉션 불필요

하드웨어 L4 가 있으면 `l4_mode: external` 로 두고 L4 2대는 생략합니다. [조건](docs/operations.md#기존-하드웨어-l4-사용)

## 설치

```bash
cp inventory/hosts.example.yml inventory/hosts.yml
```
```bash
cp inventory/group_vars/all/vault.example.yml inventory/group_vars/all/vault.yml
```

1. `inventory/hosts.yml` 에 서버 IP, `inventory/group_vars/all/main.yml` 에 VIP, 허용 대역, Isilon IP, 사용자를 적습니다.
2. `vault.yml` 에 비밀번호를 넣고 암호화합니다.

```bash
ansible-vault encrypt inventory/group_vars/all/vault.yml
```
```bash
ansible-playbook site.yml --ask-vault-pass
```

3. 사용자별 OTP 를 발급합니다. ipa1 에서 실행하고, 출력된 QR 과 임시 비밀번호는 **본인에게 직접** 전달합니다.

```bash
sudo bastion-otp-issue hong
```

4. 로그인이 되는지 확인한 뒤 [Isilon 차단](docs/isilon.md)을 적용하고 점검합니다.

```bash
ansible-playbook playbooks/verify.yml --ask-vault-pass
```

## 사용자 접속

```bash
ssh hong@<VIP>
```

`First Factor` 에 비밀번호, `Second Factor` 에 OTP 를 입력합니다. 
첫 로그인에서는 비밀번호를 바꿔야 합니다. 이때 OTP 를 한 번 더 묻는데, **방금 쓴 코드는 거부되므로 30초쯤 기다렸다가 새 코드**를 입력합니다.
bastion 에서 `ssh root@isilon-1` 로 Isilon 에 들어갑니다. WebUI 는 아래처럼 연결한 뒤 `https://localhost:8080` 을 엽니다.

```bash
ssh -L 8080:isilon-1:8080 hong@<VIP>
```

## 문서

- [Isilon 차단과 침해 후속 조치](docs/isilon.md)
- [운영: 사용자 관리, 장애, 비상 접속, 녹화 조회](docs/operations.md)
- [통합 테스트](tests/lab/README.md)
