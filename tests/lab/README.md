# 통합 테스트 랩

Docker 컨테이너 12개로 전체 구성(FreeIPA 3, bastion 3, L4 2, 가짜 Isilon/로그 서버/클라이언트)을 띄우고 실제 `site.yml` 을 적용한 뒤 로그인과 장애 상황을 시험합니다. 메모리 8GB 이상, 약 20분이 걸립니다.

```bash
pip install ansible
```
```bash
tests/lab/lab.sh up && tests/lab/lab.sh deploy && tests/lab/test.sh
```
```bash
tests/lab/lab.sh down
```

bastion/L4 는 Rocky 9 이미지에 역할이 직접 패키지를 설치합니다. `dl.rockylinux.org` 에 접속할 수 없으면 Ubuntu 24.04 로 대신할 수 있습니다.

```bash
NODE_OS=ubuntu tests/lab/lab.sh up
```

실제 환경과 다른 점: 컨테이너라서 **SELinux 는 꺼져 있고**, NTP 와 IPA 서버 방화벽도 적용하지 않습니다. 비밀번호는 랩 전용입니다.
